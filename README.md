# hdmi2udp — Mimas A7, milestone 1 (HDMI IN → HDMI OUT + timing meter)

See `Mimas_A7_getting_started_HDMI_capture.md` for the full plan.

```
rtl/
  hdmi2udp_top.v       top: clk_gen + dvi2rgb + rgb2dvi loopback + hdmi_monitor + LEDs
  clk_gen.v            MMCME2_BASE 100 MHz -> 200 MHz (RefClk) + 100 MHz (sys)
  hdmi_monitor.v       timing_meter + CDC + gates + 7-seg display + status flags
  timing_meter.v       h/v active/total/sync, sync polarity, fps, pixel clock
  video_timing_gen.v   CEA raster + colour bars (TB stimulus, later a test source)
  cdc_bus_handshake.v  multi-bit CDC (req/ack toggle handshake)
  seven_seg_mux.v, bin2bcd.v, heartbeat.v, sync_bit.v, reset_sync.v
sim/                   self-checking testbenches (print TEST PASSED / FAILED)
constraints/mimas_a7_m1.xdc
ip/vivado-library/     sparse clone of Digilent vivado-library (dvi2rgb, rgb2dvi src only)
scripts/
  sim.sh               xsim runner: all unit TBs, or `scripts/sim.sh tb_top`
  build.tcl            non-project batch build -> build/hdmi2udp_top.bit
  add_sources.tcl      adds everything to the existing hdmi2udp.xpr
```

## Simulate
```bash
scripts/sim.sh               # tb_bin2bcd, tb_cdc_bus_handshake, tb_timing_meter, tb_hdmi_monitor
scripts/sim.sh tb_top        # full chain with real dvi2rgb/rgb2dvi + UNISIM (slower)
GUI=1 scripts/sim.sh tb_top  # same, with waveforms
```
`tb_top` takes ~8 min of wall time. For it, `sim.sh` compiles two **sim-only** patched copies of Digilent files
(the originals and the synthesized design are untouched): `TMDS_Decoder` blank-search timeout 50 ms → 5 µs, and
explicit wrap of `ChannelBond`'s FIFO pointers (synthesis wraps them silently; the simulator flags a range error).

## Clocking note
clk100 (H4), HDMI RX clock (K4) and the HDMI TX pins share clock region X1Y1, which has one MMCM + one PLL.
`dvi2rgb` takes the MMCM, `rgb2dvi` the PLL (keep `kClkPrimitive="PLL"`), and `clk_gen`'s MMCM is fed through
a BUFG so it can sit in another region.

## Build
Batch: `cd build && vivado -mode batch -source ../scripts/build.tcl`
Project GUI: open `hdmi2udp.xpr`, then in the Tcl console `source scripts/add_sources.tcl`.
(The script disables Numato's full `MimasA7.xdc`, because its port names differ.)

## On the board
| LED | meaning |
|---|---|
| 0 | 1 Hz heartbeat from the 100 MHz system clock |
| 1 | MMCM locked |
| 2 | dvi2rgb `pLocked` |
| 3 | 1 Hz heartbeat from PixelClk (only if the pixel clock is really 74.25 MHz) |
| 4 | VSync seen (sticky) |
| 5 | valid video (≥ 2 full frames, still arriving) |
| 6 | timing is 1280×720 / 1650×750 |
| 7 | HPD driven high |

DIP SW[2:0] selects the 7-segment readout:
0 fps · 1 h_active · 2 v_active · 3 h_total · 4 v_total · 5 pixel clock MHz · 6 hsync width · 7 vsync lines.
Expected for 720p60: `60`, `1280`, `720`, `1650`, `750`, `74.25`, `40`, `5`.

Reset button (S3): resets everything and holds HPD low for 500 ms, so the Pi re-reads the EDID.

### Things to verify on the hardware (assumptions in the RTL)
- 7-seg polarity and digit order: `SEG_ACTIVE_LOW`, `EN_ACTIVE_LOW`, `REVERSE_DIGITS` in `seven_seg_mux`.
- Reset button polarity: `BTN_ACTIVE_LOW` in `hdmi2udp_top` (default: active-high).
- DIP switch "on" level: if the readout selection looks inverted, invert `dip_sw` in the top.
