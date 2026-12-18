#!/usr/bin/env python3
"""End-to-end check of Sigil desktop audio from a Mac host, as the Sigil core sees it.

Runs the core's exact audio exec string (`python3 -c '<core/src/audio_helper.py>'`)
over SSH for a few seconds, then validates the helper stream with the rules of
core/src/audio.rs: header line, records, status codes, flags, sequence, and that
every packet is a 10 ms CELT stereo Opus frame. With libopus available locally,
every packet is also decoded (must give 480 samples) and the level is reported.

  scripts/check-audio-stream.py user@host [-i key] [--seconds 4] [--core path/to/core/src]
Exit status 0 when the stream is valid and streaming.
"""
import argparse, ctypes, ctypes.util, os, struct, subprocess, sys, time

HEADER = b'SIGIL-AUDIO 1 opus 48000 2 480\n'
STATUS = {1: 'streaming', 2: 'no pw-record', 3: 'no stdbuf', 4: 'no libopus', 5: 'capture failed', 6: 'encoder failed'}


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser()
    ap.add_argument('destination')
    ap.add_argument('-i', dest='key')
    ap.add_argument('--seconds', type=float, default=4)
    ap.add_argument('--core', default=os.path.join(here, '..', '..', 'core', 'src'))
    a = ap.parse_args()
    script = open(os.path.join(a.core, 'audio_helper.py')).read()
    command = "python3 -c '%s'" % script.replace("'", "'\\''")
    ssh = ['ssh', '-o', 'BatchMode=yes'] + (['-i', a.key] if a.key else []) + [a.destination, command]
    p = subprocess.Popen(ssh, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    os.set_blocking(p.stdout.fileno(), False)
    data = b''
    start = time.monotonic()
    while time.monotonic() - start < a.seconds and p.poll() is None:
        try:
            chunk = p.stdout.read(65536)
        except BlockingIOError:
            chunk = None
        if chunk:
            data += chunk
        else:
            time.sleep(0.01)
    p.stdin.close()  # EOF: the helper must stop by itself
    try:
        p.wait(timeout=3)
        stopped = True
    except subprocess.TimeoutExpired:
        p.kill()
        stopped = False
    try:
        data += p.stdout.read() or b''
    except (BlockingIOError, ValueError):
        pass

    at = data.find(HEADER)
    if at < 0:
        print('FAIL: no header; got %r' % data[:200])
        return 1
    i = at + len(HEADER)
    statuses, packets, problems = [], [], []
    while i + 3 <= len(data):
        kind, length = data[i], struct.unpack('<H', data[i + 1:i + 3])[0]
        if i + 3 + length > len(data):
            break
        body = data[i + 3:i + 3 + length]
        i += 3 + length
        if kind == 2 and length == 1 and body[0] in STATUS:
            statuses.append(body[0])
        elif kind == 1 and 6 <= length <= 1280:
            seq, flags = struct.unpack('<IB', body[:5])
            packets.append((seq, flags, body[5:]))
        else:
            problems.append('invalid record type %d length %d' % (kind, length))
            break
    for n, (seq, flags, pkt) in enumerate(packets):
        if flags & ~3:
            problems.append('packet %d: unknown flags %d' % (n, flags))
        if flags & 1 and n:
            problems.append('packet %d: first flag on a later packet' % n)
        if n and seq != packets[n - 1][0] + 1 and not flags & 2:
            problems.append('packet %d: sequence %d -> %d without gap flag' % (n, packets[n - 1][0], seq))
        if pkt[0] >> 3 != 30 or not pkt[0] & 4 or pkt[0] & 3:
            problems.append('packet %d: TOC %#x is not one 10 ms CELT stereo frame' % (n, pkt[0]))
    if packets and packets[0][1] != 1:
        problems.append('first packet lacks the first flag')

    decoded = None
    name = ctypes.util.find_library('opus') or ('/opt/homebrew/lib/libopus.0.dylib' if os.path.exists('/opt/homebrew/lib/libopus.0.dylib') else None)
    if name and packets:
        lib = ctypes.CDLL(name)
        lib.opus_decoder_create.restype = ctypes.c_void_p
        lib.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
        err = ctypes.c_int()
        dec = lib.opus_decoder_create(48000, 2, ctypes.byref(err))
        out = (ctypes.c_int16 * (5760 * 2))()
        peak, counts = 0, set()
        for _, _, pkt in packets:
            n = lib.opus_decode(dec, pkt, len(pkt), out, 5760, 0)
            counts.add(n)
            if n > 0:
                peak = max(peak, max(abs(out[k]) for k in range(0, n * 2, 7)))
        decoded = (counts, peak)
        if counts != {480}:
            problems.append('decoded sample counts %s (want 480)' % sorted(counts))

    span = (packets[-1][0] - packets[0][0] + 1) if packets else 0
    print('statuses: %s' % [STATUS[s] for s in statuses])
    print('packets: %d covering %d x 10 ms; %d non-silent; sizes %s..%s bytes' % (
        len(packets), span, sum(len(p[2]) > 8 for p in packets),
        min((len(p[2]) for p in packets), default=0), max((len(p[2]) for p in packets), default=0)))
    if decoded:
        print('libopus decode: samples per packet %s, peak %d' % (sorted(decoded[0]), decoded[1]))
    print('helper stopped on stdin EOF: %s' % stopped)
    for p_ in problems[:10]:
        print('PROBLEM:', p_)
    ok = statuses[:1] == [1] and len(packets) > 50 and not problems and stopped
    print('OK' if ok else 'FAIL')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
