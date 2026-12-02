"""Dynamic range (DR) of a track, the fast variant of the DR.pm filter (python3 + numpy); same algorithm and
same output, and the block RMS is taken from all samples.

    sox ... -t wav -e signed -b 16 -c 2 - | python3 -I dr.py <output.dr> | sox ...

The input WAV is copied to the output unchanged; the result ({"v":1,"dr","l","r","peak"}) is written before
the output is closed.
"""
import json
import math
import os
import struct
import sys

import numpy as np

BLOCK_S = 3
TOP = 0.2
FULL = 32768.0


def header(inp, out):
    def get(n):
        b = inp.read(n)
        if len(b) != n:
            raise SystemExit('WAV: short header')
        out.write(b)
        return b

    riff = get(12)
    if riff[:4] != b'RIFF' or riff[8:12] != b'WAVE':
        raise SystemExit('WAV: not RIFF/WAVE')
    f = {}
    while True:
        cid, size = struct.unpack('<4sI', get(8))
        if cid == b'data':
            return f
        body = get(size + (size & 1)) if size else b''
        if cid == b'fmt ':
            f['tag'], f['channels'], f['rate'] = struct.unpack('<HHI', body[:8])
            f['bits'] = struct.unpack('<H', body[14:16])[0]


class Meter:
    def __init__(self, rate):
        self.block = int(rate) * BLOCK_S
        self.rest = np.zeros((0, 2), dtype=np.int16)
        self.rms = [[], []]
        self.peak = [[], []]

    def _blocks(self, x):
        """x: (n, 2) int16, n <= block or a multiple of it"""
        n = len(x)
        if not n:
            return
        b = self.block if n >= self.block else n
        for blk in x.reshape(-1, b, 2):
            t = np.ascontiguousarray(blk.T)                            # (2, b): channel by channel
            f = t.astype(np.float64)
            ms = np.einsum('ij,ij->i', f, f) / b                       # mean square per channel
            pk = np.maximum(t.max(axis=1).astype(np.int32), -t.min(axis=1).astype(np.int32))
            for c in (0, 1):
                self.rms[c].append(math.sqrt(2 * ms[c]) / FULL)
                self.peak[c].append(pk[c] / FULL)

    def add(self, data):
        x = np.frombuffer(data, dtype='<i2').reshape(-1, 2)
        if len(self.rest):
            x = np.concatenate((self.rest, x))
        full = len(x) // self.block * self.block
        self._blocks(x[:full])
        self.rest = x[full:].copy()

    def result(self):
        self._blocks(self.rest)
        self.rest = self.rest[:0]
        return calc(self.rms, self.peak)


def calc(rms, peak):
    dr, mx = [], None
    for c in (0, 1):
        r = sorted(rms[c], reverse=True)
        if not r:
            continue
        p = sorted(peak[c], reverse=True)
        k = max(1, int(len(r) * TOP))             # rounded down, at least 1
        top = math.sqrt(sum(v * v for v in r[:k]) / k)
        p2 = p[1] if len(p) > 1 else p[0]
        mx = p[0] if mx is None or p[0] > mx else mx
        if top > 0 and p2 > 0:
            dr.append(20 * math.log10(p2 / top))
    if not dr or not mx:
        return None
    r2 = lambda v: round(v + 0.0, 2)
    return {'dr': r2(sum(dr) / len(dr)), 'l': r2(dr[0]), 'r': r2(dr[-1]), 'peak': r2(20 * math.log10(mx))}


def main():
    if len(sys.argv) != 2:
        raise SystemExit('usage: dr.py <output.dr>')
    inp, out = sys.stdin.buffer, sys.stdout.buffer
    f = header(inp, out)
    if f.get('channels') != 2 or f.get('bits') != 16:
        raise SystemExit('DR: expected stereo 16-bit')
    m = Meter(f['rate'])
    carry = b''
    while True:
        chunk = inp.read(1 << 18)
        if not chunk:
            break
        out.write(chunk)
        if carry:
            chunk = carry + chunk
        take = len(chunk) - len(chunk) % 4
        m.add(chunk[:take] if take < len(chunk) else chunk)
        carry = chunk[take:]
    r = m.result()
    if r:
        path = sys.argv[1]
        with open(path + '.tmp', 'w') as fh:
            json.dump(dict(v=1, **r), fh, sort_keys=True)
        os.replace(path + '.tmp', path)
    out.flush()


if __name__ == '__main__':
    main()
