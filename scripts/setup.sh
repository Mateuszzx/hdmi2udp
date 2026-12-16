#!/usr/bin/env bash
# One-time setup after a fresh clone: fetch the third-party IP (not in git) at
# the exact commits this design was verified with, and generate the Ethernet
# test-ROM images (rtl/mem/*.mem, git-ignored). Safe to re-run: existing
# directories / files are left alone.
#
#   scripts/setup.sh
#
# Needs git and uv (https://docs.astral.sh/uv/); installs the Python tools'
# environment (.venv from pyproject.toml / uv.lock).
#
# ip/vivado-library  Digilent vivado-library, sparse: dvi2rgb + rgb2dvi only
#                    (repo MIT, dvi2rgb/rgb2dvi files BSD 3-clause)
# ip/mjpegZero       JPEG encoder (Apache-2.0 + Commons Clause:
#                    NON-COMMERCIAL use only without the author's permission)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DIGILENT_URL=https://github.com/Digilent/vivado-library.git
DIGILENT_REV=0362ce72d39eebc400fdabacff706ee7fa8ad564
MJPEGZERO_URL=https://github.com/lcapossio/mjpegZero
MJPEGZERO_REV=ca146c052b81e5e3dc80eb7c34b5f76736cfb1c3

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

echo "== Python environment (uv sync)"
uv sync

if [ ! -f rtl/mem/test_mjpeg.mem ] || [ ! -f rtl/mem/test_mjpeg_idx.mem ]; then
    echo "== generating the Ethernet test-ROM images"
    uv run python -I scripts/make_test_mjpeg.py
else
    echo "== rtl/mem/test_mjpeg*.mem present"
fi
echo "== setup done"
