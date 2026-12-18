"""Stimulus and check for sim/tb_h264.v (the H.264 path: DDR3 frame buffer read side,
two hardh264 encoders, chunks for UDP).

    h264_check.py gen   DIR   # test pictures -> DIR/fb_mem.hex (DDR3 layout) + DIR/src*.yuv
    h264_check.py check DIR   # DIR/h264_chunks.txt -> reassemble, decode with ffmpeg, compare

Called by scripts/sim.sh around tb_h264. Picture size and memory layout must match the
testbench parameters below.
"""
import math
import os
import subprocess
import sys
from pathlib import Path

import numpy as np

W, H = 128, 80                  # 8 x 5 macroblocks; slices of 2 and 3 rows
LINE_LOG2, BUF_LOG2 = 7, 15     # 128-byte lines, 32 KB buffers
if os.environ.get("H264_WIDE") == "1":                       # tb_h264 with WIDE defined
    W, H, LINE_LOG2, BUF_LOG2 = 1280, 64, 11, 18
FRAMES = 2                      # buffers 0 and 1
MIN_PSNR = 34.0                 # dB, luma, QP 22 on these pictures


def picture(n):
    """Test picture n (YUV 4:2:0 planes): gradients, edges, text-like detail, noise."""
    rng = np.random.default_rng(10 + n)
    y, x = np.mgrid[0:H, 0:W]
    luma = (x * 255 // (W - 1)) * 0.5 + (y * 255 // (H - 1)) * 0.3
    luma += 60 * ((x // (8 + 4 * n) + y // 8) % 2)               # checker
    luma[20:40, 30 + 10 * n:90] = 230                            # block
    luma[50:52, :] = 20                                          # thin lines
    luma[:, 100 + n:102 + n] = 20
    luma += rng.normal(0, 6, luma.shape)                         # sensor noise
    cy, cx = np.mgrid[0:H // 2, 0:W // 2]
    cb = 128 + 60 * np.sin(cx / 6 + n) * np.cos(cy / 5)
    cr = 128 + 50 * ((cx + cy * 2 + 10 * n) % 32 > 16) - 25
    clip = lambda a: np.clip(np.rint(a), 0, 255).astype(np.uint8)
    return clip(luma), clip(cb), clip(cr)


def gen(d):
    words = {}                                                   # word address -> 16 bytes
    for n in range(FRAMES):
        yp, cb, cr = picture(n)
        (d / f"src{n}.yuv").write_bytes(yp.tobytes() + cb.tobytes() + cr.tobytes())
        base = n << BUF_LOG2
        for row in range(H):
            for k in range(W // 16):
                words[(base + (row << LINE_LOG2)) // 16 + k] = yp[row, 16 * k:16 * k + 16].tobytes()
        ch = base + (1 << (BUF_LOG2 - 1))
        for row in range(H // 2):
            for k in range(W // 32):
                a = ch + (row << LINE_LOG2)
                words[a // 16 + k] = cb[row, 16 * k:16 * k + 16].tobytes()
                words[(a + (1 << (LINE_LOG2 - 1))) // 16 + k] = cr[row, 16 * k:16 * k + 16].tobytes()
    with open(d / "fb_mem.hex", "w") as f:
        for a in sorted(words):
            f.write(f"@{a:x} {words[a][::-1].hex()}\n")              # pixel k = byte k (LSB first)


def chunks(path):
    """Parse the testbench capture: one chunk per line, hex bytes."""
    out = []
    for line in path.read_text().split():
        b = bytes.fromhex(line)
        assert b[:2] == b"H4" and len(b) >= 8, f"bad chunk header {b[:8].hex()}"
        out.append(dict(slice=b[2], frame=int.from_bytes(b[3:5], "big"),
                        chunk=int.from_bytes(b[5:7], "big"), last=b[-1], payload=b[7:-1]))
    return out


def assemble(cs):
    """Group chunks into pictures: slice 0 payloads, then slice 1, in chunk order."""
    parts = {}
    for c in cs:
        parts.setdefault((c["frame"], c["slice"]), []).append(c)
    frames = sorted({f for f, _ in parts})
    aus = []
    for f in frames:
        au = b""
        for s in (0, 1):
            p = parts.get((f, s), [])
            idx = [c["chunk"] for c in p]
            assert idx == list(range(len(p))), f"frame {f} slice {s}: chunks {idx}"
            assert p and p[-1]["last"] == 1 and all(c["last"] == 0 for c in p[:-1]), \
                f"frame {f} slice {s}: last flags"
            au += b"".join(c["payload"] for c in p)
        aus.append(au)
    return frames, aus


def psnr(a, b):
    mse = np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2)
    return float("inf") if mse == 0 else 10 * math.log10(255 ** 2 / mse)


def check(d):
    cs = chunks(d / "h264_chunks.txt")
    frames, aus = assemble(cs)
    print(f"  {len(cs)} chunks, pictures {frames}, sizes {[len(a) for a in aus]} bytes")
    assert frames == list(range(FRAMES)), f"expected pictures 0..{FRAMES - 1}"
    ok = True
    for n, au in enumerate(aus):
        assert au.startswith(bytes.fromhex("0000000167")), "access unit must start with the SPS"
        (d / f"out{n}.264").write_bytes(au)
        r = subprocess.run(["ffmpeg", "-v", "error", "-f", "h264", "-i", "-", "-pix_fmt", "yuv420p",
                            "-f", "rawvideo", "-"], input=au, capture_output=True)
        if r.returncode or r.stderr:
            print(f"  FAIL picture {n}: ffmpeg says: {r.stderr.decode(errors='replace').strip()[:300]}")
            ok = False
            continue
        dec = np.frombuffer(r.stdout, np.uint8)
        src = np.frombuffer((d / f"src{n}.yuv").read_bytes(), np.uint8)
        if dec.size != src.size:
            print(f"  FAIL picture {n}: decoded {dec.size} bytes, expected {src.size}")
            ok = False
            continue
        py, pc = psnr(dec[:W * H], src[:W * H]), psnr(dec[W * H:], src[W * H:])
        good = py >= MIN_PSNR and pc >= MIN_PSNR
        print(f"  {'ok  ' if good else 'FAIL'} picture {n}: decodes cleanly, PSNR Y {py:.1f} dB, "
              f"CbCr {pc:.1f} dB (min {MIN_PSNR})")
        ok &= good
    # both pictures in one stream (the receiver's view): two IDR access units in a row
    r = subprocess.run(["ffmpeg", "-v", "error", "-f", "h264", "-i", "-", "-f", "null", "-"],
                       input=b"".join(aus), capture_output=True)
    if r.returncode or r.stderr:
        print(f"  FAIL stream of {len(aus)} pictures: {r.stderr.decode(errors='replace').strip()[:300]}")
        ok = False
    else:
        print(f"  ok   stream of {len(aus)} pictures decodes cleanly")
    print("H264 CHECK PASSED" if ok else "H264 CHECK FAILED")
    return ok


if __name__ == "__main__":
    cmd, d = sys.argv[1], Path(sys.argv[2])
    if cmd == "gen":
        gen(d)
    elif cmd == "check":
        sys.exit(0 if check(d) else 1)
    else:
        sys.exit(__doc__)
