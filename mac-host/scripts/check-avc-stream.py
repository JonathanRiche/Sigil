#!/usr/bin/env python3
"""Check an Annex B H.264 dump against Sigil's Android acceptance rules.

A line-by-line port of android/.../AnnexB.kt and AvcSps.kt (parse/validate),
so a stream from the macOS host can be checked without a phone.
usage: check-avc-stream.py stream.h264 WIDTH HEIGHT
"""
import sys

MAX_DPB_MBS = {10: 396, 11: 900, 12: 2376, 13: 2376, 20: 2376, 21: 4752, 22: 8100, 30: 8100,
               31: 18000, 32: 20480, 40: 32768, 41: 32768, 42: 34816, 50: 110400, 51: 184320, 52: 184320}


class Bits:
    def __init__(self, b):
        self.b, self.bit = b, 0

    def read(self, n):
        assert 0 <= n <= 24 and self.bit + n <= len(self.b) * 8, "Truncated AVC SPS"
        v = 0
        for _ in range(n):
            v = (v << 1) | ((self.b[self.bit // 8] >> (7 - self.bit % 8)) & 1)
            self.bit += 1
        return v

    def ue(self, mx):
        zeros = 0
        while self.read(1) == 0:
            zeros += 1
            assert zeros <= 16, "Oversized AVC SPS integer"
        v = (1 << zeros) - 1 + self.read(zeros)
        assert v <= mx, "AVC SPS value exceeds supported limit"
        return v

    def se(self, mx):
        c = self.ue(mx * 2)
        return (c + 1) // 2 if c & 1 else -(c // 2)


def parse_sps(nal):
    assert 8 <= len(nal) <= 65540 and nal[:4] == b"\0\0\0\1" and nal[4] & 31 == 7 and nal[4] & 128 == 0, "Invalid AVC SPS"
    rbsp, zeros, i = bytearray(), 0, 5
    while i < len(nal):
        v = nal[i]
        if zeros >= 2 and v == 3:
            assert i + 1 < len(nal) and nal[i + 1] <= 3
            zeros = 0
            i += 1
            continue
        rbsp.append(v)
        zeros = zeros + 1 if v == 0 else 0
        i += 1
    b = Bits(bytes(rbsp))
    profile, constraints, level = b.read(8), b.read(8), b.read(8)
    assert constraints & 3 == 0, "Invalid AVC SPS constraints"
    assert profile in (66, 77, 88, 100), "Unsupported AVC profile %d" % profile
    assert level in MAX_DPB_MBS, "Unsupported AVC level %d" % level
    b.ue(31)
    if profile == 100:
        assert b.ue(3) == 1, "Only AVC 4:2:0 is supported"
        assert b.ue(6) == 0 and b.ue(6) == 0, "Only 8-bit AVC is supported"
        b.read(1)
        if b.read(1):
            for index in range(8):
                if b.read(1):
                    last = nxt = 8
                    for _ in range(16 if index < 6 else 64):
                        if nxt != 0:
                            nxt = (last + b.se(128) + 256) % 256
                        if nxt != 0:
                            last = nxt
    b.ue(12)
    poc = b.ue(2)
    if poc == 0:
        b.ue(12)
    elif poc == 1:
        b.read(1); b.se(32767); b.se(32767)
        for _ in range(b.ue(255)):
            b.se(32767)
    refs = b.ue(16); b.read(1)
    cw = (b.ue(255) + 1) * 16
    map_h = b.ue(255) + 1
    assert b.read(1) == 1, "Interlaced AVC is unsupported"
    ch = map_h * 16
    b.read(1)
    cl = cr = ct = cb = 0
    if b.read(1):
        cl, cr, ct, cb = b.ue(2048), b.ue(2048), b.ue(2048), b.ue(2048)
    w, h = cw - 2 * (cl + cr), ch - 2 * (ct + cb)
    assert w >= 2 and h >= 2 and cw * ch <= 3840 * 2160, "AVC SPS dimensions exceed limits"
    frame_mbs = (cw // 16) * map_h
    level_frames = MAX_DPB_MBS.get(level, 184320) // frame_mbs
    buffers = max(refs, min(16, level_frames)) if level_frames >= 1 else 16
    vui = bool(b.read(1))
    if vui:
        if b.read(1) and b.read(8) == 255:
            assert b.read(16) > 0 and b.read(16) > 0
        if b.read(1):
            b.read(1)
        if b.read(1):
            b.read(3); b.read(1)
            if b.read(1):
                b.read(24)
        if b.read(1):
            b.ue(5); b.ue(5)
        if b.read(1):
            for _ in range(4):
                b.read(16)
            b.read(1)

        def hrd():
            count = b.ue(31) + 1
            b.read(8)
            for _ in range(count):
                b.ue(65535); b.ue(65535); b.read(1)
            b.read(20)
        nal_hrd = bool(b.read(1))
        if nal_hrd:
            hrd()
        vcl_hrd = bool(b.read(1))
        if vcl_hrd:
            hrd()
        if nal_hrd or vcl_hrd:
            b.read(1)
        b.read(1)
        if b.read(1):
            b.read(1)
            for _ in range(4):
                b.ue(16)
            reorder = b.ue(16)
            buffers = b.ue(16)
            assert buffers >= refs and reorder <= buffers, "Invalid AVC decoded-buffer limits"
    assert cw * ch * (buffers + 4) * 3 // 2 <= 128 * 1024 * 1024, "AVC decoded-buffer budget exceeded"
    return dict(profile=profile, constraints=hex(constraints), level=level, coded=(cw, ch), size=(w, h),
                refs=refs, buffers=buffers, vui=vui)


def access_units(data):
    """Split on access-unit boundaries the way Sigil receives them: one per
    video message. In a dump we approximate by splitting before each AUD/SPS/slice
    with first_mb == 0; here we only need per-keyframe parameter checks."""
    nals, i, start, prefix = [], 0, -1, 0
    while i + 3 < len(data):
        n = 0
        if data[i] == 0 and data[i + 1] == 0:
            if data[i + 2] == 1:
                n = 3
            elif data[i + 2] == 0 and data[i + 3] == 1:
                n = 4
        if n:
            if start >= 0:
                nals.append(data[start:i])
            start, prefix = i, n
            i += n
        else:
            i += 1
    if start >= 0:
        nals.append(data[start:])
    return nals


def main():
    data = open(sys.argv[1], "rb").read()
    width, height = int(sys.argv[2]), int(sys.argv[3])
    nals = access_units(data)
    types = {}
    sps_seen = 0
    for nal in nals:
        p = 4 if nal[:4] == b"\0\0\0\1" else 3
        t = nal[p] & 31
        types[t] = types.get(t, 0) + 1
        assert t != 15, "subset SPS"
        if t == 7:
            body = b"\0\0\0\1" + nal[p:]
            info = parse_sps(body)
            assert info["size"] == (width, height), "SPS size %s != config %dx%d" % (info["size"], width, height)
            if sps_seen == 0:
                print("SPS:", info)
            sps_seen += 1
    print("NAL types:", dict(sorted(types.items())), "SPS count:", sps_seen)
    assert sps_seen >= 1 and types.get(5, 0) >= 1, "no SPS/IDR"
    print("OK: stream satisfies Sigil's AnnexB/AvcSps checks")


if __name__ == "__main__":
    main()
