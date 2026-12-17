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

MAGIC, VERSION = b"H2UT", 1
RECORD = struct.Struct("!4s4B2I4B2H6H4H3H3BB2H3H")     # 64 bytes


def default_port():
    return env_int("HDMI2UDP_TELEMETRY_PORT", 5010)


def parse(data):
    """dict for a telemetry datagram, or None if it is not one."""
    if len(data) != RECORD.size or data[:4] != MAGIC or data[4] != VERSION:
        return None
    (_, _, flags, dip, align, uptime, number, fps_in, fps_jpeg, peak_kb, _,
     temp, pclk, h_active, h_total, h_sync, v_active, v_total, v_sync,
     line_err, l0, l1, l2, s0, s1, s2, e0, e1, e2, _,
     lock_losses, _, broken_enc, broken_eth, frames_sent) = RECORD.unpack(data)
    return dict(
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
            f"buffer peak {t['peak_buffer_kb']}/32 KB{'  OVERFLOW' if overflow else ''}")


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
