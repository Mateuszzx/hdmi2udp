"""Stimulus and check for sim/tb_h264.v (the H.264 path: DDR3 frame buffer, two hardh264
encoders with P pictures, chunks for UDP).

    h264_check.py gen   DIR   # test pictures -> DIR/fb_mem.hex (DDR3 layout) + DIR/src*.yuv
    h264_check.py prefix W H  # Verilog PREFIX0 for h264_path: SPS (W x H) + PPS + start code
    h264_check.py check DIR   # DIR/h264_chunks.txt -> reassemble, decode with ffmpeg, compare
                              # with the source (PSNR) and with DIR/rec<n>.txt (the encoder's
                              # reconstruction, bit for bit: the decoder must not drift)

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
BUFFERS = 3                     # input buffers 0..2 in fb_mem.hex
PICS = [0, 1, 2, 2, 2, 2]       # buffer encoded as picture n: IDR, P (local change), P (shifted), repeats
if os.environ.get("H264_WIDE") == "1":
    PICS = [0, 2]               # IDR, then a P picture with every macroblock coded
MIN_PSNR = 34.0                 # dB, QP 22 on these pictures
DENSE = os.environ.get("H264_DENSE") == "1"   # picture 2 with heavy noise (worst case for P)
if DENSE:
    MIN_PSNR = 30.0             # noise costs PSNR; the bit-exact check is what matters


def picture(n):
    """Test picture for buffer n (YUV 4:2:0 planes). 0: gradients, edges, text-like detail,
    noise; 1: picture 0 with a changed area (most macroblocks unchanged: P_Skip); 2: picture 0
    shifted 3 pixels right and 2 down (little is the same in place)."""
    if n == 1:
        yp, cb, cr = (a.copy() for a in base_picture())
        yp[24:44, 40:72] = 255 - yp[24:44, 40:72]
        cb[12:22, 20:36] = 90
        return yp, cb, cr
    if n == 2:
        yp, cb, cr = base_picture()
        yp, cb, cr = np.roll(yp, (2, 3), (0, 1)), np.roll(cb, (1, 1), (0, 1)), np.roll(cr, (1, 1), (0, 1))
        if DENSE:       # + strong noise of its own: like a moving camera, every block busy
            rng = np.random.default_rng(99)
            noisy = lambda a, sd: np.clip(a + rng.normal(0, sd, a.shape), 0, 255).astype(np.uint8)
            yp, cb, cr = noisy(yp, 30), noisy(cb, 12), noisy(cr, 12)
        return yp, cb, cr
    return base_picture()


def base_picture():
    n = 0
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


# ---------------------------------------------------------------- stream headers
class Bits:
    """MSB-first bit writer for SPS/PPS fields."""
    def __init__(self):
        self.bits = []

    def u(self, n, v):
        self.bits += [(v >> (n - 1 - i)) & 1 for i in range(n)]

    def ue(self, v):
        v += 1
        self.u(v.bit_length() - 1, 0)
        self.u(v.bit_length(), v)

    def rbsp(self):
        self.bits.append(1)                         # rbsp_stop_one_bit
        while len(self.bits) % 8:
            self.bits.append(0)
        out = bytes(int("".join(map(str, self.bits[i:i + 8])), 2) for i in range(0, len(self.bits), 8))
        res, zeros = bytearray(), 0                 # emulation prevention: 00 00 0x -> 00 00 03 0x
        for b in out:
            if zeros >= 2 and b <= 3:
                res.append(3)
                zeros = 0
            res.append(b)
            zeros = zeros + 1 if b == 0 else 0
        return bytes(res)


def sps(width, height, level=40):
    """Baseline SPS as h264_path's encoders need it: frame_num 4 bits, POC type 2, one
    reference frame (P pictures), no cropping (width and height multiples of 16)."""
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


# PPS: hardh264's defaults + deblocking_filter_control_present_flag = 1 (every slice
# turns the filter off: the encoders' reconstruction is not deblocked)
PPS = bytes.fromhex("0000000168ce3c80")


def prefix(width, height):
    """h264_path PREFIX0: SPS + PPS + the top slice's start code, as Verilog."""
    p = sps(width, height) + PPS + b"\x00\x00\x00\x01"
    return f".PREFIX0_LEN({len(p)}), .PREFIX0({8 * len(p)}'h{p.hex()})"


def gen(d):
    words = {}                                                   # word address -> 16 bytes
    for n in range(BUFFERS):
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


def recon(path):
    """The testbench's dump of a reference buffer (word address, 128-bit word) -> YUV 4:2:0."""
    words = {}
    for line in path.read_text().splitlines():
        a, v = line.split()
        words[int(a, 16)] = bytes.fromhex(f"{int(v, 16):032x}")[::-1]      # pixel k = byte k
    base = min(words) & ~((1 << (BUF_LOG2 - 4)) - 1)
    yp = np.zeros((H, W), np.uint8)
    cb = np.zeros((H // 2, W // 2), np.uint8)
    cr = np.zeros((H // 2, W // 2), np.uint8)
    for row in range(H):
        for k in range(W // 16):
            yp[row, 16 * k:16 * k + 16] = np.frombuffer(words[base + (row << (LINE_LOG2 - 4)) + k], np.uint8)
    ch = base + (1 << (BUF_LOG2 - 5))
    for row in range(H // 2):
        for k in range(W // 32):
            a = ch + (row << (LINE_LOG2 - 4)) + k
            cb[row, 16 * k:16 * k + 16] = np.frombuffer(words[a], np.uint8)
            cr[row, 16 * k:16 * k + 16] = np.frombuffer(words[a + (1 << (LINE_LOG2 - 5))], np.uint8)
    return np.concatenate([yp.ravel(), cb.ravel(), cr.ravel()])


def nal_types(au):
    """NAL unit types in an Annex-B access unit."""
    return [au[i + 3] & 0x1F for i in range(len(au) - 3) if au[i:i + 3] == b"\0\0\1"]


def psnr(a, b):
    mse = np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2)
    return float("inf") if mse == 0 else 10 * math.log10(255 ** 2 / mse)


def check(d):
    cs = chunks(d / "h264_chunks.txt")
    frames, aus = assemble(cs)
    print(f"  {len(cs)} chunks, pictures {frames}, sizes {[len(a) for a in aus]} bytes")
    assert frames == list(range(len(PICS))), f"expected pictures 0..{len(PICS) - 1}"
    ok = True
    for n, au in enumerate(aus):
        assert au.startswith(bytes.fromhex("0000000167")), "access unit must start with the SPS"
        want = [7, 8, 5, 5] if n == 0 else [7, 8, 1, 1]
        if nal_types(au) != want:
            print(f"  FAIL picture {n}: NAL types {nal_types(au)}, expected {want}")
            ok = False
    stream = b"".join(aus)
    (d / "out.264").write_bytes(stream)
    # the whole stream, as the receiver sees it: P pictures need the ones before them
    r = subprocess.run(["ffmpeg", "-v", "error", "-f", "h264", "-i", "-", "-fps_mode", "passthrough",
                        "-pix_fmt", "yuv420p", "-f", "rawvideo", "-"], input=stream, capture_output=True)
    if r.returncode or r.stderr:
        print(f"  FAIL stream: ffmpeg says: {r.stderr.decode(errors='replace').strip()[:400]}")
        print("H264 CHECK FAILED")
        return False
    size = W * H * 3 // 2
    dec = np.frombuffer(r.stdout, np.uint8)
    if dec.size != size * len(PICS):
        print(f"  FAIL stream: decoded {dec.size // size} pictures, expected {len(PICS)}")
        print("H264 CHECK FAILED")
        return False
    print(f"  ok   stream of {len(aus)} pictures decodes cleanly")
    for n, b in enumerate(PICS):
        pic = dec[n * size:(n + 1) * size]
        src = np.frombuffer((d / f"src{b}.yuv").read_bytes(), np.uint8)
        py, pc = psnr(pic[:W * H], src[:W * H]), psnr(pic[W * H:], src[W * H:])
        rec = recon(d / f"rec{n}.txt")
        exact = np.array_equal(pic, rec)
        good = py >= MIN_PSNR and pc >= MIN_PSNR and exact
        kind = "IDR" if n == 0 else "P  "
        print(f"  {'ok  ' if good else 'FAIL'} picture {n} ({kind}, {len(aus[n]):6d} bytes): "
              f"PSNR Y {py:.1f} dB, CbCr {pc:.1f} dB (min {MIN_PSNR}); "
              + ("decoder = encoder reconstruction" if exact else
                 f"decoder differs from the reconstruction in {int(np.sum(pic != rec))} values"))
        ok &= good
    print("H264 CHECK PASSED" if ok else "H264 CHECK FAILED")
    return ok


if __name__ == "__main__":
    cmd, d = sys.argv[1], Path(sys.argv[-1])
    if cmd == "prefix":
        print(prefix(int(sys.argv[2]), int(sys.argv[3])))
    elif cmd == "gen":
        gen(d)
    elif cmd == "check":
        sys.exit(0 if check(d) else 1)
    else:
        sys.exit(__doc__)
