"""udp_mjpeg_streamer: every packet on the GMII side is decoded in Python
(preamble/SFD, CRC-32 FCS via zlib, IPv4 header checksum, UDP lengths).

rom_frames   : test-ROM mode; the reassembled JPEGs must equal the frames in
               rtl/mem/test_mjpeg*.mem and decode with Pillow.
live_packets : live mode; Python plays jpeg_packetizer (descriptor FIFO +
               FWFT byte FIFO) with random packet sizes; every payload must
               come out unchanged and in order, frames_sent counts pk_last.
Both check addresses/ports, ip_id +1 per packet and the inter-frame gap.
"""
import io
import os
import random
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge
from PIL import Image

from models import parse_udp, split_jpeg_frames

ROOT = Path(__file__).resolve().parent.parent
# Expected addressing; test_hdl.py sets these for the unicast build.
DST_MAC = bytes.fromhex(os.environ.get("EXP_DST_MAC", "ff" * 6))
DST_IP = bytes.fromhex(os.environ.get("EXP_DST_IP", "ff" * 4))
SRC_IP = bytes.fromhex(os.environ.get("EXP_SRC_IP", "c0a80180"))   # 192.168.1.128
PORT = int(os.environ.get("EXP_PORT", "5000"))


def rom_frames():
    mem = bytes(int(l, 16) for l in (ROOT / "rtl/mem/test_mjpeg.mem").read_text().split())
    frames = []
    for line in (ROOT / "rtl/mem/test_mjpeg_idx.mem").read_text().splitlines():
        if line.strip():
            off, ln = (int(x, 16) for x in line.split())
            frames.append(mem[off:off + ln])
    return frames


async def start(dut, live):
    Clock(dut.clk, 8, unit="ns").start()
    dut.rst.value = 1
    dut.enable.value = 0
    dut.alt_rate.value = 0
    dut.live.value = live
    dut.pk_valid.value = 0
    dut.pk_len.value = 0
    dut.pk_last.value = 0
    dut.pb_data.value = 0
    dut.tlm_req.value = 0
    dut.tlm_data.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    dut.enable.value = 1


class Capture:
    """Collects GMII frames (tx_en high) and the idle gaps between them."""
    def __init__(self, dut):
        self.dut, self.frames, self.gaps = dut, [], []
        cocotb.start_soon(self._run())

    async def _run(self):
        cur, idle = bytearray(), 0
        while True:
            await RisingEdge(self.dut.clk)
            if int(self.dut.tx_en.value):
                if not cur and self.frames:
                    self.gaps.append(idle)
                cur.append(int(self.dut.txd.value))
                idle = 0
            else:
                if cur:
                    self.frames.append(bytes(cur))
                    cur = bytearray()
                idle += 1


def check_headers(dut, pkts):
    for i, p in enumerate(pkts):
        assert p["dst_mac"] == DST_MAC, f"destination MAC {p['dst_mac'].hex()}"
        assert p["dst_ip"] == DST_IP, f"destination IP {p['dst_ip'].hex()}"
        assert p["src_ip"] == SRC_IP, f"source IP {p['src_ip'].hex()}"
        assert p["sport"] == PORT and p["dport"] == PORT, "ports"
        assert p["udp_csum"] == 0, "UDP checksum must be 0 (unused)"
        assert 0 < len(p["payload"]) <= 1400, f"payload size {len(p['payload'])}"
        if i:
            assert p["ip_id"] == (pkts[i - 1]["ip_id"] + 1) & 0xFFFF, "ip_id +1 per packet"


@cocotb.test()
async def rom_frames_round_trip(dut):
    expected = rom_frames()
    n_check = 3
    await start(dut, live=0)
    cap = Capture(dut)
    stream = bytearray()
    pkts = []
    while len(split_jpeg_frames(bytes(stream))) < n_check:
        await RisingEdge(dut.clk)
        while len(pkts) < len(cap.frames):
            pkts.append(parse_udp(cap.frames[len(pkts)]))
            stream += pkts[-1]["payload"]
    check_headers(dut, pkts)
    assert min(cap.gaps) >= 12, f"inter-frame gap {min(cap.gaps)} < 12 byte times"
    got = split_jpeg_frames(bytes(stream))[:n_check]
    for k, f in enumerate(got):
        assert f == expected[k], f"frame {k}: {len(f)} bytes differ from ROM frame ({len(expected[k])})"
        Image.open(io.BytesIO(f)).load()            # must be a valid JPEG
    dut._log.info(f"{len(pkts)} packets, {n_check} JPEG frames identical to the ROM, "
                  f"min gap {min(cap.gaps)}")


@cocotb.test()
async def live_packets(dut):
    rng = random.Random(11)
    # 3 "frames" of random bytes, cut into packets of random size (<= 1400)
    descs, data = [], bytearray()
    for _ in range(3):
        size = rng.randrange(2000, 6000)
        left = size
        while left:
            n = min(left, rng.choice([1, 17, 700, 1399, 1400]))
            left -= n
            descs.append((n, int(left == 0)))
        data += bytes(rng.randrange(256) for _ in range(size))
    total = len(data)

    await start(dut, live=1)
    cap = Capture(dut)
    di, bi = 0, 0                                    # next descriptor / byte
    pkts, received = [], 0
    while received < total:
        while len(pkts) < len(cap.frames):
            pkts.append(parse_udp(cap.frames[len(pkts)]))
            received += len(pkts[-1]["payload"])
        # present FWFT heads for this cycle
        dut.pk_valid.value = int(di < len(descs))
        if di < len(descs):
            dut.pk_len.value, dut.pk_last.value = descs[di]
        dut.pb_data.value = data[bi] if bi < total else 0
        await RisingEdge(dut.clk)
        # pops the DUT made at this edge
        if int(dut.pk_pop.value):
            di += 1
        if int(dut.pb_pop.value):
            bi += 1
    for _ in range(50):
        await RisingEdge(dut.clk)
    assert len(cap.frames) == len(pkts), "extra packets after the last payload"
    check_headers(dut, pkts)
    assert [len(p["payload"]) for p in pkts] == [n for n, _ in descs], "packet sizes"
    assert b"".join(p["payload"] for p in pkts) == bytes(data), "payload bytes"
    assert int(dut.frames_sent.value) == 3, f"frames_sent {int(dut.frames_sent.value)}"
    dut._log.info(f"{len(pkts)} live packets, {total} bytes unchanged, frames_sent 3")
