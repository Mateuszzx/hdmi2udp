"""cocotb test of the live encoder path (tests/hdl/jpeg_chain_top.v):

    DE-framed video, 25 MHz -> video_to_axis -> rgb_to_yuyv + mjpegZero, 125 MHz

A synthetic 128x16 picture (gradients plus 16-pixel colour bars) is sent as
continuous video frames. Every JPEG that comes out must be a complete
SOI..EOI stream with tlast on the EOI byte, decode with Pillow at the right
size, and reach the PSNR of Pillow's own encoding of the same picture at the
same settings (quality 90, 4:2:2) within PSNR_TOL dB.
"""
import io
import math

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, with_timeout
from PIL import Image

W, H = 128, 16
H_BLANK = 40
V_BLANK_LINES = 8
N_JPEG = 3
QUALITY = 90
PSNR_TOL = 1.0


def picture():
    """Rows of (R, G, B): top half smooth gradients, bottom half colour bars."""
    bars = [(235, 235, 235), (235, 235, 16), (16, 235, 235), (16, 235, 16),
            (235, 16, 235), (235, 16, 16), (16, 16, 235), (16, 16, 16)]
    rows = []
    for y in range(H):
        row = []
        for x in range(W):
            if y < H // 2:
                row.append((x * 2, 255 - x * 2, (y * 16 + x) & 0xFF))
            else:
                row.append(bars[x // 16])
        rows.append(row)
    return rows


def psnr(ref, img):
    se = 0
    n = 0
    for y in range(H):
        for x in range(W):
            for a, b in zip(ref[y][x], img.getpixel((x, y))):
                se += (a - b) ** 2
                n += 1
    mse = se / n
    return float("inf") if mse == 0 else 10 * math.log10(255 * 255 / mse)


async def video_source(dut, rows):
    """Endless frames: W active pixels + H_BLANK per line, V_BLANK_LINES blank lines."""
    line_len = W + H_BLANK
    while True:
        for y in range(H):
            for x in range(line_len):
                await RisingEdge(dut.pix_clk)
                if x < W:
                    r, g, b = rows[y][x]
                    dut.de.value = 1
                    dut.rgb.value = (r << 16) | (g << 8) | b
                else:
                    dut.de.value = 0
        for _ in range(V_BLANK_LINES * line_len):
            await RisingEdge(dut.pix_clk)
            dut.de.value = 0


async def collect_jpegs(dut, count):
    """Bytes of `count` JPEG streams, split on tlast."""
    frames, cur = [], bytearray()
    while len(frames) < count:
        await RisingEdge(dut.clk)
        if dut.j_tvalid.value:
            cur.append(int(dut.j_tdata.value))
            if dut.j_tlast.value:
                frames.append(bytes(cur))
                cur = bytearray()
    return frames


@cocotb.test()
async def encode_and_decode(dut):
    cocotb.start_soon(Clock(dut.pix_clk, 40, unit="ns").start())
    cocotb.start_soon(Clock(dut.clk, 8, unit="ns").start())
    dut.pix_rst.value = 1
    dut.rst.value = 1
    dut.enable.value = 1
    dut.de.value = 0
    dut.rgb.value = 0
    await ClockCycles(dut.pix_clk, 10)
    dut.pix_rst.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst.value = 0

    rows = picture()
    ref = Image.new("RGB", (W, H))
    for y in range(H):
        for x in range(W):
            ref.putpixel((x, y), rows[y][x])
    buf = io.BytesIO()
    ref.save(buf, "JPEG", quality=QUALITY, subsampling=1)   # 1 = 4:2:2
    p_ref = psnr(rows, Image.open(io.BytesIO(buf.getvalue())).convert("RGB"))
    dut._log.info("Pillow reference: %d bytes, PSNR %.1f dB", buf.tell(), p_ref)

    cocotb.start_soon(video_source(dut, rows))
    frames = await with_timeout(collect_jpegs(dut, N_JPEG), 20, "ms")

    assert int(dut.enabled.value) == 1, "encoder never enabled"
    assert int(dut.v_ovf.value) == 0, "video_to_axis FIFO overflowed"
    for i, f in enumerate(frames):
        assert f[:2] == b"\xff\xd8", f"frame {i}: no SOI"
        assert f[-2:] == b"\xff\xd9", f"frame {i}: tlast not on EOI"
        assert f.count(b"\xff\xd8") == 1, f"frame {i}: SOI inside the stream"
        img = Image.open(io.BytesIO(f))
        img.load()
        assert img.size == (W, H), f"frame {i}: size {img.size}"
        p = psnr(rows, img.convert("RGB"))
        dut._log.info("frame %d: %d bytes, PSNR %.1f dB", i, len(f), p)
        assert p > p_ref - PSNR_TOL, f"frame {i}: PSNR {p:.1f} dB, Pillow {p_ref:.1f} dB"
