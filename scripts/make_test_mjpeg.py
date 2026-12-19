#!/usr/bin/env python3
"""Generate the pre-compressed MJPEG test sequence that the FPGA streams over UDP.

Writes
  rtl/mem/test_mjpeg.mem      one hex byte per line: all JPEG frames back to back
  rtl/mem/test_mjpeg_idx.mem  per frame: "<offset> <length>" as two 20-bit hex words
  build/test_mjpeg/frame_N.jpg  the same frames as files (reference for checks)
Prints the parameters to use in RTL (frame count, ROM depth).

Each frame: colour bars (same order as video_timing_gen), a large frame
number and a white box that moves across, so a receiver visibly shows motion.
Baseline JPEG, 4:2:0. Default 4 frames of 640x360 at quality 50 (~31 KB): they
must fit ETH_ROM_DEPTH = 32768 bytes (8 block RAMs) in hdmi2udp_top.
"""
import argparse, io, os
from PIL import Image, ImageDraw, ImageFont

ap = argparse.ArgumentParser()
ap.add_argument("--frames", type=int, default=4)
ap.add_argument("--width", type=int, default=640)
ap.add_argument("--height", type=int, default=360)
ap.add_argument("--quality", type=int, default=50)
args = ap.parse_args()

root = os.path.normpath(os.path.join(os.path.dirname(__file__), ".."))
bars = [(255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0),
        (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0)]
try:
    font = ImageFont.truetype("DejaVuSans-Bold.ttf", args.height * 13 // 36)
except OSError:
    font = ImageFont.load_default()

W, H, N = args.width, args.height, args.frames
blob, idx = bytearray(), []
os.makedirs(os.path.join(root, "build", "test_mjpeg"), exist_ok=True)
os.makedirs(os.path.join(root, "rtl", "mem"), exist_ok=True)
for f in range(N):
    im = Image.new("RGB", (W, H))
    d = ImageDraw.Draw(im)
    bw = W // 8
    for i, c in enumerate(bars):
        d.rectangle([i * bw, 0, (i + 1) * bw - 1, H - 1], fill=c)
    d.rectangle([0, H * 3 // 4, W - 1, H - 1], fill=(40, 40, 40))
    bx, m = W // 8, H // 36                       # moving box: 1/8 wide, margin
    x = f * (W - bx) // max(N - 1, 1)
    d.rectangle([x, H * 3 // 4 + m, x + bx - 1, H - 1 - m], fill=(255, 255, 255))
    d.text((W // 2, H * 3 // 8), str(f), font=font, fill=(0, 0, 0),
           anchor="mm", stroke_width=max(H // 90, 2), stroke_fill=(255, 255, 255))
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=args.quality, subsampling="4:2:0", optimize=False)
    jpg = buf.getvalue()
    open(os.path.join(root, "build", "test_mjpeg", f"frame_{f}.jpg"), "wb").write(jpg)
    idx.append((len(blob), len(jpg)))
    blob += jpg

depth = 1 << (len(blob) - 1).bit_length()
with open(os.path.join(root, "rtl", "mem", "test_mjpeg.mem"), "w") as fh:
    fh.write("\n".join(f"{b:02x}" for b in blob) + "\n")
with open(os.path.join(root, "rtl", "mem", "test_mjpeg_idx.mem"), "w") as fh:
    fh.write("\n".join(f"{o:05x} {l:05x}" for o, l in idx) + "\n")
print(f"frames={N} total_bytes={len(blob)} rom_depth={depth} "
      f"sizes={[l for _, l in idx]}")
