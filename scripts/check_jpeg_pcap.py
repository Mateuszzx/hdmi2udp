#!/usr/bin/env python3
"""Check the live-encoder simulation: decode every JPEG in a pcap and compare
the colours with the 8 vertical colour bars of video_timing_gen.

  python3 scripts/check_jpeg_pcap.py sim_build/tb_hdmi_jpeg/hdmi_jpeg.pcap [--min-frames 3]
Exit code 0 = all frames decode and every bar's centre is within --tol of the
expected colour (JPEG is lossy, chroma is 4:2:2)."""
import argparse, importlib.util, os, sys
import numpy as np, cv2

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("rx", os.path.join(here, "mjpeg_udp_rx.py"))
rx = importlib.util.module_from_spec(spec); spec.loader.exec_module(rx)

BARS = [(255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0),
        (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0)]      # RGB

ap = argparse.ArgumentParser()
ap.add_argument("pcap")
ap.add_argument("--min-frames", type=int, default=3)
ap.add_argument("--tol", type=float, default=24.0)
ap.add_argument("--save", help="write decoded frames as PNG here")
a = ap.parse_args()

df, frames = rx.Deframer(), []
for pl in rx.pcap_payloads(a.pcap, 5000):
    frames += df.feed(pl)
ok = len(frames) >= a.min_frames and df.bad == 0
print(f"{len(frames)} JPEG frames, {df.bad} broken")
for i, f in enumerate(frames):
    img = cv2.imdecode(np.frombuffer(f, np.uint8), cv2.IMREAD_COLOR)
    if img is None:
        print(f"frame {i}: DOES NOT DECODE"); ok = False; continue
    h, w = img.shape[:2]
    bw = w // 8
    worst = 0.0
    for b, rgb in enumerate(BARS):
        c = img[:, b * bw + bw // 4: b * bw + 3 * bw // 4].reshape(-1, 3).mean(axis=0)[::-1]  # BGR->RGB
        worst = max(worst, float(np.abs(c - np.array(rgb)).max()))
    good = worst <= a.tol
    ok &= good
    print(f"frame {i}: {len(f)} bytes, {w}x{h}, worst bar error {worst:.1f} -> {'ok' if good else 'BAD'}")
    if a.save:
        os.makedirs(a.save, exist_ok=True)
        cv2.imwrite(os.path.join(a.save, f"frame_{i}.png"), img)
print("JPEG CHECK PASSED" if ok else "JPEG CHECK FAILED")
sys.exit(0 if ok else 1)
