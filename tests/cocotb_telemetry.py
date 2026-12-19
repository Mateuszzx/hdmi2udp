"""telemetry.v + udp_mjpeg_streamer.v: records are decoded with the PC code
(scripts/telemetry.py) while video is being sent.

live_video : every field has its own value and must arrive in its own place;
             the video bytes around the records must be untouched.
rom_video  : the same with the test ROM as the video source.
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

from cocotb_udp_mjpeg_streamer import Capture, rom_frames
from models import parse_udp, split_jpeg_frames
from telemetry import parse

MON = [(1, 1), (1, 1), (0, 1), (1, 1), (1, 1), (0, 1), (0x1234, 16),     # flags, lock losses
       (303, 16), (202, 16), (101, 16), (0b100, 3), (15, 5), (14, 5), (13, 5),
       (33, 16), (22, 16), (11, 16), (777, 16), (60, 8), (7425, 16),
       (1280, 12), (1650, 12), (40, 12), (720, 12), (750, 12), (5, 12)]


def pack(fields):
    v = 0
    for value, width in fields:
        v = v << width | value
    return v


async def start(dut, live):
    Clock(dut.clk, 8, unit="ns").start()
    dut.rst.value = 1
    dut.enable.value = 0
    dut.live.value = live
    dut.mon.value = pack(MON)
    dut.enc_diag.value = pack([(1, 1), (0, 1), (17, 8), (59, 8), (6, 16), (3, 16)])
    dut.dip.value = 0b00100001
    dut.temp_code.value = 2600
    # DDR3: calibrated, reading, 321 passes, 5 errors, 0.537 s per pass (= 1000 MB/s)
    dut.ddr.value = pack([(1, 1), (2, 2), (321, 16), (5, 32), (53_687_091, 32)])
    dut.pk_valid.value = dut.pk_len.value = dut.pk_last.value = dut.pb_data.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    dut.enable.value = 1


def split(cap):
    """(video packets, telemetry records); checks headers of both."""
    pkts = [parse_udp(f) for f in cap.frames]
    assert all(b["ip_id"] == (a["ip_id"] + 1) & 0xFFFF for a, b in zip(pkts, pkts[1:])), "ip_id"
    assert min(cap.gaps) >= 12, "inter-frame gap"
    video = [p for p in pkts if p["dport"] == 5000]
    tlm = [parse(p["payload"]) for p in pkts if p["dport"] == 5010]
    assert len(video) + len(tlm) == len(pkts), "unexpected port"
    assert all(tlm), "record not recognised by scripts/telemetry.py"
    assert [t["number"] for t in tlm] == list(range(len(tlm))), "record numbers"
    return video, tlm


@cocotb.test()
async def live_video(dut):
    rng = random.Random(3)
    descs = [(rng.choice([1, 64, 700, 1400]), int(i % 5 == 4)) for i in range(40)]
    data = bytes(rng.randrange(256) for _ in range(sum(n for n, _ in descs)))
    await start(dut, live=1)
    cap = Capture(dut)
    di = bi = idle = 0
    while idle < 4000:                                # ends with telemetry only
        dut.pk_valid.value = int(di < len(descs))
        if di < len(descs):
            dut.pk_len.value, dut.pk_last.value = descs[di]
        dut.pb_data.value = data[bi] if bi < len(data) else 0
        await RisingEdge(dut.clk)
        di += int(dut.pk_pop.value)
        bi += int(dut.pb_pop.value)
        idle = idle + 1 if bi == len(data) else 0
    video, tlm = split(cap)
    assert [len(p["payload"]) for p in video] == [n for n, _ in descs], "video packet sizes"
    assert b"".join(p["payload"] for p in video) == data, "video bytes"
    assert int(dut.frames_sent.value) == 8, "telemetry must not count as a frame"
    assert len(tlm) >= 8
    t = tlm[-1]
    assert t["uptime_s"] >= 2 and t["frames_sent"] == 8
    want = dict(
        locked=True, present=True, vsync_seen=False, timing_ok=True, hs_pol=1, vs_pol=0,
        video_fifo_overflow=False, packet_buffer_overflow=True,
        dip=[1, 0, 0, 0, 0, 1, 0, 0], align_error=[0, 0, 1], fps_in=60, fps_jpeg=59,
        peak_buffer_kb=17, temp_c=46.8, pixel_clock_mhz=74.25, h_active=1280, h_total=1650,
        h_sync=40, v_active=720, v_total=750, v_sync=5, line_errors=777,
        link_errors=[11, 22, 33], rule_violations=[101, 202, 303], eye_taps=[13, 14, 15],
        lock_losses=0x1234, broken_encoder=3, broken_ethernet=6,
        ddr_calibrated=True, ddr_phase="read", ddr_passes=321, ddr_errors=5, ddr_mb_s=1000)
    got = {k: t[k] for k in want}
    assert got == want, {k: (got[k], want[k]) for k in want if got[k] != want[k]}
    dut._log.info(f"{len(tlm)} records between {len(video)} video packets")


@cocotb.test()
async def rom_video(dut):
    await start(dut, live=0)
    cap = Capture(dut)
    while int(dut.frames_sent.value) < 2:
        await RisingEdge(dut.clk)
    for _ in range(4000):
        await RisingEdge(dut.clk)
    video, tlm = split(cap)
    frames = split_jpeg_frames(b"".join(p["payload"] for p in video))
    assert len(frames) >= 2 and frames == rom_frames()[:len(frames)], "ROM frames"
    assert len(tlm) >= 2
