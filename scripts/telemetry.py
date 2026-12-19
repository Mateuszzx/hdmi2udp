#!/usr/bin/env python3
"""Receive the FPGA's telemetry records (UDP, two per second) and print them.

    uv run scripts/telemetry.py           # one line per record
    uv run scripts/telemetry.py --json    # JSON lines, e.g. for logging: ... >> log.jsonl

The record layout is documented in rtl/telemetry.v. Port: HDMI2UDP_TELEMETRY_PORT
from .env (default 5010).
"""
import argparse
import json
import os
import socket
import sys
import struct

from mjpeg_udp_rx import env_int

MAGIC = b"H2UT"
RECORD = struct.Struct("!4s4B2I4B2H6H4H3H3BB2H3H")     # version 1: 64 bytes
DDR3 = struct.Struct("!2BH3I")                          # version 2 adds 16 bytes
DDR3_BYTES = 2 * 256 * 2**20                            # one test pass: write + read 256 MB


def default_port():
    return env_int("HDMI2UDP_TELEMETRY_PORT", 5010)


def parse(data):
    """dict for a telemetry datagram, or None if it is not one."""
    if data[:4] != MAGIC or (data[4], len(data)) not in ((1, RECORD.size), (2, RECORD.size + DDR3.size)):
        return None
    (_, _, flags, dip, align, uptime, number, fps_in, fps_jpeg, peak_kb, _,
     temp, pclk, h_active, h_total, h_sync, v_active, v_total, v_sync,
     line_err, l0, l1, l2, s0, s1, s2, e0, e1, e2, _,
     lock_losses, _, broken_enc, broken_eth, frames_sent) = RECORD.unpack(data[:RECORD.size])
    ddr = dict(ddr_calibrated=None, ddr_phase=None, ddr_passes=None, ddr_errors=None,
               ddr_pass_s=None, ddr_mb_s=None,
               fb_frames_written=None, fb_frames_read=None, fb_words_lost=None, fb_frames_p=None)
    if data[4] >= 2:
        dflags, _, passes, errors, pass_cyc, _ = DDR3.unpack(data[RECORD.size:])
        ddr["ddr_calibrated"] = bool(dflags & 1)
        ddr["ddr_phase"] = ("wait", "write", "read", "framebuffer")[dflags >> 1 & 3]
        if ddr["ddr_phase"] == "framebuffer":
            # frame buffer mode: same fields, other meaning (counters wrap at 2^16)
            # H.264: the high half counts the P pictures among the ones read (0 for MJPEG)
            ddr.update(fb_frames_written=passes, fb_words_lost=errors, fb_frames_read=pass_cyc & 0xFFFF,
                       fb_frames_p=pass_cyc >> 16)
        else:
            pass_s = pass_cyc / 100e6 if pass_cyc else None
            ddr.update(ddr_passes=passes, ddr_errors=errors, ddr_pass_s=pass_s,
                       ddr_mb_s=round(DDR3_BYTES / pass_s / 1e6) if pass_s else None)
    return dict(**ddr,
        locked=bool(flags & 1), present=bool(flags & 2), vsync_seen=bool(flags & 4),
        timing_ok=bool(flags & 8), hs_pol=flags >> 4 & 1, vs_pol=flags >> 5 & 1,
        video_fifo_overflow=bool(flags & 0x40), packet_buffer_overflow=bool(flags & 0x80),
        dip=[dip >> i & 1 for i in range(8)], align_error=[align >> i & 1 for i in range(3)],
        uptime_s=uptime, number=number, fps_in=fps_in, fps_jpeg=fps_jpeg, peak_buffer_kb=peak_kb,
        temp_c=round(temp * 503.975 / 4096 - 273.15, 1) if temp else None,
        pixel_clock_mhz=pclk / 100, h_active=h_active, h_total=h_total, h_sync=h_sync,
        v_active=v_active, v_total=v_total, v_sync=v_sync, line_errors=line_err,
        link_errors=[l0, l1, l2], rule_violations=[s0, s1, s2], eye_taps=[e0, e1, e2],
        lock_losses=lock_losses, broken_encoder=broken_enc, broken_ethernet=broken_eth,
        frames_sent=frames_sent)


def source_name(t):
    if t["dip"][6]:
        return "test stream " + ("100 fps" if t["dip"][7] else "60 fps")
    return "colour bars" if t["dip"][4] else "HDMI input"


def summary(t):
    if not t["locked"]:
        video = "no HDMI clock"
    elif not t["present"]:
        video = f"{t['pixel_clock_mhz']:.2f} MHz, no valid video"
    else:
        video = (f"{t['h_active']}x{t['v_active']} @ {t['fps_in']} fps, {t['pixel_clock_mhz']:.2f} MHz, "
                 f"link errors/s B/G/R {'/'.join(map(str, t['link_errors']))}")
    temp = "?" if t["temp_c"] is None else f"{t['temp_c']:.1f}"
    overflow = t["video_fifo_overflow"] or t["packet_buffer_overflow"]
    up = t["uptime_s"]
    return (f"up {up // 3600}:{up // 60 % 60:02}:{up % 60:02}  {temp} C  in: {video}  out: {source_name(t)}, "
            f"JPEG {t['fps_jpeg']} fps, broken {t['broken_encoder']}/{t['broken_ethernet']} (encoder/sent), "
            f"buffer peak {t['peak_buffer_kb']}/32 KB{'  OVERFLOW' if overflow else ''}{ddr_summary(t)}")


def ddr_summary(t):
    if t["ddr_calibrated"] is None:
        return ""
    if not t["ddr_calibrated"]:
        return "  DDR3: calibrating"
    if t["ddr_phase"] == "framebuffer":
        return (f"  DDR3 frame buffer: {t['fb_frames_written']} frames written, "
                f"{t['fb_frames_read']} read"
                + (f" ({t['fb_frames_p']} of them P pictures)" if t["fb_frames_p"] else "")
                + f", {t['fb_words_lost']} words lost")
    rate = f", {t['ddr_mb_s']} MB/s" if t["ddr_mb_s"] else ""
    return f"  DDR3: {t['ddr_passes']} passes, {t['ddr_errors']} errors{rate}"


def open_socket(port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("0.0.0.0", port))
    return sock


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--port", type=int, default=default_port())
    ap.add_argument("--json", action="store_true", help="print JSON lines")
    args = ap.parse_args()
    try:
        sock = open_socket(args.port)
    except OSError as e:
        raise SystemExit(f"UDP port {args.port}: {e.strerror} (is the dashboard running?)")
    try:
        while True:
            t = parse(sock.recv(2048))
            if t:
                print(json.dumps(t) if args.json else summary(t), flush=True)
    except KeyboardInterrupt:
        pass
    except BrokenPipeError:                  # output closed, e.g. piped into head
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())


if __name__ == "__main__":
    main()
