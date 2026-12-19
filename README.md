# hdmi2udp — HDMI → MJPEG → UDP on a Numato Mimas A7

Captures 1280×720p60 HDMI on a Numato Mimas A7 (Artix-7 `xc7a50tfgg484-1`, RTL8211E PHY),
JPEG-encodes every frame in the FPGA and streams it over
gigabit Ethernet as UDP to a PC: 720p at 60 fps, roughly 25–100 Mbit/s depending on the content.

```
HDMI IN ─ dvi2rgb ─[DIP 5: colour bars]─ video_to_axis ─ rgb_to_yuyv ─ mjpegZero (Q90, 4:2:2)
        ─ jpeg_packetizer ─ udp_mjpeg_streamer ─ rgmii_tx ─ RTL8211E ─ PC
```

The HDMI OUT connector is not used (it was only a bring-up aid).

The original plan and board bring-up notes are in `Mimas_A7_getting_started_HDMI_capture.md`.

## Quick start

Requirements:
- Vivado 2026.2: free edition, Artix-7 device support;
- git;
- [uv](https://docs.astral.sh/uv/), which runs the Python tools in their own environment
  from `pyproject.toml` / `uv.lock`;
- for the cocotb tests only: Icarus Verilog 12 (`sudo apt install iverilog`).

```bash
scripts/setup.sh                                   # once: fetch ip/, uv sync, rtl/mem/, .env
mkdir -p build && cd build && ~/Xilinx/2026.2/Vivado/bin/vivado -mode batch -nojournal -log build.log \
    -source ../scripts/build.tcl                   # -> build/hdmi2udp_top.bit (~15 min)
```
The build prints `BUILD DONE WNS=… WHS=…`. If timing fails it prints `BUILD FAILED: TIMING`
and writes `hdmi2udp_top_TIMING_FAILED.bit` instead, so `hdmi2udp_top.bit` is always a
design that met timing.

**Power the board from its DC jack.** USB power alone is not enough once the DDR3 is active:
the board browns out within seconds and the FPGA falls back to the design in the flash (you
then see broadcast video and no telemetry).

**Program over the board's own USB port** (OpenOCD; no Vivado or external JTAG cable):
```bash
sudo apt install openocd                  # once
scripts/program_usb.sh detect             # is the FPGA reachable? changes nothing
scripts/program_usb.sh sram               # load build/hdmi2udp_top.bit, until power-off
scripts/program_usb.sh flash              # write it to the boot flash, verify, start it
```
Another bitstream can be given as the second argument. Afterwards the script reads the FPGA's
status register to check that the design started. Numato recommends the DC supply while
programming. The Vivado routes below need an external cable (e.g. Platform Cable USB II).

**Program over JTAG with Vivado** (temporary, until power-off): Vivado Hardware Manager → program
`build/hdmi2udp_top.bit`.

**Write to the configuration flash with Vivado** (loads at every power-up; replaces Numato's demo):
```bash
~/Xilinx/2026.2/Vivado/bin/vivado -mode batch -nojournal -nolog \
    -source scripts/program_flash.tcl -tclargs build/hdmi2udp_top.bit
```
The board's N25Q128A is listed in Vivado 2026.2 as `mt25ql128-spi-x1_x2_x4`. Add `mcs-only`
after the bitstream to only create `build/hdmi2udp_top.mcs`.

**Vivado project instead of the batch build:** the `.xpr` is not kept in git, because it
holds machine-specific paths. Create it once:
```bash
~/Xilinx/2026.2/Vivado/bin/vivado -mode batch -nojournal -nolog -source scripts/create_project.tcl
```
Then open `hdmi2udp.xpr` and run *Generate Bitstream*.
- After adding new source files, re-run `source scripts/add_sources.tcl` in the Tcl console.
- After source changes, use *Reset Synthesis Run*; Vivado sometimes re-uses a stale
  synthesis result.

**Network settings** live in `.env` (git-ignored), which `scripts/setup.sh` creates from
`.env.example`. `build.tcl`, `add_sources.tcl` and `mjpeg_udp_rx.py` read it; an environment
variable with the same name overrides a value. A change to the FPGA addresses needs a new
bitstream (in the Vivado project: re-source `scripts/add_sources.tcl`, then *Reset Synthesis
Run*).

| Setting | Default | Meaning |
|---|---|---|
| `HDMI2UDP_SRC_IP` | `192.168.1.128` | the FPGA's address (no DHCP, no ARP replies) |
| `HDMI2UDP_PORT` | `5000` | UDP source and destination port; also the receiver's default |
| `HDMI2UDP_TELEMETRY_PORT` | `5010` | destination port of the telemetry records |
| `HDMI2UDP_DST_IP` | empty | the PC's address; empty together with `DST_MAC` = broadcast |
| `HDMI2UDP_DST_MAC` | empty | the PC's wired MAC, or `auto` = read from `HDMI2UDP_PC_IFACE` on the build machine |
| `HDMI2UDP_PC_IFACE` | `enp8s0` | interface for `auto` |

Use unicast on a shared switch, so only the PC gets the stream, for example
`HDMI2UDP_DST_IP=192.168.1.5` and `HDMI2UDP_DST_MAC=auto`. The switch must be gigabit: the
design has no 10/100 mode. The build log shows the result, e.g.
`hdmi2udp Ethernet: unicast to 192.168.1.5 (…)`.

### PC side (once)
By default the stream is a UDP broadcast from `192.168.1.128:5000` to
`255.255.255.255:5000` (or unicast to the PC, see above). The wired port needs an address in
`192.168.1.0/24`, and the firewall must let it in:
```bash
nmcli con add type ethernet ifname enp8s0 con-name fpga ipv4.method manual \
    ipv4.addresses 192.168.1.100/24 ipv6.method ignore
nmcli con up fpga
sudo ufw allow in on enp8s0 to any port 5000 proto udp   # video
sudo ufw allow in on enp8s0 to any port 5010 proto udp   # telemetry
```

### Receive
```bash
uv run scripts/mjpeg_udp_rx.py              # window + stats once per second
uv run scripts/mjpeg_udp_rx.py --size 960x540   # initial window size
uv run scripts/mjpeg_udp_rx.py --no-show    # stats only
uv run scripts/mjpeg_udp_rx.py --save dir   # also write every frame as .jpg
ffplay -f mjpeg -framerate 60 -fflags nobuffer -flags low_delay udp://0.0.0.0:5000
```
The window can take any size, so a tiling window manager can place it freely; the picture
keeps its 16:9 shape with black borders. `f` toggles fullscreen, `q` or `Esc` quits. When the
window is at most half the picture size, frames are decoded at half resolution, which saves
CPU. Receiving runs in its own thread, so a slow window only skips frames (`shown` < `fps`).
In the stats line, `broken` counts discarded frames (end marker never arrived, packets lost
inside, or not decodable) and `dropped` counts packets lost in the PC's socket buffer (0 unless
the PC is too slow).

Several receivers can share the video port only while the FPGA broadcasts. With unicast, one
program receives everything; the others get nothing.

### Telemetry and dashboard
The FPGA also sends an 80-byte status record (version 2) twice a second to
`HDMI2UDP_TELEMETRY_PORT`:
- input timing, pixel clock and HDMI bit errors per channel;
- encoder frame rate, broken-frame and overflow counters;
- FPGA die temperature, uptime and DIP switches;
- DDR3: calibration, memory-test passes, read-back errors and test speed.

`telemetry.py` also reads the 64-byte version-1 records of older bitstreams.

The layout is in `rtl/telemetry.v`.
```bash
uv run scripts/telemetry.py                 # one line per record
uv run scripts/telemetry.py --json >> log.jsonl
uv run --group app streamlit run scripts/dashboard.py   # browser dashboard
```
The dashboard shows the live picture next to the status, charts of the last 1–15 minutes
(bit rate, HDMI bit errors per channel, JPEG frame rate, temperature), all readings, and a CSV
download. It is only reachable from this PC (`.streamlit/config.toml`).
- Only one program can own a port. Switch the dashboard's *Video* off to run
  `mjpeg_udp_rx.py` at the same time.
- Stop `telemetry.py` while the dashboard runs.

**Source:** send 1280×720 @ 60 Hz. A PC works cleanly. A Raspberry Pi 5 causes
content-dependent TMDS bit errors on this board (see the link diagnostics below).
If colours look orange, check the source PC's *Night Light*: it tints the HDMI signal itself.

## Board controls

DIP switches are numbered as printed on the board; ON = 1. Settings 0–7 are selected with
DIP 1–3 (DIP 3 is the most significant bit).

| DIP | Function |
|---|---|
| 1–3 | 7-segment setting 0–7 |
| 4 | raw mode: show values even without valid frames; on the diagnostics page it selects strict symbol counts and the encoder counters |
| 5 | colour bars instead of the input in the live stream (needs a source for the pixel clock) |
| 6 | diagnostics page |
| 7 | Ethernet source: OFF = live HDMI, ON = built-in test sequence (4 JPEGs of 640×360, 1 s loop) |
| 8 | H.264 build (default): OFF = H.264, ON = MJPEG (switches at the next frame; H.264 restarts with an IDR picture). MJPEG-only builds: test-sequence rate OFF = 60 fps, ON = 100 fps |

**Reset button:** resets everything and holds HPD low for 0.5 s, so the source re-reads the EDID.

| LED | Meaning |
|---|---|
| 0 | 1 Hz heartbeat, system clock |
| 1 | MMCM locked |
| 2 | HDMI clock recovered (`pLocked`) |
| 3 | 1 Hz heartbeat from the pixel clock (1 Hz only at 74.25 MHz) |
| 4 | VSync seen (sticky) |
| 5 | valid video (≥ 2 full frames, still arriving) |
| 6 | timing is 1280×720 / 1650×750; **the encoder only runs while this is on** (or DIP 5) |
| 7 | HPD driven high |

### 7-segment display
`----` means no lock, no valid frames, or a value above 9999.

| Setting | Main page (DIP 6 OFF) | Expected | Diagnostics page (DIP 6 ON) | … with DIP 4 ON |
|---|---|---|---|---|
| 0 | fps | `60` | link errors/s, ch 0 (blue) | strict symbol violations/s, ch 0 |
| 1 | active width | `1280` | link errors/s, ch 1 (green) | strict, ch 1 |
| 2 | active height | `720` | link errors/s, ch 2 (red) | strict, ch 2 |
| 3 | total width | `1650` | eye width ch 0 (IDELAY taps) | overflow flags `v p` (video FIFO, packet buffer) |
| 4 | total height | `750` | eye width ch 1 | frames without EOI at the encoder output |
| 5 | pixel clock MHz | `74.25` | eye width ch 2 | frames without EOI sent to Ethernet |
| 6 | hsync width | `40` | alignment errors `r g b` | encoder frames/s (`60`) |
| 7 | lines/s with a wrong width | `0` | clock lock losses | peak packet-buffer fill, KB (of 32) |

How to read the diagnostics:
- **Link errors** count real TMDS bit errors and should be 0.
- **Strict violations** can be high even on a clean link: some sources (the Pi 5) don't follow
  the strict DVI encoding rules.
- **Eye width:** one bit is about 17 taps; more than 8 is comfortable.
- **Encoder counters** are cumulative since reset:
  - setting 4 > 0: the encoder itself produced a broken frame;
  - setting 4 = 0 but setting 5 > 0: bytes were lost in the packet path.

## Simulation

```bash
scripts/sim.sh                 # all unit testbenches (a few minutes)
scripts/sim.sh tb_top          # full chain: TB rgb2dvi source -> real dvi2rgb + UNISIM (~8 min)
GUI=1 scripts/sim.sh tb_top    # with waveforms
```
Every testbench is self-checking and prints `TEST PASSED` / `TEST FAILED`; `sim.sh` ends
with `ALL PASSED` or `SOME TESTS FAILED`.

| Testbench | Checks |
|---|---|
| `tb_bin2bcd` | binary → BCD, exhaustive |
| `tb_ddr3_memtest` | DDR3 memory test against a MIG native-port model (random stalls, read latency): clean passes, handshakes, an injected stuck bit is caught |
| `tb_cdc_bus_handshake` | multi-bit clock-domain crossing |
| `tb_timing_meter` | timing measurement, both sync polarities, glitch rejection |
| `tb_tmds_link_diag` | TMDS symbol checker vs. a reference DVI encoder, error injection per channel |
| `tb_hdmi_monitor` | every 7-segment setting on both pages |
| `tb_udp_mjpeg` | every Ethernet/IP/UDP field + FCS, ROM payload, both frame rates; writes a `.pcap` |
| `tb_enc_diag` | JPEG marker checkers, fps, peak level |
| `tb_rgb_to_yuyv` | bit-identical to mjpegZero's own converter (200k random pixels, backpressure) |
| `tb_hdmi_jpeg` | video → encoder → packetizer → UDP; the JPEGs are decoded and the colour bars checked |
| `tb_top` | whole design: TMDS in → measurement, received pixels, link diagnostics, live JPEG frames over Ethernet, telemetry record incl. die temperature (built without the DDR3 controller: no memory model) |

For `tb_top`, `sim.sh` compiles two simulation-only patched copies of Digilent files; the
originals and the synthesized design are untouched:
- `TMDS_Decoder`: the blank-search timeout is cut from 50 ms to 5 µs;
- `ChannelBond`: the FIFO pointers wrap explicitly (synthesis wraps them silently, but the
  simulator flags a range error).

### cocotb tests (Icarus Verilog)

A second, faster test suite in Python ([cocotb](https://www.cocotb.org/) 2.x, installed by
`uv sync` as a dev dependency) runs on the open-source Icarus simulator, so it needs no
Vivado:
```bash
uv run pytest tests/                # all, ~15 s
uv run pytest tests/ -k chain -s    # one test, with its log
WAVES=1 uv run pytest tests/ -k streamer   # also dump waveforms (.fst in sim_build/cocotb/)
```

| Test | Checks |
|---|---|
| `rgb_to_yuyv` | against a Python JFIF model, 20k random pixels with random valid/ready stalls |
| `tmds_symbol_check` | all 1024 10-bit symbols against a Python DVI encoder (464 legal) |
| `jpeg_packetizer` | random frames (1–1000 bytes, random gaps) split into packets and reassembled; sticky overflow at capacity |
| `udp_mjpeg_streamer` (+ `_unicast`) | every packet parsed (preamble, FCS, IPv4 checksum, lengths, addresses); ROM frames identical to the ROM file; live packets unchanged; the second run uses unicast addresses and another port |
| `telemetry` | telemetry records between live and ROM video: every field decoded by `scripts/telemetry.py`, video bytes unchanged |
| `mjpeg_chain` | video → `video_to_axis` → `rgb_to_yuyv` → mjpegZero; every JPEG complete, decoded with Pillow, PSNR equal to Pillow's own Q90 4:2:2 encoding |

The Python models are in `tests/models.py`. `tb_top` stays on xsim: it needs VHDL and
Xilinx primitives that Icarus cannot simulate.

### Offline check of a simulated stream


`uv run scripts/mjpeg_udp_rx.py --pcap sim_build/tb_udp_mjpeg/udp_mjpeg.pcap --ref build/test_mjpeg --repeat 2`.

## Repository layout

```
rtl/
  hdmi2udp_top.v        top level (board controls documented in its header)
  clk_gen.v             MMCM: 200 MHz (IDELAY ref), 100 MHz (system), 125 MHz + 125 MHz/+90° (RGMII)
  hdmi_monitor.v        timing_meter + tmds_link_diag + CDC + 7-segment pages + status flags
  timing_meter.v        h/v active/total/sync, polarity, fps, pixel clock, line-width errors
  tmds_link_diag.v      per-channel TMDS link errors (tmds_symbol_check.v)
  video_timing_gen.v    CEA 720p raster + colour bars (DIP 5 pattern, TB stimulus)
  video_to_axis.v       DE-framed video -> AXI-Stream frames, async FIFO to 125 MHz
  rgb_to_yuyv.v         pipelined RGB -> YUYV (bit-identical to mjpegZero's, meets 125 MHz)
  mjpeg_encoder.v       mjpegZero wrapper (lite mode, YUYV input, AXI-Lite enable)
  jpeg_packetizer.v     JPEG bytes -> 32 KB FIFO + packet descriptors (<= 1400 B)
  udp_mjpeg_streamer.v  Ethernet/IPv4/UDP framing + CRC32; live packets or test ROM
  rgmii_tx.v            GMII -> RGMII DDR outputs, forwarded TXC
  enc_diag.v            MJPEG path health counters for the display
  telemetry.v           80-byte status record, sent as UDP by udp_mjpeg_streamer.v
  ddr3_memtest.v        endless write/read-back test of the DDR3 (MIG native port)
  ddr3/ddr3_mig.prj     DDR3 controller settings (MIG 7-series; generated by gen_mig.tcl)
  die_temp.v            FPGA die temperature (XADC)
  async_fifo.v, sync_fifo.v, cdc_bus_handshake.v, sync_bit.v, reset_sync.v,
  seven_seg_mux.v, bin2bcd.v, heartbeat.v
  vendor/               patched Digilent dvi2rgb / TMDS_Decoder / TMDS_Clocking
                        (debug outputs, selectable MMCM bandwidth; changes marked HDMI2UDP PATCH)
  mem/                  test-ROM images (generated, git-ignored)
sim/                    xsim testbenches (above)
  h264/tb_h264_eval.vhd hardh264 720p evaluation testbench (copy of its h264topsim.vhd)
tests/                  cocotb tests: test_hdl.py (pytest runner), cocotb_*.py, models.py,
                        hdl/jpeg_chain_top.v (encoder-chain wrapper)
constraints/mimas_a7_m1.xdc
scripts/
  setup.sh              fetch ip/ (pinned commits), uv sync, generate rtl/mem/, create .env
  eth_config.tcl        reads .env -> Ethernet generics (used by build.tcl, add_sources.tcl)
  create_project.tcl    create hdmi2udp.xpr (Vivado GUI flow)
  build.tcl             non-project batch build -> build/hdmi2udp_top.bit
  gen_mig.tcl           generates the DDR3 controller (MIG) into build/ip/
  add_sources.tcl       add everything to hdmi2udp.xpr
  program_usb.sh        program FPGA or flash over the board's USB (OpenOCD)
  bit2bin.py            .bit -> raw flash image, checks the part (used by program_usb.sh)
  program_flash.tcl     write a bitstream to the configuration flash (Vivado + JTAG cable)
  sim.sh                xsim runner
  mjpeg_udp_rx.py       PC receiver / viewer / offline pcap check
  telemetry.py          telemetry receiver; record parser shared with the dashboard
  dashboard.py          Streamlit dashboard: picture, status, history charts
  make_test_mjpeg.py    generates the test-ROM JPEG sequence
  check_jpeg_pcap.py    decodes JPEGs from a simulation pcap and checks the colour bars
  h264_eval.py          hardh264 vs JPEG at 720p in xsim: size, PSNR, cycles; ffmpeg-decoded
  h264_synth.tcl        hardh264 out-of-context synthesis: size and Fmax on the xc7a50t
pyproject.toml, uv.lock Python tools' and test dependencies (uv)
.env.example            network settings template (copied to the git-ignored .env)
LICENSE                 Apache-2.0 (own code; third-party licences: see "Licence")
ip/                     third-party, not in git (scripts/setup.sh):
  vivado-library/       Digilent dvi2rgb (design) + rgb2dvi (tb_top source)
  mjpegZero/            JPEG encoder
  bscan_spi/            JTAG-to-SPI proxy for flashing over USB
```

## Design notes

**Clocking.** The board clock (H4) and the HDMI RX clock (K4) share clock region X1Y1,
which has one MMCM and one PLL:
- `dvi2rgb` takes the X1Y1 MMCM (bandwidth `HIGH`, which tracks source jitter better);
- `clk_gen`'s MMCM is fed through a BUFG so it can sit in another region; Vivado
  currently places it in X1Y0.
- X1Y0 is the clock region of the DDR3 bank (34). A DDR3 MIG needs its MMCM and PLL, so
  `clk_gen` must then be LOCed to another region (X0Y0, X0Y1 or X0Y2 are free).

**Ethernet.**
- Transmit only, 1000 Mb/s RGMII.
- The RTL8211E on this board has no internal TX delay, so TXC is driven from a +90° clock.
  This was verified on the board: 0° loses every frame.
- No ARP and no UDP checksum (legal for IPv4); the IP header checksum is computed per packet.
- Frames shorter than the Ethernet minimum (60 bytes before the FCS) are zero-padded; small
  last H.264 chunks would otherwise be dropped by the receiving NIC as runts.
- Live packets are sent as soon as the encoder produces data. The test ROM is paced by a
  frame timer.

**Encoder throughput.** mjpegZero encodes one 8×8 block per 64 clocks. At 125 MHz, one
8-line MCU row of 720p 4:2:2 takes 164 µs; the same 8 lines of video arrive in 178 µs.
The encoder therefore keeps up at 720p60 with about 8 % margin, but needs a 125 MHz clock
or faster.

**Timing.** The design meets timing at 125 MHz with a small margin (setup slack about
+0.3 ns). The 125 MHz ↔ 100 MHz diagnostics crossing has an explicit `set_max_delay
-datapath_only` constraint in the XDC.

**Resources** (`xc7a50t`): about 3.9k LUTs (12 %), 5.5k FFs, 50.5 of 75 BRAM tiles,
20 of 120 DSPs.

## Credits

This project builds on the work of others:

- **mjpegZero** by **Leonardo Capossio — bard0 design**
  (https://github.com/lcapossio/mjpegZero, commit `ca146c0`) provides the JPEG encoder core,
  used unmodified from `ip/mjpegZero/rtl/`. `rtl/rgb_to_yuyv.v` is derived from its
  `rtl/rgb_to_ycbcr.v`: re-pipelined for 125 MHz, with bit-identical output.
- **Digilent** (https://github.com/Digilent/vivado-library, commit `0362ce7`) provides the HDMI
  receiver `dvi2rgb` and the EDID `dgl_720p_cea.data`; its transmitter `rgb2dvi` is used only
  as the HDMI source in the `tb_top` simulation.
  `rtl/vendor/dvi2rgb.vhd`, `TMDS_Decoder.vhd` and `TMDS_Clocking.vhd` are modified copies;
  each change is marked `HDMI2UDP PATCH`.
- **Numato Lab** provides the Mimas A7 board, schematic and reference constraints. Pin
  assignments in `constraints/mimas_a7_m1.xdc` follow Numato's `MimasA7.xdc`.
- **jpeg_open** by lulinchen (https://github.com/lulinchen/jpeg_open) was evaluated as an
  alternative encoder but not used: no code from it is included.

## Limits

- **Input resolution:** only 1280×720 is encoded (`ENC_W`/`ENC_H`). Other resolutions are
  still measured and reported.
- **The EDID** (`dgl_720p_cea.data`, from Digilent) advertises a DVI sink with 720p
  preferred, so sources send plain RGB without HDMI data islands.
- **Commercial use** needs mjpegZero's licensor's permission (see *Licence*).

## Licence

Copyright 2026 Mateuszzx.

hdmi2udp's own code is licensed under the **Apache License, Version 2.0**; see
[`LICENSE`](LICENSE). The exceptions below keep their own licences.

### Third-party code in this repository

| File | Origin | Licence |
|---|---|---|
| `rtl/vendor/dvi2rgb.vhd`, `rtl/vendor/TMDS_Decoder.vhd`, `rtl/vendor/TMDS_Clocking.vhd` | Modified copies of Digilent vivado-library `ip/dvi2rgb/src/` | BSD 3-clause, (c) 2014–2015 Digilent Incorporated. The full text is kept in each file's header. |
| `rtl/rgb_to_yuyv.v` | Derived from mjpegZero `rtl/rgb_to_ycbcr.v` | Apache-2.0 **with the Commons Clause License Condition v1.0**, (c) 2026 Leonardo Capossio — bard0 design. Notice in the file header. |

### Third-party code fetched by `scripts/setup.sh` (not in this repository)

| Directory | Project | Licence |
|---|---|---|
| `ip/vivado-library/` | Digilent vivado-library: `dvi2rgb`, `rgb2dvi`, the EDID | Repository MIT; the dvi2rgb/rgb2dvi source files carry BSD 3-clause headers |
| `ip/mjpegZero/` | mjpegZero by Leonardo Capossio — bard0 design | Apache-2.0 with the Commons Clause v1.0 |
| `ip/bscan_spi/` | JTAG-to-SPI proxy bitstream, https://github.com/quartiq/bscan_spi_bitstreams (QUARTIQ GmbH) | MIT |

Python packages installed by `uv sync` (see `uv.lock`):
- numpy: BSD 3-clause;
- opencv-python: Apache-2.0 for OpenCV, MIT for the packaging;
- Pillow: MIT-CMU.

### mjpegZero: Commons Clause notice

mjpegZero, and `rtl/rgb_to_yuyv.v` derived from it, are provided under the Apache License 2.0
subject to the **Commons Clause License Condition v1.0**. The License does not grant the
right to **Sell** the Software, meaning to provide to third parties, for a fee or other
consideration, a product or service whose value derives entirely or substantially from the
functionality of the Software.

- Licensor: Leonardo Capossio — bard0 design.
- Non-commercial use, research, education and personal projects are freely permitted.
- For commercial use, contact the licensor: hello@bard0.com.

**A bitstream built from this repository contains mjpegZero. Distributing or using it
commercially needs the licensor's permission**, even though hdmi2udp's own code is
Apache-2.0.
