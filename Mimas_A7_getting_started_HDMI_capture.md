# Mimas A7: getting started in Vivado 2026.2 → first HDMI capture from a Raspberry Pi 5

This is **milestone 1** of the FPGA HDMI2UDP project. It builds on
[`Mimas_A7_HDMI_to_MJPEG_UDP_plan.md`](../Mimas_A7_HDMI_to_MJPEG_UDP_plan.md) (encoder choice, Ethernet,
GStreamer receiver). That plan stays valid; this one covers the part before it: tools, board
bring-up, and a reliable HDMI receive path, with a Raspberry Pi 5 as a known-good source
instead of the Walksnail VRX.

**Goal of milestone 1:** the RPi 5 desktop appears on a monitor connected to the Mimas A7
**HDMI OUT**, after passing through the FPGA (HDMI IN → decode to RGB → re-encode → HDMI OUT),
and an ILA/LED readout confirms the measured timing is 1280×720 @ 60 Hz.

---

## 0. What the references actually give you

| Source | What's useful | Gaps |
|---|---|---|
| [numato/Mimas-A7](https://github.com/numato/Mimas-A7) | `MimasA7_TopModule` (LEDs, 7‑seg, clock H4, reset M2), `MimasA7_HDMI_Out` (DVI encoder in VHDL, HDMI OUT pins, Clocking Wizard), `MimasA7_Ethernet` (MicroBlaze + AXI Ethernet block design), SD card, MicroBlaze hello world. Prebuilt `.bit`/`.bin` for each. | **No HDMI input example.** No DDR3 example. Everything was built in **Vivado 2022.1**. Projects use the bare part `xc7a50tfgg484-1`, not board files. |
| [Product page](https://numato.com/product/mimas-a7-artix-7-fpga-development-board) / [V2.0–V3.x docs](https://numato.com/docs/mimas-artix-7-fpga-development-board-with-ddr-sdram-and-gigabit-ethernet) | **Your board (RTL8211E PHY) is a pre‑V4.0 revision.** That page has the matching XDC downloads ([V3.0](https://numato.com/download/mimas-a7-v3-0-constraints-file/), [V2.0](https://numato.com/download/mimas-a7-constraints-for-vivado/)) and schematics ([V3.1](https://numato.com/wp-content/uploads/2018/06/MimasA7_V3.1_Sch.pdf), [V2.0](https://numato.com/wp-content/uploads/2018/06/MimasA7.pdf)). HDMI ports go through an **IP4776CZ38** buffer (ESD + DDC/HPD level shifting). | Pick the XDC/schematic matching the revision printed on your board. Don't use the V4.0 files (different PHY). |
| [Digilent vivado-library](https://github.com/Digilent/vivado-library) | **`dvi2rgb`** (TMDS receiver with built-in EDID/DDC emulation) and **`rgb2dvi`** (TMDS transmitter), both for 7‑series. | Packaged for older Vivado; expect IP upgrade prompts (see §3). |
| [litex-boards `numato_mimas_a7.py`](https://github.com/litex-hub/litex-boards/blob/master/litex_boards/platforms/numato_mimas_a7.py) | A community pin map that includes **HDMI IN** and the **RTL8211E** RGMII pins (used below). | Written for the RTL8211E-era board, so it should match yours. Still cross-check it against Numato's V3.0/V2.0 XDC. |

> ✅ **Board revision:** you have the **RTL8211E** Ethernet PHY, so this is a **V2.0/V3.x** board, and the
> existing plan's RTL8211E assumptions hold. (V4.0 boards switched to a KSZ9031. Ignore any V4.0 files.) Use the
> V3.0 XDC (or V2.0 if your silkscreen says so) for all pin checks.

---

## 1. Install and set up the tools

1. **Vivado 2026.2** (free Standard edition covers the XC7A50T). During install, select
   **7 Series** device support only to save ~40 GB. Include **Vitis** only if you plan to use
   MicroBlaze later (the Numato Ethernet example uses it; the MJPEG path in the main plan does not).
2. **Cable drivers**: the board's JTAG is an FT2232H on USB‑C. On Windows the Vivado installer
   adds Digilent/FTDI cable drivers. On Linux run
   `<Vivado>/data/xicom/cable_drivers/lin64/install_script/install_drivers/install_drivers` as root.
   Numato's docs also mention FTDI **D2XX** drivers. Install those if Hardware Manager doesn't see the board.
3. Leave jumpers **P3/P8** at their default **JTAG** position (1‑3, 4‑6). That routes FT2232H channel B to
   JTAG, which Vivado uses. On V3.x, header **P2** selects power (1‑2 USB, 2‑3 DC jack). Switch **S12** is power on/off.
   USB power is fine for these experiments. Use a 5–12 V DC supply once Ethernet and DDR3 are active.
4. **Smoke test** before writing any HDL. In Vivado: *Open Hardware Manager → Open Target → Auto
   Connect*. You should see `xc7a50t_0`. Program the **prebuilt** `MimasA7_TopModule/Bitstream/*.bit`
   (running LEDs + 7‑seg) and then `MimasA7_HDMI_Out/Bitstream/*.bit` with a monitor on **HDMI OUT**.
   If both work, the board, cable, and HDMI output are confirmed good.

## 2. Create your own project (don't build inside Numato's)

Numato's `.xpr` files are 2022.1 projects. Opening them in 2026.2 works (Vivado offers to upgrade
the project and its Clocking Wizard IP), and that is fine for *studying* them. Start your own project for real work:

```
fpga-hdmi2udp/
├── rtl/            # your top level + modules (VHDL or Verilog)
├── constraints/    # mimas_a7.xdc (trimmed copy of Numato's V3.0 (or V2.0) XDC)
├── ip/             # git submodule: Digilent/vivado-library (or just the dvi2rgb/rgb2dvi src)
├── scripts/        # create_project.tcl, build.tcl
└── README.md
```

- Part: **`xc7a50tfgg484-1`** (same as Numato. Board files are optional and only matter for
  block-design automation).
- Keep the project **re-creatable from Tcl**: once it works, run *File → Project → Write Tcl* and commit
  that plus `rtl/`, `constraints/`. Don't commit `.runs/`, `.cache/`, `.gen/`.
- Put these at the top of the XDC (from Numato's examples):
  ```tcl
  set_property CFGBVS VCCO [current_design]
  set_property CONFIG_VOLTAGE 3.3 [current_design]
  set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
  ```

## 3. Get `dvi2rgb` / `rgb2dvi` into Vivado 2026.2

Pick one of these two options:

- **A. As IP (block design or IP catalog).** *Settings → IP → Repository → add* `vivado-library/ip`.
  Vivado will mark them "locked / needs upgrade" or "packaged with older version". *Report IP Status →
  Upgrade* usually works. If it refuses, use option B.
- **B. As plain RTL (recommended, version-proof).** Add the VHDL files in `ip/dvi2rgb/src/*.vhd` and
  `ip/rgb2dvi/src/*.vhd` straight to your project, plus `dvi2rgb.xdc` (scoped to the instance with
  `SCOPED_TO_REF`). Instantiate the entities directly and set the generics yourself.

`dvi2rgb` generics for this milestone:

| Generic | Value | Why |
|---|---|---|
| `kEmulateDDC` | `true` | FPGA answers EDID over DDC, so the Pi sees a "monitor". |
| `kEdidFileName` | `"dgl_720p_cea.data"` | Advertises 1280×720 as the preferred mode. |
| `kClkRange` | `2` | MMCM multiplier for 60–120 MHz pixel clocks (720p = 74.25 MHz). Use 1 for ≥120 MHz (1080p). |
| `kDebug` | **`false`** | Default is `true`, which instantiates internal ILA cores you don't have. |
| `kRstActiveHigh` | `true` | Match your reset. |
| `kAddBUFG` | `true` | Pixel clock on a global buffer, which you need to drive other logic. |

Useful detail: the bundled EDIDs have a CEA extension but **no HDMI vendor block**, so the Pi
(Linux vc4 driver) treats the sink as **DVI** and sends no audio/data islands. That's what you
want, because `dvi2rgb` only understands DVI (control-period sync, no TERC4 data islands).

## 4. Pin map for HDMI IN / OUT

Take these from the litex platform file and **verify every line against Numato's V3.0 (or V2.0) XDC**
before building:

```tcl
## 100 MHz clock and reset button (same as Numato examples)
set_property -dict {PACKAGE_PIN H4 IOSTANDARD LVCMOS33} [get_ports clk100]
set_property -dict {PACKAGE_PIN M2 IOSTANDARD LVCMOS33} [get_ports btn_rst]
create_clock -period 10.000 -name clk100 [get_ports clk100]

## HDMI IN (sink)
set_property -dict {PACKAGE_PIN K4 IOSTANDARD TMDS_33} [get_ports hdmi_rx_clk_p]
set_property -dict {PACKAGE_PIN J4 IOSTANDARD TMDS_33} [get_ports hdmi_rx_clk_n]
set_property -dict {PACKAGE_PIN K1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_p[0]}]
set_property -dict {PACKAGE_PIN J1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_n[0]}]
set_property -dict {PACKAGE_PIN M1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_p[1]}]
set_property -dict {PACKAGE_PIN L1 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_n[1]}]
set_property -dict {PACKAGE_PIN P2 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_p[2]}]
set_property -dict {PACKAGE_PIN N2 IOSTANDARD TMDS_33} [get_ports {hdmi_rx_n[2]}]
set_property -dict {PACKAGE_PIN J2 IOSTANDARD LVCMOS33} [get_ports hdmi_rx_scl]
set_property -dict {PACKAGE_PIN H2 IOSTANDARD LVCMOS33} [get_ports hdmi_rx_sda]
set_property -dict {PACKAGE_PIN G2 IOSTANDARD LVCMOS33} [get_ports hdmi_rx_hpd]   ;# drive '1'
create_clock -period 13.468 -name tmds_rx_clk [get_ports hdmi_rx_clk_p]          ;# 74.25 MHz (720p)

## HDMI OUT (source), same as Numato's HDMI_Out example
set_property -dict {PACKAGE_PIN L3 IOSTANDARD TMDS_33} [get_ports hdmi_tx_clk_p]
set_property -dict {PACKAGE_PIN K3 IOSTANDARD TMDS_33} [get_ports hdmi_tx_clk_n]
set_property -dict {PACKAGE_PIN B1 IOSTANDARD TMDS_33} [get_ports {hdmi_tx_p[0]}]
set_property -dict {PACKAGE_PIN A1 IOSTANDARD TMDS_33} [get_ports {hdmi_tx_n[0]}]
set_property -dict {PACKAGE_PIN E1 IOSTANDARD TMDS_33} [get_ports {hdmi_tx_p[1]}]
set_property -dict {PACKAGE_PIN D1 IOSTANDARD TMDS_33} [get_ports {hdmi_tx_n[1]}]
set_property -dict {PACKAGE_PIN G1 IOSTANDARD TMDS_33} [get_ports {hdmi_tx_p[2]}]
set_property -dict {PACKAGE_PIN F1 IOSTANDARD TMDS_33} [get_ports {hdmi_tx_n[2]}]
```

Notes:
- **HPD**: the Pi only reads EDID and starts sending video after it sees hot‑plug. Drive `hdmi_rx_hpd`
  high once `dvi2rgb` is out of reset. Pulsing it low for ~500 ms forces the Pi to re‑read EDID, which
  is handy after you change the EDID file.
- An older litex file also mentions a possible buffer enable on **R3** (marked FIXME). Check the V3.1
  schematic around the IP4776 for any enable pin and drive it if present.
- In 2026.2, if `create_clock` on the TMDS port triggers the PDRC‑34 MMCM VCO DRC mentioned in
  `dvi2rgb.xdc`, keep the period consistent with `kClkRange` (13.468 ns with range 2 is fine).

## 5. Set up the Raspberry Pi 5 source

Pi 5 runs the KMS display driver, so the legacy `config.txt` options **`hdmi_group` / `hdmi_mode`
are ignored**. Use these instead:

1. Use the **HDMI0** port (next to USB‑C power) with a **micro‑HDMI → HDMI** cable. Use a short,
   good-quality cable at first.
2. Force the mode on the kernel command line. Append to the single line in
   `/boot/firmware/cmdline.txt`:
   ```
   video=HDMI-A-1:1280x720@60D
   ```
   `D` forces the output on even if hot-plug/EDID fails. That's useful while the FPGA side is still
   being debugged.
3. Optional but helpful: boot **Pi OS Lite** (text console) or set the desktop to 720p in *Screen
   Configuration*, and disable screen blanking (`raspi-config → Display → Screen Blanking → No`).
   A static, high-contrast test image is easiest to judge: `sudo apt install fbi`, then display a
   colour-bar PNG. With the desktop, a full-screen colour-bar image works too.
4. Check what the Pi negotiated: `kmsprint` (or `modetest -c`) shows the mode, and
   `cat /sys/class/drm/card*-HDMI-A-1/edid | edid-decode` shows the EDID the FPGA served. It should
   say "Digilent" and list 1280×720 as preferred.

**Why 720p60 first:** it's the default `dvi2rgb` EDID, a 74.25 MHz pixel clock (742.5 Mb/s per TMDS lane,
comfortably inside the -1 Artix‑7's ~950 Mb/s ISERDES budget), and it matches the VRX's 720p60 mode in
the main plan. **640×480@60** (25.175 MHz) is a fallback, but it needs a custom EDID and `kClkRange = 5`
(MMCM VCO ≈ 630 MHz, just inside the 600 MHz minimum). Treat it as plan B, not as the starting point.
**1080p60** (148.5 MHz → 1.485 Gb/s per lane) is above what the -1 part's I/O is rated for. It sometimes works but don't rely on it.

## 6. Milestone-1 design: HDMI passthrough + measurement

```
               ┌──────────── Clocking Wizard (MMCM) ───────────┐
clk100 (H4) ──►│ clk_out1 = 200 MHz  → dvi2rgb.RefClk          │
               │ locked              → reset logic             │
               └───────────────────────────────────────────────┘
RPi5 HDMI0 ──TMDS──► dvi2rgb ──(PixelClk 74.25 MHz, RGB888, DE/HS/VS)──┬──► rgb2dvi ──TMDS──► HDMI OUT ──► monitor
              ▲   (EDID over DDC, HPD = '1')                          │
              └── DDC SCL/SDA                                         └──► timing_meter ──► ILA + LEDs / 7‑seg
```

Build it in four small steps. Each step gives you a bitstream you can test:

1. **Clocks & heartbeat.** Clocking Wizard: 100 MHz in → 200 MHz out (RefClk). Blink an LED from
   the 200 MHz clock, and show `locked` on another LED. Confirms clock, reset polarity (Numato's docs say
   reset button S3 on M2 is **active-high**), and your build flow.
2. **Receiver only.** Instantiate `dvi2rgb` (generics from §3), `aRst = not mmcm_locked`, HPD = '1'.
   Show on LEDs: `pLocked` (recovered PixelClk/SerialClk stable), a ~1 Hz blink divided from `PixelClk`,
   and a sticky "saw VSync" flag. Plug in the Pi. **Success = lock LED on and steady, blink at the right
   rate, VSync flag set.** Channel alignment isn't exposed as a port, so step 3 checks it via timing.
3. **Timing meter + ILA.** In the `PixelClk` domain, count pixels per line (DE high), active lines per
   frame, total clocks per line/frame, and frames per second (gate with a 1 s window from clk100, synced
   across). Expected for 720p60: **1280 active × 720 lines, 1650 × 750 total, 60 fps, 74.25 MHz.**
   Show fps or line count on the 7‑seg (reuse Numato's `MimasA7SevenSegmentDisplay.vhd`). Add an **ILA**
   (*IP Catalog → ILA*, or *Set Up Debug* after synthesis) on `vid_pVDE`, `vid_pHSync`, `vid_pVSync`,
   `vid_pData[23:0]`, and the counters, clocked by `PixelClk`. Trigger on VSync rising edge and check
   that pixel values match the colour bars.
   *Note:* `dvi2rgb` outputs `vid_pData` as **R[23:16], B[15:8], G[7:0]** (DVI channel order). Swap
   to RGB yourself if you need to.
4. **Loopback to HDMI OUT.** Add `rgb2dvi` (`kGenerateSerialClk = true`, `kClkRange = 2`, reset = `not pLocked`), clocked by
   `dvi2rgb`'s `PixelClk`, and feed it `vid_pData`/`pVDE`/`pHSync`/`pVSync` directly. **Milestone done
   when the Pi desktop shows on the monitor**, stable for minutes, with no sparkles.
   (Alternatively, keep Numato's `dvid.vhd`/`TMDS_encoder.vhd`. It needs a 5× clock, which `rgb2dvi`
   generates for you.)

Timing in 2026.2: after implementation, *Report Timing Summary* must show **no failing endpoints** and the
*Report CDC* should only list the synchronizers `dvi2rgb` already constrains. Treat `clk100`/RefClk and
`PixelClk` as asynchronous: `set_clock_groups -asynchronous` between them.

## 7. Troubleshooting checklist

| Symptom | Likely cause |
|---|---|
| Pi shows "no signal" behaviour, `kmsprint` shows no connector | HPD not driven high, or DDC pins wrong. Use `video=...D` to force output, then fix EDID. |
| `pLocked` off | TMDS clock pins swapped/wrong, `kClkRange` doesn't match the pixel clock, or RefClk not 200 MHz. |
| Clock locks but no DE/VSync activity, or wrong line counts | Data pair P/N or channel order wrong, cable too long or poor quality, or the Pi is sending HDMI (data islands) because the EDID has an HDMI VSDB. |
| Image shifted/flickers at edges | Pi sending HDMI mode. Confirm with `edid-decode` that no HDMI VSDB is present. |
| Colours wrong | R/B/G byte order (see step 3 note). |
| Works for a while, then drops | RefClk/reset handling. `aRst` must be held until the MMCM locks. Check the power supply. |
| HDCP / black screen | Pi doesn't use HDCP on the desktop. The VRX shouldn't either. A protected source won't work. |

## 8. After milestone 1: path to MJPEG → UDP

These steps continue directly into the main plan:

1. **Ethernet alone** (main plan Day 1): RGMII test-pattern RTP/JPEG. Your board has the **RTL8211E**, as the main plan assumes. Take its pins
   from the V3.0 XDC. Pins in the litex file: TXC U20, RXC W19, TX_CTL T20, TXD V18 U18 V17 U17, RX_CTL Y19,
   RXD AB18 W20 W17 V20, MDC R19, MDIO P16, RST_N R14. The RTL8211E's RGMII delay mode is set by strap pins, so check
   the V3.1 schematic to see whether TX/RX clock delay is enabled in the PHY or must be added in the FPGA (IDELAY/ODDR). Numato's `MimasA7_Ethernet` block design (AXI Ethernet + MicroBlaze)
   shows working pins/delays, so check its constraints before porting emacZero.
2. **Join the paths:** `dvi2rgb` (74.25 MHz) → async FIFO → mjpegZero (150 MHz, `RGB_INPUT=1`) → output FIFO
   → RTP/UDP → MAC. Keep the HDMI OUT loopback in the design as a live monitor while debugging. It costs almost nothing.
3. **Swap the source:** RPi 5 → Walksnail VRX at 720p60. If the VRX misbehaves, comparing it against the
   Pi's known-good timing on the same ILA setup shows what's different.
4. DDR3 isn't needed for the streaming path (line-based encoder). Only add it (MIG, bank 34,
   `INTERNAL_VREF 0.675`) if you later want full-frame buffering or frame-rate conversion.

## Suggested order and time

| Step | Time |
|---|---|
| Tools + smoke test with prebuilt bitstreams (§1) | 0.5 day (mostly the download) |
| Own project, clocks, heartbeat (§2, §6.1) | 0.5 day |
| dvi2rgb receive + lock LEDs + Pi setup (§3–5, §6.2) | 0.5–1 day |
| Timing meter, ILA, loopback (§6.3–6.4) | 1 day |

## References
- Numato Mimas A7 repo: https://github.com/numato/Mimas-A7
- Product page: https://numato.com/product/mimas-a7-artix-7-fpga-development-board
- Mimas A7 V2.0/V3.x docs (XDC + schematic links for your revision): https://numato.com/docs/mimas-artix-7-fpga-development-board-with-ddr-sdram-and-gigabit-ethernet
- Digilent vivado-library (dvi2rgb, rgb2dvi): https://github.com/Digilent/vivado-library
- litex-boards Mimas A7 pin map: https://github.com/litex-hub/litex-boards/blob/master/litex_boards/platforms/numato_mimas_a7.py
- Vivado 2026.2 what's new: https://www.amd.com/en/products/software/adaptive-socs-and-fpgas/vivado/vivado-whats-new/vivado-2026-2.html
