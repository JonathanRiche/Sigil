#!/usr/bin/env python3
"""Local check of core/src/audio_helper.py on this desktop (PipeWire + libopus).

Runs the helper exactly as the client would (python3 -c '<quoted script>' under
the login shell, with a stripped environment), plays a quiet 1 kHz test tone
(-30 dBFS, 1.5 s) through the default sink, then checks that the stream parses,
sequence numbers are contiguous, packets arrive about every 10 ms, and that
decoding the Opus packets with libopus reproduces the tone. Also checks that the
capture child dies on stdin EOF and on SIGKILL of the helper, that missing tools
are reported as status records, that a reader which stops reading neither stops
capture nor receives a multi-second backlog afterwards (and ends the helper once
it has been gone for 5 s, while stdin EOF still works), that a SIGSTOPped capture
is replaced, and that the default sink, volume and mute are unchanged. Leaves no pw-record/pw-play processes. Standard library only.
"""
import ctypes, math, os, select, shutil, signal, struct, subprocess, sys, tempfile, time, wave

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = open(os.path.join(ROOT, "core/src/audio_helper.py")).read()
HEADER = b"SIGIL-AUDIO 1 opus 48000 2 480\n"
SHELL = os.environ.get("VERIFY_SHELL", shutil.which("fish") or "/bin/sh")
failures = []


def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        failures.append(what)


def command(script=SCRIPT):
    # Same quoting as core/src/audio.rs command().
    return "python3 -c '" + script.replace("'", "'\\''") + "'"


def start(script=SCRIPT, path="/usr/local/bin:/usr/bin:/bin"):
    env = {"PATH": path, "HOME": os.environ.get("HOME", "/")}
    # Stripped environment: the helper must find the PipeWire socket itself.
    return subprocess.Popen([SHELL, "-c", command(script)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env=env, start_new_session=True)


def descendants(pid):
    found, todo = [], [pid]
    while todo:
        current = todo.pop()
        try:
            for task in os.listdir(f"/proc/{current}/task"):
                with open(f"/proc/{current}/task/{task}/children") as f:
                    for child in f.read().split():
                        found.append(int(child)); todo.append(int(child))
        except OSError:
            pass
    return found


def name(pid):
    try:
        with open(f"/proc/{pid}/comm") as f:
            return f.read().strip()
    except OSError:
        return None


def alive(pid):
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().split(") ")[1][0] != "Z"
    except OSError:
        return False


class Reader:
    """Incremental parser mirroring the strict client parser."""

    def __init__(self, stream):
        self.fd = stream.fileno(); self.buf = b""; self.header = False; self.stray = 0

    def records(self, timeout):
        out = []
        if select.select([self.fd], [], [], timeout)[0]:
            chunk = os.read(self.fd, 65536)
            if not chunk:
                return None
            self.buf += chunk
        stamp = time.monotonic()
        while not self.header:
            at = self.buf.find(b"\n")
            if at < 0:
                return out
            line, self.buf = self.buf[:at + 1], self.buf[at + 1:]
            if line.endswith(HEADER):
                self.header = True
            else:
                self.stray += 1
        while len(self.buf) >= 3:
            kind, length = struct.unpack_from("<BH", self.buf)
            assert kind in (1, 2), f"bad record type {kind}"
            assert (kind == 1 and 6 <= length <= 1280) or (kind == 2 and length == 1), f"bad length {length}"
            if len(self.buf) < 3 + length:
                break
            payload, self.buf = self.buf[3:3 + length], self.buf[3 + length:]
            out.append((kind, payload, stamp))
        return out


def sink_state():
    def run(*args):
        return subprocess.run(args, capture_output=True, text=True, timeout=5).stdout.strip()
    return run("pactl", "get-default-sink"), run("pactl", "get-sink-volume", "@DEFAULT_SINK@"), run("pactl", "get-sink-mute", "@DEFAULT_SINK@")


def tone_file(directory, freq=1000.0, dbfs=-30.0, seconds=1.5):
    path = os.path.join(directory, "tone.wav")
    amp = 32767 * 10 ** (dbfs / 20)
    frames = bytearray()
    total = int(48000 * seconds); fade = 480
    for i in range(total):
        g = min(1.0, i / fade, (total - i) / fade)
        v = int(round(amp * g * math.sin(2 * math.pi * freq * i / 48000)))
        frames += struct.pack("<hh", v, v)
    with wave.open(path, "wb") as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000); w.writeframes(bytes(frames))
    return path


def goertzel_power(samples, freq, rate=48000):
    k = 2 * math.cos(2 * math.pi * freq / rate); s1 = s2 = 0.0
    for x in samples:
        s1, s2 = x + k * s1 - s2, s1
    return s1 * s1 + s2 * s2 - k * s1 * s2


def collect(reader, seconds, packets, statuses=None):
    """Reads for `seconds`; appends (sequence, flags, opus bytes, arrival) to packets. False on EOF."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        got = reader.records(min(0.05, max(0.0, deadline - time.monotonic())))
        if got is None:
            return False
        for kind, payload, stamp in got:
            if kind == 2:
                if statuses is not None:
                    statuses.append(payload[0])
            else:
                seq, flags = struct.unpack_from("<IB", payload)
                packets.append((seq, flags, payload[5:], stamp))
    return True


def captures(helper):
    return [p for p in descendants(helper.pid) if name(p) == "pw-record"]


def wait_exit(helper, seconds):
    try:
        return helper.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        return None


def cleanup(helper):
    if helper.poll() is None:
        try:
            os.killpg(helper.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    helper.wait()


GIVE_UP = 30.0  # audio_helper.py: nothing written for this long ends the helper


def stalled_reader_checks():
    """Findings 4 and 8: a reader that stops reading (a stalled network) must
    neither stop capture nor build a backlog, and must end the helper once it
    has been gone for GIVE_UP seconds; stdin EOF must work while blocked."""
    # (a) + (b): stop reading for 3 s, below the give-up limit.
    helper = start(); reader = Reader(helper.stdout); before, after = [], []
    try:
        collect(reader, 1.5, before)
        check(len(before) > 100, f"streaming before the reader stalls ({len(before)} packets)")
        first_seq, first_at = before[0][0], before[0][3]
        old = captures(helper)
        stalled_at = time.monotonic()
        time.sleep(3.0)
        alive_now = helper.poll() is None and old and all(alive(p) for p in old) and captures(helper) == old
        check(alive_now, "(a) helper and the same pw-record keep running while the reader is stalled 3 s")
        resumed_at = time.monotonic()
        collect(reader, 1.0, after)
        # Expected sequence at a given moment, from the first packet's arrival (10 ms per sequence).
        def lag(packet):
            return (packet[3] - first_at) - (packet[0] - first_seq) * 0.01
        stale = [p for p in after if lag(p) > 0.5]
        jump = next((i for i, p in enumerate(after) if p[1] & 2), None)
        print(f"after a 3 s reader stall: {len(after)} packets in 1 s, {len(stale)} stale (> 0.5 s old) first, "
              f"gap flag at index {jump}" + (f", sequence {after[jump - 1][0] if jump else before[-1][0]} -> {after[jump][0]}" if jump is not None else ""))
        check(len(stale) <= 25, f"(b) at most ~250 ms of stale audio was buffered during the stall ({len(stale)} packets)")
        check(jump is not None and jump <= len(stale) and after[jump][0] - (after[jump - 1][0] if jump else before[-1][0]) >= 200,
              "(b) the first fresh packet carries the discontinuity flag after a sequence jump (capture continued)")
        fresh = after[jump:] if jump is not None else []
        check(fresh and max(lag(p) for p in fresh) < 0.3, "(b) packets after the jump are fresh (< 300 ms behind)")
        seqs = [p[0] for p in fresh]
        check(seqs == list(range(seqs[0], seqs[0] + len(seqs))) if seqs else False, "(b) contiguous again after the jump")
        check(not any(p[1] & 1 for p in after), "(b) no new-stream flag: same encoder stream")
    finally:
        helper.stdin.close(); wait_exit(helper, 3); cleanup(helper)

    # (c): stop reading for good: the helper gives up and takes pw-record with it.
    helper = start(); reader = Reader(helper.stdout); packets = []
    try:
        collect(reader, 1.0, packets)
        old = captures(helper)
        blocked = time.monotonic()
        code = wait_exit(helper, GIVE_UP + 4)
        took = time.monotonic() - blocked
        print(f"reader blocked for good: helper exit {code} after {took:.1f} s")
        check(code is not None and GIVE_UP - 0.5 <= took <= GIVE_UP + 2.5, f"(c) helper exits about {GIVE_UP:.0f} s after the reader stops reading")
        time.sleep(0.3)
        check(old and not any(alive(p) for p in old), "(c) pw-record gone after the give-up exit")
    finally:
        cleanup(helper)

    # (d): stdin EOF ends the helper while its stdout is blocked.
    helper = start(); reader = Reader(helper.stdout); packets = []
    try:
        collect(reader, 1.0, packets)
        old = captures(helper)
        time.sleep(1.5)  # reader blocked; the helper is holding its queue
        closed = time.monotonic(); helper.stdin.close()
        code = wait_exit(helper, 3)
        took = time.monotonic() - closed
        print(f"stdin EOF with a blocked reader: helper exit {code} after {took:.2f} s")
        check(code == 0 and took < 1.0, "(d) stdin EOF ends the helper promptly although stdout is blocked")
        time.sleep(0.3)
        check(old and not any(alive(p) for p in old), "(d) pw-record gone after stdin EOF")
    finally:
        cleanup(helper)


def stopped_capture_check():
    """Finding 7 (e): a SIGSTOPped capture is detected and replaced; packets resume
    after a marked gap whose sequence jump covers the stalled time."""
    helper = start(); reader = Reader(helper.stdout); before, after, statuses = [], [], []
    old = []
    try:
        collect(reader, 1.0, before, statuses)
        old = captures(helper)
        check(len(old) == 1, "one capture child before SIGSTOP")
        stopped_at = time.monotonic()
        os.kill(old[0], signal.SIGSTOP)
        collect(reader, 4.0, after, statuses)
        new = captures(helper)
        gap = next((p for p in after if p[1] & 2), None)
        detected = gap[3] - stopped_at if gap else None
        print(f"SIGSTOPped capture: replaced by {new} (was {old}); first packet after the gap "
              f"{'at %.2f s, sequence jump %d' % (detected, gap[0] - max(p[0] for p in before + after if p[3] < gap[3])) if gap else 'never'}")
        check(helper.poll() is None, "(e) helper keeps running after the capture stalls")
        check(len(new) == 1 and new != old and not alive(old[0]), "(e) the stopped pw-record was killed and replaced")
        check(gap is not None and 1.4 <= detected <= 3.5, "(e) stall detected and audio resumed within ~1.5-3.5 s, flagged as a gap")
        if gap:
            prior = max(p[0] for p in before + after if p[3] < gap[3])
            check(gap[0] - prior >= 120, "(e) sequence jump covers the stalled time")
            later = [p for p in after if p[3] >= gap[3]]
            check(len(later) > 50, f"(e) packets flow again after the restart ({len(later)})")
        check(statuses == [1], f"(e) no failure status for a recovered capture ({statuses})")
    finally:
        for p in old:
            try:
                os.kill(p, signal.SIGCONT)
            except ProcessLookupError:
                pass
        helper.stdin.close(); wait_exit(helper, 3); cleanup(helper)
        time.sleep(0.3)
        check(not any(alive(p) for p in old), "(e) no stopped pw-record left behind")


def main():
    before = sink_state()
    print("desktop audio before:", before)
    libopus = ctypes.CDLL("libopus.so.0")
    libopus.opus_decoder_create.restype = ctypes.c_void_p
    libopus.opus_decoder_create.argtypes = [ctypes.c_int32, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
    libopus.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int]
    error = ctypes.c_int(0)
    decoder = libopus.opus_decoder_create(48000, 2, ctypes.byref(error))
    assert decoder and not error.value

    # 1. Stream, tone, parse, cadence, decode.
    helper = start(); reader = Reader(helper.stdout)
    packets, statuses = [], []
    began = time.monotonic(); player = None; tmp = tempfile.mkdtemp(prefix="sigil-audio-")
    tone = tone_file(tmp)
    try:
        while time.monotonic() - began < 4.0:
            got = reader.records(0.1)
            if got is None:
                break
            for kind, payload, stamp in got:
                if kind == 2:
                    statuses.append(payload[0])
                else:
                    seq, flags = struct.unpack_from("<IB", payload)
                    packets.append((seq, flags, payload[5:], stamp))
            if player is None and len(packets) >= 50:
                player = subprocess.Popen(["pw-play", "--volume", "1.0", tone], stdin=subprocess.DEVNULL,
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        children = [p for p in descendants(helper.pid) if name(p) == "pw-record"]
        check(len(children) == 1, f"one pw-record capture child while streaming ({children})")
        # stdin EOF: helper exits, child dies.
        helper.stdin.close()
        try:
            code = helper.wait(timeout=3)
        except subprocess.TimeoutExpired:
            code = None
        check(code == 0, f"helper exits cleanly on stdin EOF (exit {code})")
        time.sleep(0.3)
        check(children and not any(alive(p) for p in children), "capture child gone after stdin EOF")
    finally:
        if player is not None:
            try:
                player.wait(timeout=5)
            except subprocess.TimeoutExpired:
                player.kill(); player.wait()
        if helper.poll() is None:
            os.killpg(helper.pid, signal.SIGKILL); helper.wait()
    check(reader.header, "header line found")
    check(statuses == [1], f"exactly one status record, streaming ({statuses})")
    seqs = [p[0] for p in packets]
    check(len(seqs) > 300 and seqs == list(range(len(seqs))), f"{len(seqs)} packets, contiguous sequence from 0")
    check(packets and packets[0][1] == 1 and all(p[1] == 0 for p in packets[1:]), "flags: first packet 1, rest 0")
    span = packets[-1][3] - packets[0][3]
    rate = (len(packets) - 1) / span if span > 0 else 0
    gaps = sorted(b[3] - a[3] for a, b in zip(packets, packets[1:]))
    print(f"cadence: {rate:.1f} packets/s over {span:.2f} s; arrival gap median {1000 * gaps[len(gaps) // 2]:.1f} ms, "
          f"p99 {1000 * gaps[int(len(gaps) * 0.99)]:.1f} ms, max {1000 * gaps[-1]:.1f} ms")
    check(97 <= rate <= 103, "about 100 packets per second (10 ms frames)")
    check(gaps[int(len(gaps) * 0.99)] < 0.040, "99% of arrival gaps under 40 ms")
    sizes = sorted(len(p[2]) for p in packets)
    print(f"opus packet bytes: min {sizes[0]} median {sizes[len(sizes) // 2]} max {sizes[-1]}")

    pcm = (ctypes.c_int16 * (480 * 2))()
    left = []; per_packet = []
    for seq, flags, data, _ in packets:
        n = libopus.opus_decode(decoder, data, len(data), pcm, 480, 0)
        assert n == 480, n
        frame = [pcm[2 * i] / 32768.0 for i in range(480)]
        left.extend(frame)
        per_packet.append(math.sqrt(sum(x * x for x in frame) / 480))
    loud = [i for i, r in enumerate(per_packet) if r > 10 ** (-50 / 20)]
    check(len(loud) >= 100, f"tone present in {len(loud)} packets (~150 expected)")
    if loud:
        mid = loud[len(loud) // 2]
        window = left[mid * 480 - 2400:mid * 480 + 2400]
        rms = math.sqrt(sum(x * x for x in window) / len(window))
        level = 20 * math.log10(rms) if rms > 0 else -200
        powers = {f: goertzel_power(window, f) for f in range(100, 8001, 20)}
        peak = max(powers, key=powers.get)
        fine = {f / 2: goertzel_power(window, f / 2) for f in range(2 * (peak - 20), 2 * (peak + 20) + 1)}
        peak = max(fine, key=fine.get)
        total = sum(powers.values()); share = powers[min(powers, key=lambda f: abs(f - 1000))] / total if total else 0
        print(f"decoded tone: dominant {peak:.1f} Hz, RMS {level:.1f} dBFS (sine at -30 dBFS peak is -33 dBFS RMS), "
              f"{100 * share:.1f}% of scanned power in the 1 kHz bin")
        check(abs(peak - 1000) <= 5, "dominant frequency 1 kHz")
        check(-36 <= level <= -30, "level matches the -30 dBFS tone (monitor is pre-volume)")
        quiet = [r for r in per_packet[:40]]
        check(max(quiet) < 10 ** (-60 / 20), "silence before the tone decodes to (near) silence")

    # 2. SIGKILL of the helper takes the capture child with it.
    helper = start(); reader = Reader(helper.stdout); seen = 0
    try:
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline and seen < 20:
            got = reader.records(0.1) or []
            seen += sum(1 for k, _, _ in got if k == 1)
        children = [p for p in descendants(helper.pid) if name(p) == "pw-record"]
        pythons = [p for p in [helper.pid] + descendants(helper.pid) if name(p) and name(p).startswith("python")]
        check(len(children) == 1 and len(pythons) == 1, "streaming before SIGKILL")
        for p in pythons:
            os.kill(p, signal.SIGKILL)
        time.sleep(0.3)
        check(children and not any(alive(p) for p in children), "capture child gone after helper SIGKILL (PDEATHSIG)")
    finally:
        if helper.poll() is None:
            try:
                os.killpg(helper.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        helper.wait()

    # 3. Missing tools are reported as status records, not silence.
    for label, script, path, code in [
        ("pw-record missing", SCRIPT, "/nonexistent-sigil", 2),
        ("libopus missing", SCRIPT.replace("('libopus.so.0','libopus.so')", "('libsigil-no-opus.so.0',)"), "/usr/local/bin:/usr/bin:/bin", 4),
    ]:
        env = {"PATH": path, "HOME": os.environ.get("HOME", "/")}
        result = subprocess.run(["/usr/bin/python3", "-c", script], input=b"", capture_output=True, env=env, timeout=10)
        check(result.stdout == HEADER + struct.pack("<BHB", 2, 1, code) and result.returncode == 3,
              f"{label}: header then status {code}, exit 3 (got {result.stdout[-4:]!r}, exit {result.returncode})")

    stalled_reader_checks()
    stopped_capture_check()

    after = sink_state()
    print("desktop audio after: ", after)
    check(before == after, "default sink, volume and mute unchanged")
    leftovers = subprocess.run(["pgrep", "-a", "-x", "pw-record|pw-play|parec"], capture_output=True, text=True).stdout.strip()
    check(not leftovers, f"no pw-record/pw-play/parec left ({leftovers or 'none'})")
    shutil.rmtree(tmp, ignore_errors=True)
    print("RESULT:", "FAIL" if failures else "PASS")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
