"""rgb_to_yuyv vs. an independent JFIF/BT.601 model (tests/models.py).

Random pixels, random input gaps, random tuser/tlast and random output
backpressure; the output stream must equal the model word for word.
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

from models import rgb_to_yuyv_stream

N = 20000


@cocotb.test()
async def random_stream_with_backpressure(dut):
    rng = random.Random(1)
    # corner colours first (clamping, both chroma signs), then random
    corners = [(0, 0, 0), (255, 255, 255), (255, 0, 0), (0, 255, 0), (0, 0, 255),
               (255, 255, 0), (0, 255, 255), (255, 0, 255)]
    pix = [(r, g, b, 0, 0) for r, g, b in corners]
    pix += [(rng.randrange(256), rng.randrange(256), rng.randrange(256),
             int(rng.random() < 0.05), int(rng.random() < 0.02)) for _ in range(N)]
    expected = rgb_to_yuyv_stream(pix)

    Clock(dut.clk, 8, unit="ns").start()
    dut.rst.value = 1
    dut.s_tvalid.value = 0
    dut.s_tdata.value = 0
    dut.s_tlast.value = 0
    dut.s_tuser.value = 0
    dut.m_tready.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst.value = 0

    sent, got = 0, []
    while len(got) < len(expected):
        await RisingEdge(dut.clk)
        # handshakes as the DUT saw them at this edge
        if int(dut.s_tvalid.value) and int(dut.s_tready.value):
            sent += 1
        if int(dut.m_tvalid.value) and int(dut.m_tready.value):
            got.append((int(dut.m_tdata.value), int(dut.m_tlast.value), int(dut.m_tuser.value)))
        # drive the next cycle
        if sent < len(pix) and rng.random() < 0.8:
            r, g, b, last, sof = pix[sent]
            dut.s_tdata.value = (r << 16) | (g << 8) | b
            dut.s_tlast.value = last
            dut.s_tuser.value = sof
            dut.s_tvalid.value = 1
        else:
            dut.s_tvalid.value = 0
        dut.m_tready.value = int(rng.random() < 0.7)

    bad = [i for i, (a, b) in enumerate(zip(got, expected)) if a != b]
    for i in bad[:5]:
        dut._log.error(f"word {i}: dut {got[i]} model {expected[i]}")
    assert not bad, f"{len(bad)} of {len(expected)} words differ from the JFIF model"
    dut._log.info(f"{len(expected)} words identical to the JFIF/BT.601 model")
