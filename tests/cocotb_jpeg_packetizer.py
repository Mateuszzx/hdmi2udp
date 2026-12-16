"""jpeg_packetizer: bytes -> FIFO + packet descriptors, consumed like the UDP
streamer does (pop a descriptor, wait, pop its bytes back to back).

Expects MAX_PAYLOAD = 64. Checks: reassembled bytes == input, every packet
<= MAX_PAYLOAD, a packet ends exactly at each tlast (pk_last set there only),
`level` tracks the buffered bytes, no overflow; then a stalled consumer must
raise the sticky overflow flag with `level` at exactly the capacity
(2**BYTE_AW + 1: the FWFT output register holds one more byte).
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

MAX_PAYLOAD = 64


async def reset(dut):
    Clock(dut.clk, 8, unit="ns").start()
    dut.rst.value = 1
    dut.s_tvalid.value = 0
    dut.s_tdata.value = 0
    dut.s_tlast.value = 0
    dut.pk_pop.value = 0
    dut.pb_pop.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst.value = 0


async def producer(dut, frames, rng, rate):
    for frame in frames:
        for i, b in enumerate(frame):
            while rng.random() > rate:              # idle cycles (gaps)
                dut.s_tvalid.value = 0
                await RisingEdge(dut.clk)
            dut.s_tdata.value = b
            dut.s_tlast.value = int(i == len(frame) - 1)
            dut.s_tvalid.value = 1
            await RisingEdge(dut.clk)
    dut.s_tvalid.value = 0
    dut.s_tlast.value = 0


@cocotb.test()
async def frames_round_trip(dut):
    rng = random.Random(7)
    frames = [bytes(rng.randrange(256) for _ in range(rng.choice([1, 63, 64, 65, 128, 300, 1000])))
              for _ in range(12)]
    await reset(dut)
    cocotb.start_soon(producer(dut, frames, rng, rate=0.3))

    packets, total = [], sum(len(f) for f in frames)
    while sum(len(p[0]) for p in packets) < total:
        await RisingEdge(dut.clk)
        if not int(dut.pk_valid.value) or rng.random() < 0.5:
            continue
        plen, plast = int(dut.pk_len.value), int(dut.pk_last.value)
        dut.pk_pop.value = 1                        # pop the descriptor
        await RisingEdge(dut.clk)
        dut.pk_pop.value = 0
        for _ in range(rng.randrange(3, 8)):        # header time, as in the streamer
            await RisingEdge(dut.clk)
        data = bytearray()
        dut.pb_pop.value = 1
        for _ in range(plen):
            await RisingEdge(dut.clk)
            data.append(int(dut.pb_data.value))     # FWFT head popped at this edge
        dut.pb_pop.value = 0
        packets.append((bytes(data), plast))

    assert not int(dut.overflow.value), "overflow without a stalled consumer"
    assert all(len(p) <= MAX_PAYLOAD for p, _ in packets), "packet above MAX_PAYLOAD"
    # regroup packets into frames at pk_last
    rebuilt, cur = [], b""
    for p, last in packets:
        cur += p
        if last:
            rebuilt.append(cur)
            cur = b""
    assert cur == b"", "bytes after the last pk_last"
    assert rebuilt == frames, "reassembled frames differ from the input"
    for _ in range(4):
        await RisingEdge(dut.clk)
    assert int(dut.level.value) == 0, f"level {int(dut.level.value)} after draining"
    dut._log.info(f"{len(frames)} frames, {total} bytes, {len(packets)} packets ok")


@cocotb.test()
async def overflow_is_sticky(dut):
    rng = random.Random(3)
    await reset(dut)
    # FWFT FIFO: 2**BYTE_AW bytes in memory + 1 in the output register
    capacity = 2 ** int(dut.BYTE_AW.value) + 1
    # nobody consumes: more bytes than the buffer holds
    await producer(dut, [bytes(rng.randrange(256) for _ in range(capacity + 100))], rng, rate=1.0)
    await RisingEdge(dut.clk)
    assert int(dut.overflow.value), "overflow flag not set"
    level = int(dut.level.value)
    assert level == capacity, f"level {level}, expected exactly the capacity {capacity}"
    dut._log.info(f"overflow flagged, level {level} = capacity")
