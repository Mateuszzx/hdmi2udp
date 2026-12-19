#!/usr/bin/env bash
# One-time setup after a fresh clone: fetch the third-party IP (not in git) at
# the exact commits this design was verified with, and generate the Ethernet
# test-ROM images (rtl/mem/*.mem, git-ignored). Safe to re-run: existing
# directories / files are left alone.
#
#   scripts/setup.sh
#
# Also creates .env (network settings) from .env.example if it is missing.
#
# Needs git, curl and uv (https://docs.astral.sh/uv/); installs the Python tools'
# environment (.venv from pyproject.toml / uv.lock).
#
# ip/vivado-library  Digilent vivado-library, sparse: dvi2rgb + rgb2dvi only
#                    (repo MIT, dvi2rgb/rgb2dvi files BSD 3-clause)
# ip/mjpegZero       JPEG encoder (Apache-2.0 + Commons Clause:
#                    NON-COMMERCIAL use only without the author's permission)
# ip/bscan_spi       JTAG-to-SPI proxy bitstream (quartiq), for flashing over USB
# ip/hardh264        H.264 intra encoder in VHDL (Zexia/Andy Henson, BSD); the
#                    design uses its transform/CAVLC modules plus our patched
#                    copies in rtl/vendor/hardh264/
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DIGILENT_URL=https://github.com/Digilent/vivado-library.git
DIGILENT_REV=0362ce72d39eebc400fdabacff706ee7fa8ad564
MJPEGZERO_URL=https://github.com/lcapossio/mjpegZero
MJPEGZERO_REV=ca146c052b81e5e3dc80eb7c34b5f76736cfb1c3
BSCAN_URL=https://raw.githubusercontent.com/quartiq/bscan_spi_bitstreams
BSCAN_REV=07cc90782873463922e0a0ed1432ce3ed593ec41
HARDH264_URL=https://github.com/bcattle/hardh264
HARDH264_REV=ce5e6c4791bb82546fd8cd5d09af6fbc1523a5ed
BSCAN_SHA256=7a076d9c33c5241ce5189999fd823053bbbd90d914840075dff04bba30c001a6

mkdir -p ip
if [ ! -d ip/vivado-library ]; then
    echo "== fetching Digilent vivado-library (dvi2rgb, rgb2dvi)"
    git clone --filter=blob:none --no-checkout "$DIGILENT_URL" ip/vivado-library
    git -C ip/vivado-library sparse-checkout set ip/dvi2rgb/src ip/rgb2dvi/src
    git -C ip/vivado-library checkout -q "$DIGILENT_REV"
else
    echo "== ip/vivado-library present ($(git -C ip/vivado-library rev-parse --short HEAD))"
fi

if [ ! -d ip/mjpegZero ]; then
    echo "== fetching mjpegZero"
    git clone -q "$MJPEGZERO_URL" ip/mjpegZero
    git -C ip/mjpegZero checkout -q "$MJPEGZERO_REV"
else
    echo "== ip/mjpegZero present ($(git -C ip/mjpegZero rev-parse --short HEAD))"
fi

if [ ! -f ip/bscan_spi/bscan_spi_xc7a50t.bit ]; then
    echo "== fetching the JTAG-to-SPI flash proxy (scripts/program_usb.sh)"
    mkdir -p ip/bscan_spi
    curl -sSfL -o ip/bscan_spi/proxy.tmp "$BSCAN_URL/$BSCAN_REV/bscan_spi_xc7a50t.bit"
    echo "$BSCAN_SHA256  ip/bscan_spi/proxy.tmp" | sha256sum -c --quiet
    mv ip/bscan_spi/proxy.tmp ip/bscan_spi/bscan_spi_xc7a50t.bit
else
    echo "== ip/bscan_spi present"
fi

if [ ! -d ip/hardh264 ]; then
    echo "== fetching hardh264"
    git clone -q "$HARDH264_URL" ip/hardh264
    git -C ip/hardh264 checkout -q "$HARDH264_REV"
else
    echo "== ip/hardh264 present ($(git -C ip/hardh264 rev-parse --short HEAD))"
fi

echo "== Python environment (uv sync)"
uv sync

if [ ! -f rtl/mem/test_mjpeg.mem ] || [ ! -f rtl/mem/test_mjpeg_idx.mem ]; then
    echo "== generating the Ethernet test-ROM images"
    uv run python -I scripts/make_test_mjpeg.py
else
    echo "== rtl/mem/test_mjpeg*.mem present"
fi
if [ ! -f .env ]; then
    echo "== creating .env from .env.example (network settings; edit it, it is git-ignored)"
    cp .env.example .env
else
    echo "== .env present"
fi
echo "== setup done"
