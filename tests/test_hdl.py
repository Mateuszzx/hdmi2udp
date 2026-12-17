"""pytest entry point for the cocotb tests (Icarus Verilog).

    uv run pytest tests/            # all
    uv run pytest tests/ -k packet  # one
    WAVES=1 uv run pytest tests/ -k streamer   # also dump an .fst

Each test builds its design into sim_build/cocotb/<name>/ and runs the
matching tests/cocotb_<module>.py. The Verilog/xsim testbenches in sim/
(scripts/sim.sh) stay the reference for tb_top, which mixes VHDL and Xilinx
primitives that Icarus cannot simulate.
"""
import os
import sys
from pathlib import Path

import pytest
from cocotb_tools.runner import get_runner

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parent
RTL = ROOT / "rtl"
sys.path.insert(0, str(ROOT / "scripts"))   # the runner hands sys.path to the simulator
MJZ = ROOT / "ip" / "mjpegZero" / "rtl"
MJPEGZERO = [MJZ / f"{n}.v" for n in (
    "bram_sdp", "input_buffer", "dct_1d", "dct_2d", "quantizer", "huffman_encoder",
    "bitstream_packer", "jfif_writer", "axi4_lite_regs", "rgb_to_ycbcr", "mjpegzero_enc_top")]


def vstr(s):
    """String parameter value for Icarus (-P needs the quotes)."""
    return f'"{s}"'


def run(name, toplevel, sources, module, parameters=None, env=None):
    runner = get_runner("icarus")
    build_dir = ROOT / "sim_build" / "cocotb" / name
    waves = bool(os.environ.get("WAVES"))
    runner.build(
        sources=sources, hdl_toplevel=toplevel, parameters=parameters or {},
        build_dir=build_dir, build_args=["-g2012"], timescale=("1ns", "1ps"),
        always=True, waves=waves)
    pythonpath = os.pathsep.join(filter(None, [str(TESTS), os.environ.get("PYTHONPATH")]))
    runner.test(
        test_module=module, hdl_toplevel=toplevel, build_dir=build_dir, test_dir=build_dir,
        extra_env={"PYTHONPATH": pythonpath, **(env or {})}, waves=waves)
    # the runner raises on failure (cocotb results.xml with a failed test)


def test_rgb_to_yuyv():
    run("rgb_to_yuyv", "rgb_to_yuyv", [RTL / "rgb_to_yuyv.v"], "cocotb_rgb_to_yuyv")


def test_tmds_symbol_check():
    run("tmds_symbol_check", "tmds_symbol_check", [RTL / "tmds_symbol_check.v"],
        "cocotb_tmds_symbol_check")


def _streamer(name, extra_params=None, env=None):
    mem = ROOT / "rtl" / "mem"
    if not (mem / "test_mjpeg.mem").exists():
        pytest.skip("rtl/mem/test_mjpeg.mem missing: run scripts/setup.sh")
    run(name, "udp_mjpeg_streamer", [RTL / "udp_mjpeg_streamer.v"],
        "cocotb_udp_mjpeg_streamer",
        {"MEM_FILE": vstr(mem / "test_mjpeg.mem"), "IDX_FILE": vstr(mem / "test_mjpeg_idx.mem"),
         "N_FRAMES": 5, "ROM_DEPTH": 131072, "FRAME_PERIOD_CYC": 30000, "FRAME_REPEAT": 1,
         **(extra_params or {})}, env)


def test_udp_mjpeg_streamer():
    _streamer("udp_mjpeg_streamer")


def test_udp_mjpeg_streamer_unicast():
    # Example addresses only (high IP octets exercise the header-checksum carry).
    _streamer("udp_mjpeg_streamer_unicast",
              {"DST_MAC": "48'h02AABBCCDDEE", "DST_IP": "32'hC0A80105",
               "SRC_IP": "32'hC0A801FE", "SRC_PORT": 6000, "DST_PORT": 6000},
              {"EXP_DST_MAC": "02aabbccddee", "EXP_DST_IP": "c0a80105",
               "EXP_SRC_IP": "c0a801fe", "EXP_PORT": "6000"})


def test_telemetry():
    mem = ROOT / "rtl" / "mem"
    if not (mem / "test_mjpeg.mem").exists():
        pytest.skip("rtl/mem/test_mjpeg.mem missing: run scripts/setup.sh")
    run("telemetry", "telemetry_top",
        [RTL / "telemetry.v", RTL / "udp_mjpeg_streamer.v", TESTS / "hdl" / "telemetry_top.v"],
        "cocotb_telemetry",
        {"MEM_FILE": vstr(mem / "test_mjpeg.mem"), "IDX_FILE": vstr(mem / "test_mjpeg_idx.mem")})


def test_jpeg_packetizer():
    run("jpeg_packetizer", "jpeg_packetizer", [RTL / "sync_fifo.v", RTL / "jpeg_packetizer.v"],
        "cocotb_jpeg_packetizer", {"MAX_PAYLOAD": 64, "BYTE_AW": 10})


def test_mjpeg_chain():
    if not MJZ.exists():
        pytest.skip("ip/mjpegZero missing: run scripts/setup.sh")
    run("mjpeg_chain", "jpeg_chain_top",
        [RTL / "sync_bit.v", RTL / "async_fifo.v", RTL / "video_to_axis.v", RTL / "rgb_to_yuyv.v",
         RTL / "mjpeg_encoder.v", *MJPEGZERO, TESTS / "hdl" / "jpeg_chain_top.v"],
        "cocotb_mjpeg_chain", {"IMG_W": 128, "IMG_H": 16, "GAP_CYC": 300, "QUALITY": 90})
