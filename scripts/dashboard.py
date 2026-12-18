"""hdmi2udp dashboard: live picture and telemetry of the FPGA in the browser.

    uv run --group app streamlit run scripts/dashboard.py

Listens on the video and telemetry ports from .env. Only one program can own
the video port: switch "Video" off here to use scripts/mjpeg_udp_rx.py at the
same time (and stop scripts/telemetry.py, which needs the telemetry port).

The JPEG frames go to the browser unchanged through a small HTTP server on
127.0.0.1, so nothing is decoded in Python. H.264 pictures are decoded (PyAV)
and re-encoded as JPEG for the browser, at most H264_PREVIEW_FPS per second.
"""
import http.server
import socket
import threading
import time
from collections import deque
from datetime import datetime

import altair as alt
import pandas as pd
import streamlit as st

import telemetry
from mjpeg_udp_rx import ANNEXB, Decoder, LiveReceiver, default_port

HISTORY_S = 15 * 60
H264_PREVIEW_FPS = 15            # H.264 -> JPEG for the browser costs CPU
FRESH_S = 2.5                    # telemetry older than this counts as missing
CHANNELS = ["Blue (ch 0)", "Green (ch 1)", "Red (ch 2)"]
COLORS = {"light": ["#257de0", "#008a17", "#ec4647"], "dark": ["#338ced", "#008a17", "#eb6263"]}
DASHES = [[1, 0], [6, 3], [2, 2]]           # second cue besides colour


class Backend:
    """One per server process: sockets, history and the picture server."""
    def __init__(self):
        self.video_port, self.tlm_port = default_port(), telemetry.default_port()
        self.want_video = True
        self.rx = None
        self.video_error = self.tlm_error = None
        self.record, self.record_time = None, 0.0
        self.history = deque(maxlen=HISTORY_S)          # one sample per second
        self.http = self._http_server()
        for target in (self.http.serve_forever, self._telemetry, self._sample):
            threading.Thread(target=target, daemon=True).start()

    # ---- telemetry ----
    def _telemetry(self):
        while True:
            try:
                sock = telemetry.open_socket(self.tlm_port)
                break
            except OSError as e:
                self.tlm_error = e.strerror
                time.sleep(1)
        self.tlm_error = None
        while True:
            t = telemetry.parse(sock.recv(2048))
            if t:
                self.record, self.record_time = t, time.monotonic()

    def fresh(self):
        return self.record if time.monotonic() - self.record_time < FRESH_S else None

    # ---- video ----
    def _update_video(self):
        if self.want_video and self.rx is None:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)
            try:
                sock.bind(("0.0.0.0", self.video_port))   # exclusive on purpose
            except OSError as e:
                sock.close()
                self.video_error = e.strerror
                return
            self.video_error = None
            self.rx = LiveReceiver(sock, quiet=True)
            self.rx.start()
        elif not self.want_video:
            self.video_error = None
            if self.rx is not None:
                rx, self.rx = self.rx, None
                rx.stop()

    def video_stats(self):
        rx = self.rx
        return rx.stats if rx else None

    # ---- history ----
    def _sample(self):
        while True:
            self._update_video()
            t, v = self.fresh(), self.video_stats()
            if t or v:
                row = {"time": datetime.now()}
                if v:
                    row |= {"received_fps": round(v["fps"], 1), "mbit_s": round(v["mbit_s"], 2),
                            "broken_received": v["broken"], "dropped_in_pc": v["dropped"]}
                if t:
                    row |= {"temp_c": t["temp_c"], "fps_in": t["fps_in"], "fps_jpeg": t["fps_jpeg"],
                            "line_errors": t["line_errors"], "broken_encoder": t["broken_encoder"],
                            "broken_ethernet": t["broken_ethernet"]}
                    if t["locked"]:
                        row |= dict(zip(CHANNELS, t["link_errors"]))
                self.history.append(row)
            time.sleep(1)

    # ---- pictures for the browser: multipart JPEG ----
    def _http_server(self):
        backend = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                host = self.headers.get("Host", "").rsplit(":", 1)[0]
                if host not in ("127.0.0.1", "localhost") or self.path != "/stream":
                    return self.send_error(404)
                self.send_response(200)
                self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                rx, seen, dec, t_last = None, 0, None, 0.0
                try:
                    while True:
                        if backend.rx is None:
                            time.sleep(0.2)
                            continue
                        if backend.rx is not rx:
                            rx, seen = backend.rx, 0
                        seen, jpeg = rx.newest(seen, 0.5)
                        if jpeg and jpeg.startswith(ANNEXB):        # H.264: decode, JPEG again
                            if time.monotonic() - t_last < 1 / H264_PREVIEW_FPS:
                                continue
                            t_last = time.monotonic()
                            import cv2, numpy as np
                            dec = dec or Decoder(cv2, np)
                            img = dec.decode(jpeg)
                            jpeg = cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, 85])[1].tobytes() \
                                if img is not None else None
                        if jpeg:
                            self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: "
                                             + str(len(jpeg)).encode() + b"\r\n\r\n" + jpeg + b"\r\n")
                except OSError:
                    pass                                # browser tab closed

            def log_message(self, *args):
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        srv.daemon_threads = True
        return srv


@st.cache_resource
def backend():
    return Backend()


def status(ok, good, bad):
    return f":green[:material/check_circle:] {good}" if ok else f":red[:material/error:] {bad}"


@st.fragment(run_every=1)
def show_status(b):
    t, v = b.fresh(), b.video_stats()
    if b.tlm_error:
        st.warning(f"Telemetry port {b.tlm_port}: {b.tlm_error}. Is scripts/telemetry.py running?")
    elif not t:
        st.warning(f"No telemetry on UDP port {b.tlm_port}. Check the cable, the PC's address, the "
                   "firewall, and that the FPGA bitstream has telemetry (v1.1 or later).")
    if b.video_error:
        st.warning(f"Video port {b.video_port}: {b.video_error}. Is scripts/mjpeg_udp_rx.py running?")
    elif v and v["fps"] == 0:
        st.info(f"No video on UDP port {b.video_port}.")

    if t:
        line = [status(t["locked"], "HDMI clock locked", "No HDMI clock")]
        if t["locked"]:
            line.append(status(t["timing_ok"], "720p60 timing", "Not 720p60: not encoded"))
        line.append(status(not (t["video_fifo_overflow"] or t["packet_buffer_overflow"]),
                           "Buffers OK", "Buffer overflow since reset"))
        if t["ddr_calibrated"] is not None:
            if not t["ddr_calibrated"]:
                line.append(status(False, "", "DDR3 not calibrated"))
            elif t["ddr_phase"] == "framebuffer":
                line.append(status(t["fb_words_lost"] == 0, "DDR3 frame buffer OK",
                                   "DDR3 frame buffer lost data"))
            else:
                line.append(status(t["ddr_errors"] == 0, "DDR3 test OK", "DDR3 read-back errors"))
        st.markdown("&emsp;".join(line))

    none = "–"
    a, c = st.columns(2)
    a.metric("HDMI input", f"{t['h_active']}×{t['v_active']}" if t and t["present"] else none,
             help="Active picture size measured by the FPGA")
    c.metric("Input frame rate", f"{t['fps_in']} fps" if t and t["present"] else none)
    a.metric("Received here", f"{v['fps']:.0f} fps" if v else none)
    c.metric("Bit rate", f"{v['mbit_s']:.1f} Mbit/s" if v else none)
    a.metric("Broken frames", v["broken"] if v else none,
             help="Incomplete frames received since the video was switched on")
    c.metric("FPGA temperature", f"{t['temp_c']:.1f} °C" if t and t["temp_c"] is not None else none)
    if t:
        up = t["uptime_s"]
        st.caption(f"Sending: {telemetry.source_name(t)} · FPGA up {up // 3600}:{up // 60 % 60:02}:{up % 60:02}")


def line_chart(df, title, unit, colors, domain=None):
    """df: time, series, value (one or more series) with a crosshair tooltip."""
    many = domain is not None
    x = alt.X("time:T", title=None, axis=alt.Axis(format="%H:%M:%S", grid=False, tickCount=5, labelOverlap=True))
    color = (alt.Color("series:N", scale=alt.Scale(domain=domain, range=colors),
                       legend=alt.Legend(title=None, orient="top", symbolType="stroke", symbolStrokeWidth=2,
                                         symbolSize=300)) if many else alt.value(colors[0]))
    dash = (alt.StrokeDash("series:N", scale=alt.Scale(domain=domain, range=DASHES), legend=alt.Legend(title=None))
            if many else alt.value([1, 0]))
    base = alt.Chart(df).encode(x=x, color=color)
    y = alt.Y("value:Q", title=unit, scale=alt.Scale(zero=True), axis=alt.Axis(tickCount=4))
    near = alt.selection_point(nearest=True, on="pointermove", encodings=["x"], empty=False, clear="pointerout")
    wide = base.transform_pivot("series", value="value", groupby=["time"])
    tips = [alt.Tooltip("time:T", format="%H:%M:%S")] + [
        alt.Tooltip(f"{n}:Q", format=",.4~f") for n in (domain or [title])]
    rule = wide.mark_rule(strokeWidth=1).encode(
        color=alt.value("#808080"), opacity=alt.condition(near, alt.value(0.7), alt.value(0)),
        tooltip=tips).add_params(near)
    chart = alt.layer(base.mark_line(strokeWidth=2, interpolate="linear").encode(y=y, strokeDash=dash),
                      base.mark_point(filled=True, size=64, shape="circle").encode(
                          y=y, opacity=alt.condition(near, alt.value(1), alt.value(0))), rule)
    return chart.properties(height=200, title=title)


@st.fragment(run_every=2)
def show_history(b):
    minutes = st.segmented_control("Time range", [1, 5, 15], default=1, key="range",
                                   format_func=lambda m: f"{m} min") or 1
    df = pd.DataFrame(list(b.history))
    if len(df) < 2:
        st.caption("Collecting data …")
        return
    view = df[df["time"] >= df["time"].iloc[-1] - pd.Timedelta(minutes=minutes)]
    colors = COLORS["dark" if st.context.theme.type == "dark" else "light"]

    def chart(where, columns, title, unit, names=None):
        cols = [c for c in columns if c in view]
        data = view[["time", *cols]].melt("time", var_name="series").dropna()
        if data.empty:
            where.caption(f"{title}: no data")
            return
        if not names:
            data["series"] = title
        where.altair_chart(line_chart(data, title, unit, colors, names), width="stretch")

    left, right = st.columns(2)
    chart(left, ["mbit_s"], "Received bit rate", "Mbit/s")
    chart(right, CHANNELS, "HDMI input bit errors per second", "errors/s", CHANNELS)
    chart(left, ["fps_jpeg"], "JPEG frames encoded per second", "fps")
    chart(right, ["temp_c"], "FPGA temperature", "°C")
    with st.expander("Table and download"):
        st.dataframe(view.iloc[::-1], hide_index=True, width="stretch")
        st.download_button("Download history (CSV)", df.to_csv(index=False), "hdmi2udp_telemetry.csv",
                           "text/csv", on_click="ignore")


@st.fragment(run_every=1)
def show_details(b):
    t = b.fresh()
    if not t:
        st.caption("No telemetry.")
        return
    on = ["OFF", "ON"]
    rows = {
        "Pixel clock": f"{t['pixel_clock_mhz']:.2f} MHz",
        "Total size": f"{t['h_total']} × {t['v_total']}",
        "Sync width": f"{t['h_sync']} pixels, {t['v_sync']} lines",
        "Lines with a wrong width, per s": t["line_errors"],
        "HDMI bit errors per s (blue / green / red)": " / ".join(map(str, t["link_errors"])),
        "Encoder-rule violations per s (blue / green / red)": " / ".join(map(str, t["rule_violations"])),
        "Eye width, taps of 78 ps (blue / green / red)": " / ".join(map(str, t["eye_taps"])),
        "Alignment failed (blue / green / red)": " / ".join("yes" if a else "no" for a in t["align_error"]),
        "HDMI clock losses since reset": t["lock_losses"],
        "Broken frames at the encoder, since reset": t["broken_encoder"],
        "Broken frames in the sent data, since reset": t["broken_ethernet"],
        "Highest packet buffer fill": f"{t['peak_buffer_kb']} of 32 KB",
        "DIP switches 1–8": " ".join(on[s] for s in t["dip"]),
    }
    if t["ddr_phase"] == "framebuffer":
        rows |= {
            "DDR3 calibrated": "yes" if t["ddr_calibrated"] else "no",
            "DDR3 frame buffer: frames written / read (wrap at 65536)":
                f"{t['fb_frames_written']} / {t['fb_frames_read']}",
            "DDR3 frame buffer: words lost, since reset": t["fb_words_lost"],
        }
    elif t["ddr_calibrated"] is not None:
        rows |= {
            "DDR3 calibrated": "yes" if t["ddr_calibrated"] else "no",
            "DDR3 test: passes / phase": f"{t['ddr_passes']} / {t['ddr_phase']}",
            "DDR3 words read back wrong": t["ddr_errors"],
            "DDR3 test speed (write + read 256 MB)":
                f"{t['ddr_mb_s']} MB/s, {t['ddr_pass_s']:.3f} s per pass" if t["ddr_pass_s"] else "–",
        }
    st.dataframe(pd.DataFrame({"Value": rows.keys(), "Reading": map(str, rows.values())}),
                 hide_index=True, width="stretch", height="content")


def main():
    st.set_page_config("hdmi2udp", ":material/videocam:", layout="wide")
    b = backend()
    head, toggle = st.columns([5, 1], vertical_alignment="bottom")
    head.title("hdmi2udp")
    b.want_video = toggle.toggle("Video", value=b.want_video,
                                 help="Off frees the video port for scripts/mjpeg_udp_rx.py")
    picture, side = st.columns([3, 2])
    with picture:
        if b.want_video:
            st.markdown(f'<img src="http://127.0.0.1:{b.http.server_port}/stream" alt="Live picture" '
                        'style="width:100%;aspect-ratio:16/9;object-fit:contain;background:#000;border-radius:8px">',
                        unsafe_allow_html=True)
        else:
            st.info("Video is off. The telemetry keeps running.")
    with side:
        show_status(b)
    st.subheader("History")
    show_history(b)
    st.subheader("All readings")
    show_details(b)


main()
