#!/usr/bin/env bash
# Run one or all self-checking testbenches with Vivado xsim.
#   scripts/sim.sh                 # all unit testbenches
#   scripts/sim.sh tb_timing_meter # just one
#   scripts/sim.sh tb_top          # full chain incl. Digilent dvi2rgb/rgb2dvi (slow)
#   GUI=1 scripts/sim.sh tb_top    # open waveform GUI instead of batch run
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VIVADO_BIN="${VIVADO_BIN:-$HOME/Xilinx/2026.2/Vivado/bin}"
export PATH="$VIVADO_BIN:$PATH"

DIGI="$ROOT/ip/vivado-library/ip"
MJZ="$ROOT/ip/mjpegZero/rtl"
# hardh264 (VHDL) + our patched copies and additions (rtl/vendor/hardh264)
H264SRC="$ROOT/ip/hardh264/src"
H264V="$ROOT/rtl/vendor/hardh264"
H264=( "$H264SRC"/h264components.vhd "$H264SRC"/misc.vhd
       "$H264SRC"/h264coretransform.vhd "$H264SRC"/h264dctransform.vhd
       "$H264V"/h264quantise_p.vhd "$H264SRC"/h264dequantise.vhd "$H264SRC"/h264invtransform.vhd
       "$H264SRC"/h264recon.vhd "$H264SRC"/h264cavlc.vhd "$H264SRC"/h264tobytes.vhd
       "$H264V"/h264intra4x4_p.vhd "$H264V"/h264intra8x8cc_p.vhd "$H264V"/h264buffer_p.vhd
       "$H264V"/h264_pmbhead.vhd "$H264V"/h264header_slice.vhd "$H264V"/h264_enc_core.vhd )
MJPEG=( "$MJZ"/bram_sdp.v "$MJZ"/input_buffer.v "$MJZ"/dct_1d.v "$MJZ"/dct_2d.v
        "$MJZ"/quantizer.v "$MJZ"/huffman_encoder.v "$MJZ"/bitstream_packer.v
        "$MJZ"/jfif_writer.v "$MJZ"/axi4_lite_regs.v "$MJZ"/rgb_to_ycbcr.v
        "$MJZ"/mjpegzero_enc_top.v )
RTL=(
  "$ROOT/rtl/sync_bit.v" "$ROOT/rtl/reset_sync.v" "$ROOT/rtl/heartbeat.v"
  "$ROOT/rtl/bin2bcd.v" "$ROOT/rtl/cdc_bus_handshake.v" "$ROOT/rtl/seven_seg_mux.v"
  "$ROOT/rtl/video_timing_gen.v" "$ROOT/rtl/timing_meter.v" "$ROOT/rtl/tmds_symbol_check.v"
  "$ROOT/rtl/tmds_link_diag.v" "$ROOT/rtl/hdmi_monitor.v"
  "$ROOT/rtl/udp_mjpeg_streamer.v" "$ROOT/rtl/rgmii_tx.v" "$ROOT/rtl/telemetry.v" "$ROOT/rtl/die_temp.v"
  "$ROOT/rtl/async_fifo.v" "$ROOT/rtl/sync_fifo.v" "$ROOT/rtl/video_to_axis.v"
  "$ROOT/rtl/jpeg_packetizer.v" "$ROOT/rtl/ddr3_memtest.v" "$ROOT/rtl/fb_writer.v" "$ROOT/rtl/fb_reader.v"
  "$ROOT/rtl/ddr_port.v" "$ROOT/rtl/framebuf.v" "$ROOT/rtl/enc_diag.v"
  "$ROOT/rtl/h264_mbseq.v" "$ROOT/rtl/h264_refwr.v" "$ROOT/rtl/h264_feed.v" "$ROOT/rtl/h264_out.v" "$ROOT/rtl/h264_merge.v"
  "$ROOT/rtl/h264_path.v" "$ROOT/rtl/mjpeg_encoder.v" "$ROOT/rtl/rgb_to_yuyv.v"
)

UNIT_TBS=(tb_bin2bcd tb_ddr3_memtest tb_framebuf tb_h264 tb_cdc_bus_handshake tb_timing_meter tb_tmds_link_diag tb_hdmi_monitor tb_udp_mjpeg tb_enc_diag tb_rgb_to_yuyv tb_hdmi_jpeg)
TBS=("$@"); [ ${#TBS[@]} -eq 0 ] && TBS=("${UNIT_TBS[@]}")

fail=0
for tb in "${TBS[@]}"; do
  work="$ROOT/sim_build/$tb"; rm -rf "$work"; mkdir -p "$work"; cd "$work"
  echo "=== $tb ==="
  {
  if [ "$tb" = tb_top ]; then
    # Digilent cores (VHDL). Shared helper files are identical in both cores.
    # dvi2rgb.vhd / TMDS_Decoder.vhd come from rtl/vendor/ (debug-port patch).
    # SIM-ONLY patch: the blank-detection timeout is 50 ms per IDELAY tap, so
    # every wrong bitslip phase costs ~1 s of simulated time. Shorten it to
    # 1000 RefClk cycles (5 us, longer than one tb_top line). The Digilent
    # source itself (and therefore synthesis) is untouched.
    sed 's/constant kTimeoutEnd : natural := kTimeoutMs \* 1000 \* kRefClkFrqMHz;/constant kTimeoutEnd : natural := 1000; -- SIM PATCH (tb_top)/' \
      "$ROOT"/rtl/vendor/TMDS_Decoder.vhd > TMDS_Decoder_sim.vhd
    grep -q "SIM PATCH" TMDS_Decoder_sim.vhd || { echo "TMDS_Decoder sim patch did not apply"; exit 1; }
    # SIM-ONLY patch: ChannelBond's FIFO pointers (natural range 0..31) rely on
    # silent wrap-around, which synthesis does but a VHDL simulator flags as a
    # fatal range error. Make the wrap explicit.
    sed -e 's/pWrA <= pWrA + 1;/pWrA <= (pWrA + 1) mod kFIFO_Depth; -- SIM PATCH/' \
        -e 's/pRdA <= pRdA + 1;/pRdA <= (pRdA + 1) mod kFIFO_Depth; -- SIM PATCH/' \
      "$DIGI"/dvi2rgb/src/ChannelBond.vhd > ChannelBond_sim.vhd
    [ "$(grep -c 'SIM PATCH' ChannelBond_sim.vhd)" = 2 ] || { echo "ChannelBond sim patch did not apply"; exit 1; }
    xvhdl -nolog --2008 \
      "$DIGI"/dvi2rgb/src/DVI_Constants.vhd "$DIGI"/dvi2rgb/src/SyncAsync.vhd \
      "$DIGI"/dvi2rgb/src/SyncAsyncReset.vhd "$DIGI"/dvi2rgb/src/SyncBase.vhd \
      "$DIGI"/dvi2rgb/src/GlitchFilter.vhd "$DIGI"/dvi2rgb/src/ResyncToBUFG.vhd \
      "$DIGI"/dvi2rgb/src/TWI_SlaveCtl.vhd "$DIGI"/dvi2rgb/src/EEPROM_8b.vhd \
      "$DIGI"/dvi2rgb/src/InputSERDES.vhd "$DIGI"/dvi2rgb/src/PhaseAlign.vhd \
      ChannelBond_sim.vhd TMDS_Decoder_sim.vhd \
      "$ROOT"/rtl/vendor/TMDS_Clocking.vhd "$ROOT"/rtl/vendor/dvi2rgb.vhd \
      "$DIGI"/rgb2dvi/src/ClockGen.vhd "$DIGI"/rgb2dvi/src/TMDS_Encoder.vhd \
      "$DIGI"/rgb2dvi/src/OutputSERDES.vhd "$DIGI"/rgb2dvi/src/rgb2dvi.vhd > xvhdl.log
    cp "$DIGI"/dvi2rgb/src/dgl_720p_cea.data .
    printf 'TIME TEMP VCCINT VCCAUX\n0 45.0 1.0 1.8\n' > design.txt    # XADC model stimulus
    cp "$ROOT"/rtl/mem/*.mem .
    xvlog -nolog "${RTL[@]}" "${MJPEG[@]}" "$ROOT/rtl/clk_gen.v" "$ROOT/rtl/hdmi2udp_top.v" \
      "$ROOT/sim/$tb.v" "$VIVADO_BIN/../data/verilog/src/glbl.v" > xvlog.log
    xelab -nolog -debug typical -L unisims_ver -L unisim -L secureip \
      "$tb" glbl -s "${tb}_snap" > xelab.log
  elif [ "$tb" = tb_h264 ]; then
    uv run --project "$ROOT" python -I "$ROOT/scripts/h264_check.py" gen . > gen.log
    xvhdl -nolog "${H264[@]}" > xvhdl.log
    wide=(); [ "${H264_WIDE:-0}" = 1 ] && wide=(-d WIDE)     # 1280x64 instead of 128x80
    xvlog -nolog "${wide[@]}" "${RTL[@]}" "$ROOT/sim/$tb.v" "$VIVADO_BIN/../data/verilog/src/glbl.v" > xvlog.log
    xelab -nolog -debug typical -L unisims_ver "$tb" glbl -s "${tb}_snap" > xelab.log
  else
    cp "$ROOT"/rtl/mem/*.mem .
    xvlog -nolog "${RTL[@]}" "${MJPEG[@]}" "$ROOT/sim/$tb.v" "$VIVADO_BIN/../data/verilog/src/glbl.v" > xvlog.log
    xelab -nolog -debug typical -L unisims_ver "$tb" glbl -s "${tb}_snap" > xelab.log
  fi
  } || { echo "BUILD FAILED for $tb:"; grep -hE '^(ERROR|CRITICAL)' ./*.log | head -20; fail=1; continue; }
  if [ "${GUI:-0}" = 1 ]; then
    xsim -nolog "${tb}_snap" -gui
  else
    xsim -nolog "${tb}_snap" -R | tee xsim.log | grep -vE '^(INFO|Time resolution|source |# run|# exit)' || true
    grep -q "TEST PASSED" xsim.log || fail=1
    if [ "$tb" = tb_h264 ]; then               # reassemble, decode with ffmpeg, PSNR
      uv run --project "$ROOT" python -I "$ROOT/scripts/h264_check.py" check . || fail=1
    fi
    if [ "$tb" = tb_hdmi_jpeg ]; then          # decode the JPEGs, compare colours
      uv run --project "$ROOT" python -I "$ROOT/scripts/check_jpeg_pcap.py" hdmi_jpeg.pcap --save frames || fail=1
    fi
  fi
done
[ $fail -eq 0 ] && echo "ALL PASSED" || { echo "SOME TESTS FAILED"; exit 1; }
