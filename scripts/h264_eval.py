#!/usr/bin/env python3
"""Evaluate the hardh264 intra (I-frame) encoder against JPEG at 1280x720.

For every QP given, the test frames are encoded by hardh264 in xsim
(sim/h264/tb_h264_eval.vhd). The script then:
  * wraps the slices with a 1280x720 SPS/PPS and decodes them with ffmpeg,
    so the stream is checked by an independent decoder;
  * compares the decoded pictures with the encoder's own reconstruction
    (they must match exactly, otherwise the encoder and decoder drift).
    hardh264's PPS leaves the deblocking filter on, which the encoder does
    not model, so this check decodes with the loop filter off; the PSNR is
    measured on the normal (deblocked) decoder output;
  * reports size, RGB PSNR and the clock cycles each frame took, next to
    JPEG quality 90, 4:2:2 (Pillow/libjpeg with the standard tables, the
    same settings as mjpegZero in the FPGA).

    uv run scripts/h264_eval.py                       # generated content
    uv run scripts/h264_eval.py --qp 24 28 --image photo.jpg

Needs Vivado (xvhdl/xelab/xsim, VIVADO_BIN or ~/Xilinx/2026.2/Vivado/bin),
ffmpeg, and ip/hardh264 (scripts/setup.sh).
"""
import argparse
import io
import math
import os
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
H264 = ROOT / "ip" / "hardh264" / "src"
TB = ROOT / "sim" / "h264" / "tb_h264_eval.vhd"
W, H = 1280, 720
# compile order: packages first, then the modules
SOURCES = ["misc", "h264components", "h264intra4x4", "h264intra8x8cc", "h264coretransform",
           "h264dctransform", "h264quantise", "h264dequantise", "h264invtransform", "h264recon",
           "h264buffer", "h264cavlc", "h264header", "h264tobytes"]


# ---------------------------------------------------------------- SPS / PPS
class Bits:
    def __init__(self):
        self.bits = []

    def u(self, n, v):
        self.bits += [(v >> (n - 1 - i)) & 1 for i in range(n)]

    def ue(self, v):
        v += 1
        n = v.bit_length()
        self.u(n - 1, 0)
        self.u(n, v)

    def rbsp(self):
        self.bits.append(1)                         # rbsp_stop_one_bit
        while len(self.bits) % 8:
            self.bits.append(0)
        out = bytes(int("".join(map(str, self.bits[i:i + 8])), 2) for i in range(0, len(self.bits), 8))
        # emulation prevention (00 00 0x -> 00 00 03 0x)
        res, zeros = bytearray(), 0
        for b in out:
            if zeros >= 2 and b <= 3:
                res.append(3)
                zeros = 0
            res.append(b)
            zeros = zeros + 1 if b == 0 else 0
        return bytes(res)


def sps(width, height, level=40):
    """Baseline SPS with the same fields as hardh264's example header."""
    b = Bits()
    b.u(8, 66)              # profile_idc: Baseline
    b.u(8, 0)               # constraint flags
    b.u(8, level)
    b.ue(0)                 # seq_parameter_set_id
    b.ue(0)                 # log2_max_frame_num_minus4
    b.ue(2)                 # pic_order_cnt_type
    b.ue(1)                 # max_num_ref_frames
    b.u(1, 0)               # gaps_in_frame_num_allowed
    b.ue(width // 16 - 1)
    b.ue(height // 16 - 1)
    b.u(1, 1)               # frame_mbs_only
    b.u(1, 1)               # direct_8x8_inference
    b.u(1, 0)               # frame_cropping
    b.u(1, 0)               # vui_parameters_present
    return b"\x00\x00\x00\x01\x67" + b.rbsp()


PPS = bytes.fromhex("0000000168ce3880")         # hardh264's default PPS
assert sps(352, 288)[4:] == bytes.fromhex("67420028da058259"), "SPS writer"


# ---------------------------------------------------------------- test content
def desktop():
    """Screen content like a PC desktop: windows, text, a terminal."""
    im = Image.new("RGB", (W, H), (48, 56, 72))
    d = ImageDraw.Draw(im)
    fdir = Path("/usr/share/fonts/truetype/dejavu")

    def font(name, size):
        try:
            return ImageFont.truetype(str(fdir / name), size)
        except OSError:
            return ImageFont.load_default()

    sans, mono, bold = font("DejaVuSans.ttf", 15), font("DejaVuSansMono.ttf", 14), font("DejaVuSans-Bold.ttf", 22)
    rng = np.random.default_rng(1)
    words = ("frame packet stream encoder clock region telemetry pixel macroblock buffer "
             "quantise header slice timing reset latency throughput bitrate").split()
    # editor window
    d.rectangle([40, 40, 760, 660], fill=(250, 250, 250))
    d.rectangle([40, 40, 760, 72], fill=(220, 224, 230))
    d.text((52, 46), "notes.md - Editor", font=bold, fill=(30, 30, 30))
    y = 84
    while y < 640:
        line = " ".join(rng.choice(words, rng.integers(4, 11)))
        d.text((56, y), line.capitalize() + ".", font=sans, fill=(20, 20, 20))
        y += 21
    # terminal
    d.rectangle([800, 120, 1240, 600], fill=(18, 18, 18))
    y = 130
    while y < 590:
        d.text((810, y), f"$ {rng.choice(words)} --{rng.choice(words)} {rng.integers(0, 99999)}",
               font=mono, fill=(120, 220, 120))
        y += 18
    # task bar with coloured icons
    d.rectangle([0, 688, W, H], fill=(30, 30, 30))
    for i in range(12):
        c = tuple(int(v) for v in rng.integers(60, 255, 3))
        d.rounded_rectangle([12 + i * 44, 694, 44 + i * 44, 716], 5, fill=c)
    return im


def ffmpeg_frame(src):
    raw = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"{src}=size={W}x{H}:rate=1",
                          "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                         check=True, capture_output=True).stdout
    return Image.frombytes("RGB", (W, H), raw)


def load_image(path):
    im = Image.open(path).convert("RGB")
    s = max(W / im.width, H / im.height)            # fill, then centre-crop
    im = im.resize((math.ceil(im.width * s), math.ceil(im.height * s)), Image.LANCZOS)
    x, y = (im.width - W) // 2, (im.height - H) // 2
    return im.crop((x, y, x + W, y + H))


# ---------------------------------------------------------------- helpers
def rgb_to_yuv420(rgb_bytes):
    return subprocess.run(["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}",
                           "-i", "-", "-pix_fmt", "yuv420p", "-f", "rawvideo", "-"],
                          input=rgb_bytes, check=True, capture_output=True).stdout


def decode_h264(path, pix_fmt, deblock=True):
    skip = [] if deblock else ["-skip_loop_filter", "all"]
    return subprocess.run(["ffmpeg", "-v", "error", *skip, "-f", "h264", "-i", str(path),
                           "-pix_fmt", pix_fmt, "-f", "rawvideo", "-"],
                          check=True, capture_output=True).stdout


def psnr(a, b):
    mse = np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2)
    return float("inf") if mse == 0 else 10 * math.log10(255 ** 2 / mse)


def run(cmd, cwd, log):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    (cwd / log).write_text(r.stdout + r.stderr)
    return r


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--qp", type=int, nargs="+", default=[22, 26, 29],
                    help="QPs to encode (hardh264 uses the luma QP for chroma too, "
                         "which is only correct below 30)")
    ap.add_argument("--image", nargs="*", default=[], help="extra pictures (scaled/cropped to 1280x720)")
    ap.add_argument("--out", default=str(ROOT / "build" / "h264_eval"))
    args = ap.parse_args()

    os.environ["PATH"] = os.environ.get("VIVADO_BIN", str(Path.home() / "Xilinx/2026.2/Vivado/bin")) \
        + os.pathsep + os.environ["PATH"]
    for tool in ("xvhdl", "xelab", "xsim", "ffmpeg"):
        if not shutil.which(tool):
            sys.exit(f"{tool} not found")
    if not H264.is_dir():
        sys.exit("ip/hardh264 missing: run scripts/setup.sh")

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    frames = [("desktop", desktop()), ("fractal", ffmpeg_frame("mandelbrot")),
              ("testsrc2", ffmpeg_frame("testsrc2"))]
    frames += [(Path(p).stem[:12], load_image(p)) for p in args.image]
    rgb = [np.asarray(im) for _, im in frames]
    for name, im in frames:
        im.save(out / f"src_{name}.png")
    (out / "input.yuv").write_bytes(b"".join(rgb_to_yuv420(a.tobytes()) for a in rgb))

    # JPEG reference: quality 90, 4:2:2, standard Huffman tables (like mjpegZero)
    jpeg = []
    for (name, im), a in zip(frames, rgb):
        buf = io.BytesIO()
        im.save(buf, "JPEG", quality=90, subsampling=1, optimize=False)
        dec = np.asarray(Image.open(io.BytesIO(buf.getvalue())).convert("RGB"))
        jpeg.append((len(buf.getvalue()), psnr(dec, a)))

    print(f"== compiling hardh264 ({len(SOURCES)} files) + testbench")
    srcs = [str(H264 / f"{s}.vhd") for s in SOURCES] + [str(TB)]
    if run(["xvhdl", "-nolog", *srcs], out, "xvhdl.log").returncode:
        sys.exit(f"xvhdl failed, see {out / 'xvhdl.log'}")

    ysz, csz = W * H, W * H // 4
    fsz = ysz + 2 * csz
    results = {}
    for qp in args.qp:
        print(f"== QP {qp}: elaborate + simulate {len(frames)} frames")
        gen = [f"-generic_top", f"MAXFRAMES={len(frames)}", "-generic_top", f"INITQP={qp}",
               "-generic_top", f"IMGWIDTH={W}", "-generic_top", f"IMGHEIGHT={H}"]
        snap = f"h264_qp{qp}"
        if run(["xelab", "-nolog", "-O3", "-debug", "off", *gen, "-s", snap, "work.h264top"],
               out, f"xelab_qp{qp}.log").returncode:
            sys.exit(f"xelab failed, see {out / f'xelab_qp{qp}.log'}")
        r = run(["xsim", "-nolog", snap, "-R"], out, f"xsim_qp{qp}.log")
        evals = [line.split() for line in r.stdout.splitlines() if line.strip().startswith("EVAL bytes")]
        if len(evals) != len(frames) or "DONE" not in r.stdout:
            sys.exit(f"simulation did not finish {len(frames)} frames, see {out / f'xsim_qp{qp}.log'}")

        body = (out / "test.264").read_bytes()
        if body.endswith(b"\x00\x00\x00\x01"):
            body = body[:-4]
        stream = out / f"qp{qp}.264"
        stream.write_bytes(sps(W, H) + PPS + body)
        shutil.copy(out / "test_rec.yuv", out / f"qp{qp}_rec.yuv")

        dec_yuv = decode_h264(stream, "yuv420p", deblock=False)    # must equal the recon
        dec_rgb = decode_h264(stream, "rgb24")
        rec = (out / "test_rec.yuv").read_bytes()
        rows = []
        for i, a in enumerate(rgb):
            d_yuv = dec_yuv[i * fsz:(i + 1) * fsz]
            d_rgb = np.frombuffer(dec_rgb[i * W * H * 3:(i + 1) * W * H * 3], np.uint8).reshape(H, W, 3)
            if len(d_yuv) != fsz:
                sys.exit(f"QP {qp}: ffmpeg decoded only {len(dec_yuv) // fsz} of {len(frames)} frames")
            r_yuv = rec[i * fsz:(i + 1) * fsz]
            match = d_yuv == r_yuv
            mism = "" if match else (
                f"Y {psnr(np.frombuffer(d_yuv[:ysz], np.uint8), np.frombuffer(r_yuv[:ysz], np.uint8)):.1f} "
                f"C {psnr(np.frombuffer(d_yuv[ysz:], np.uint8), np.frombuffer(r_yuv[ysz:], np.uint8)):.1f} dB")
            Image.fromarray(d_rgb).save(out / f"qp{qp}_{frames[i][0]}.png")
            rows.append((int(evals[i][2]), int(evals[i][4]), psnr(d_rgb, a), match, mism))
        results[qp] = rows

    # ---- report
    print()
    print(f"{'frame':12} {'encoder':10} {'kB':>7} {'PSNR dB':>8} {'Mbit/s@60':>10} {'CLK/frame':>10} "
          f"{'CLK MHz@60':>10}  recon exact")
    for i, (name, _) in enumerate(frames):
        jb, jp = jpeg[i]
        print(f"{name:12} {'JPEG Q90':10} {jb / 1000:7.1f} {jp:8.2f} {jb * 8 * 60 / 1e6:10.1f}")
        for qp, rows in results.items():
            b, clk, p, match, mism = rows[i]
            print(f"{'':12} {f'H.264 QP{qp}':10} {b / 1000:7.1f} {p:8.2f} {b * 8 * 60 / 1e6:10.1f} "
                  f"{clk:10d} {clk * 60 / 1e6:10.1f}  {'yes' if match else 'NO (' + mism + ')'}")
    print(f"\nstreams, decoded pictures and logs: {out}")
    print("CLK is hardh264's 1x clock; the transform loop runs on CLK2 = 2 x CLK.")


if __name__ == "__main__":
    main()
