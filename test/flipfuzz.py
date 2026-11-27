#!/usr/bin/env python3
"""Mutation fuzz: random byte flips / overwrites / truncations of valid vectors, run through the
ASan+UBSan build. Usage: flipfuzz.py <decoder> <iterations> [seed]. Exit 1 on any crash."""
import os, random, subprocess, sys, tempfile
dec, iters = sys.argv[1], int(sys.argv[2]); seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
seeds = [os.path.join(root, 'vectors', f) for f in sorted(os.listdir(os.path.join(root, 'vectors')))
         if f.endswith('.mp3') and not f.startswith('bad_') and 'id3' not in f]
rng = random.Random(seed); crashes = 0
tmp = tempfile.mkdtemp(); inp = os.path.join(tmp, 'in.mp3'); out = os.path.join(tmp, 'out.pcm')
for it in range(iters):
    src = open(rng.choice(seeds), 'rb').read()
    # keep the files short so a few thousand ASan runs finish quickly
    start = rng.randrange(0, max(1, len(src) - 8000)); b = bytearray(src[start:start + rng.randrange(200, 8000)])
    for _ in range(rng.choice([1, 2, 5, 10, 50, 200])):
        op = rng.random(); i = rng.randrange(len(b))
        if op < 0.6: b[i] ^= 1 << rng.randrange(8)
        elif op < 0.9: b[i] = rng.choice([0x00, 0xff, 0xfb, 0xf3, 0xe3, rng.randrange(256)])
        else: b[i:i + 4] = b'\xff\xfb\x90\x64'[:4]        # plant a fake MPEG1 header
    if rng.random() < 0.2: b = b[:rng.randrange(1, len(b) + 1)]
    open(inp, 'wb').write(b)
    r = subprocess.run([dec, '-q', '--raw', inp, out], capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        crashes += 1; keep = os.path.join(root, 'out', f'crash_{seed}_{it}.mp3'); open(keep, 'wb').write(b)
        print('CRASH', keep, r.stderr.strip().splitlines()[:3])
print(f'flipfuzz iterations={iters} seed={seed} crashes={crashes}')
sys.exit(1 if crashes else 0)
