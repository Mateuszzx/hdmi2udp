#!/usr/bin/env python3
"""Receive the FPGA's video stream over UDP (MJPEG or H.264) and show it.

MJPEG: raw JPEG bytes in UDP datagrams (port 5000, no extra header). Frames are
cut at the JPEG markers SOI (FF D8) ... EOI (FF D9).
H.264 (default bitstream): each picture is two slices from two encoders, sent
as chunks with a 7-byte header ("H4", slice, frame number, chunk number) and
a 1-byte trailer (1 = last chunk of the slice), see rtl/h264_merge.v. The
chunks of both slices are joined into one Annex-B access unit (SPS, PPS,
slices) and decoded with PyAV (ffmpeg). Every picture is an IDR picture, so
any of them can be shown on its own. Both kinds are recognised per packet.

  live:     uv run scripts/mjpeg_udp_rx.py                 # window (OpenCV)
            uv run scripts/mjpeg_udp_rx.py --save out_dir  # also write .jpg files
            uv run scripts/mjpeg_udp_rx.py --no-show       # stats only
  offline:  uv run scripts/mjpeg_udp_rx.py --pcap sim_build/tb_udp_mjpeg/udp_mjpeg.pcap \\
                --ref build/test_mjpeg                      # check against reference frames

Alternative without this script:  ffplay -f mjpeg -fflags nobuffer udp://0.0.0.0:5000

The window can be resized freely, also by a tiling window manager: the picture is
scaled to fit and keeps its shape (black borders). Keys: f = fullscreen,
q / Esc = quit. --size sets the initial size.

A separate thread empties the socket, so slow decoding/drawing cannot make the
kernel drop packets; the window always shows the newest frame and skips the rest.

Stats line:
  fps      complete frames received       shown    frames drawn in the window
  broken   frames discarded: their EOI never arrived (a new SOI came first), or
           the kernel dropped packets inside them, or they did not decode
  dropped  packets lost in this PC's socket buffer (receiver too slow)
--save writes every complete frame.
"""
import argparse, os, queue, socket, struct, sys, threading, time

SOI, EOI = b"\xff\xd8", b"\xff\xd9"
H264_MAGIC = b"H4"
ANNEXB = b"\x00\x00\x00\x01"


class Deframer:
    """Concatenates payloads and returns complete JPEG frames."""
    def __init__(self):
        self.buf = bytearray()       # empty, or starts with SOI between feeds
        self.scan = 0                # no EOI starts before this offset
        self.frames = self.bad = 0

    def gap(self):
        """Packets were lost here: drop the open frame, wait for the next SOI."""
        if self.buf:
            self.bad += 1
        self.buf.clear()
        self.scan = 0

    def feed(self, data):
        self.buf += data
        out = []
        while True:
            s = self.buf.find(SOI)
            if s < 0:
                self.buf.clear()     # junk without a start marker
                self.scan = 0
                break
            e = self.buf.find(EOI, max(s + 2, self.scan))
            if e < 0:
                del self.buf[:s]
                self.scan = len(self.buf) - 1   # EOI may be split across packets
                break
            nxt = self.buf.find(SOI, s + 2, e)
            if nxt >= 0:             # a frame lost its end: resync on the next SOI
                self.bad += 1
                del self.buf[:nxt]
                self.scan = 0
                continue
            out.append(bytes(self.buf[s:e + 2]))
            del self.buf[:e + 2]
            self.scan = 0
            self.frames += 1
        return out


class H264Deframer:
    """Joins the H.264 chunks (rtl/h264_merge.v) into access units.

    A picture is complete when both slices have all chunks 0..last. When one
    completes, older incomplete pictures are given up (counted in `bad`).
    """
    KEEP = 4                       # incomplete pictures kept at most

    def __init__(self):
        self.pending = {}            # frame number -> {slice: {chunk: payload}, "last": {slice: n}}
        self.frames = self.bad = 0
        self.au_frame = None         # frame number of the access unit feed() returned last

    def gap(self):
        """Packets were lost: incomplete pictures simply never complete."""

    @staticmethod
    def older(a, b):
        """frame number a comes before b (16-bit, wrapping)"""
        return 0 < (b - a) & 0xFFFF < 0x8000

    def feed(self, data):
        if len(data) < 8 or data[:2] != H264_MAGIC or data[2] > 1:
            self.bad += 1
            return []
        sl, (fn, cn), last = data[2], struct.unpack("!HH", data[3:7]), data[-1]
        p = self.pending.setdefault(fn, {0: {}, 1: {}, "last": {}})
        p[sl][cn] = data[7:-1]
        if last:
            p["last"][sl] = cn
        if not all(s in p["last"] and len(p[s]) == p["last"][s] + 1 for s in (0, 1)):
            if len(self.pending) > self.KEEP:            # give up the oldest
                oldest = max(self.pending, key=lambda f: (fn - f) & 0xFFFF)
                del self.pending[oldest]
                self.bad += 1
            return []
        au = b"".join(p[s][i] for s in (0, 1) for i in range(p["last"][s] + 1))
        self.au_frame = fn
        del self.pending[fn]
        for f in [f for f in self.pending if self.older(f, fn)]:
            del self.pending[f]
            self.bad += 1
        self.frames += 1
        return [au]


class StreamDeframer:
    """JPEG or H.264, chosen per packet (H.264 chunks start with "H4")."""
    def __init__(self):
        self.jpeg, self.h264 = Deframer(), H264Deframer()

    @property
    def frames(self):
        return self.jpeg.frames + self.h264.frames

    @property
    def bad(self):
        return self.jpeg.bad + self.h264.bad

    def gap(self):
        self.jpeg.gap()
        self.h264.gap()

    def feed(self, data):
        if data[:2] == H264_MAGIC:
            return self.h264.feed(data)
        return self.jpeg.feed(data)


def frame_ext(frame):
    return ".264" if frame.startswith(ANNEXB) else ".jpg"


class Decoder:
    """Pictures from JPEG frames (OpenCV) or H.264 access units (PyAV)."""
    def __init__(self, cv2, np):
        self.cv2, self.np, self.av = cv2, np, None

    def decode(self, frame, half=False):
        """BGR image, or None if it does not decode."""
        if frame.startswith(ANNEXB):
            if self.av is None:
                import av
                self.av = av
                self.ctx = av.CodecContext.create("h264", "r")
                self.ctx.thread_type = "SLICE"         # the two slices in parallel
            try:
                pics = self.ctx.decode(self.av.Packet(frame))
            except self.av.error.FFmpegError:
                return None
            return pics[-1].to_ndarray(format="bgr24") if pics else None
        flag = self.cv2.IMREAD_REDUCED_COLOR_2 if half else self.cv2.IMREAD_COLOR
        return self.cv2.imdecode(self.np.frombuffer(frame, self.np.uint8), flag)


def nal_types(au, limit=64):
    """NAL unit types near the start of an Annex-B access unit (SPS, PPS, first slice)."""
    out, i = [], au.find(b"\0\0\1", 0, limit)
    while 0 <= i and i + 3 < len(au):
        out.append(au[i + 3] & 0x1F)
        i = au.find(b"\0\0\1", i + 3, limit)
    return out


def is_idr(au):
    return 5 in nal_types(au)


class H264Player:
    """Decodes every H.264 access unit in order: a P picture needs all the pictures
    before it, back to the last IDR. Starts at the first IDR; after a lost picture
    (gap in the frame numbers) or one that does not decode, waits for the next IDR
    (the FPGA sends one every H264_GOP pictures, 1 s by default)."""
    def __init__(self):
        import av
        self.av = av
        self.ctx = av.CodecContext.create("h264", "r")
        self.ctx.thread_type = "SLICE"          # the two slices in parallel, no frame delay
        self.need_idr, self.last = True, None
        self.waiting = self.bad = 0             # pictures dropped while waiting / undecodable

    def push(self, frame_no, au):
        """BGR picture of this access unit, or None (waiting for an IDR, or broken)."""
        if self.last is not None and frame_no != (self.last + 1) & 0xFFFF:
            self.need_idr = True                # pictures went missing
        self.last = frame_no
        if self.need_idr and not is_idr(au):
            self.waiting += 1
            return None
        try:
            pics = self.ctx.decode(self.av.Packet(au))
        except self.av.error.FFmpegError:
            pics = []
        if not pics:
            self.bad += 1
            self.need_idr = True
            return None
        self.need_idr = False
        return pics[-1].to_ndarray(format="bgr24")


class LiveReceiver(threading.Thread):
    """Empties the socket, cuts frames; keeps only the newest frame.

    JPEG frames are passed on as they are. H.264 access units are decoded, every one in
    order (H264Player), in a second thread so this one keeps emptying the socket (a
    decode must never make the kernel drop packets: a lost P picture means waiting
    for the next IDR), and the newest decoded picture (BGR array) is passed on;
    with decode_h264=False the access units themselves are (only right for I pictures).
    stats: dict with the last second's figures (printed too unless quiet).
    """
    SO_RXQ_OVFL = 40                 # Linux: report the socket's drop counter

    def __init__(self, sock, save=None, quiet=False, decode_h264=True):
        super().__init__(daemon=True)
        self.sock, self.save, self.quiet = sock, save, quiet
        self.decode_h264 = decode_h264
        self.player = None                    # H264Player, made at the first access unit
        self.aus = queue.Queue()              # (frame number, access unit) for the decoder
        self.decoder = None
        sock.settimeout(0.5)
        self.stopping = False
        self.stats = None
        self.cond = threading.Condition()
        self.latest, self.seq = None, 0       # newest frame and its number
        self.shown = self.undecodable = 0     # written by the display thread
        self.ovfl = sys.platform.startswith("linux")
        if self.ovfl:
            sock.setsockopt(socket.SOL_SOCKET, self.SO_RXQ_OVFL, 1)

    def newest(self, seen, timeout):
        """(number, frame) of the newest frame after number `seen`; frame None on timeout."""
        with self.cond:
            if self.seq == seen:
                self.cond.wait(timeout)
            return (self.seq, self.latest) if self.seq != seen else (seen, None)

    def stop(self):
        """End the thread and free the port."""
        self.stopping = True
        self.join()

    def publish(self, f):
        with self.cond:
            self.latest, self.seq = f, self.seq + 1
            self.cond.notify_all()

    def decode_loop(self):
        """Decoder thread: every H.264 access unit, in order."""
        self.player = H264Player()
        while not self.stopping:
            try:
                fn, au = self.aus.get(timeout=0.5)
            except queue.Empty:
                continue
            img = self.player.push(fn, au)
            if img is not None:
                self.publish(img)

    def recv(self):
        """(payload, total packets the kernel dropped before this one or None)"""
        if not self.ovfl:
            return self.sock.recv(65535), None
        data, anc, _, _ = self.sock.recvmsg(65535, socket.CMSG_SPACE(4))
        for level, typ, val in anc:
            if level == socket.SOL_SOCKET and typ == self.SO_RXQ_OVFL:
                return data, struct.unpack("=I", val[:4])[0]
        return data, None

    def run(self):
        df = StreamDeframer()
        dropped = pk = nbytes = last_frames = last_shown = 0
        t0 = time.monotonic()
        while not self.stopping:
            try:
                data, drops = self.recv()
                pk += 1
            except TimeoutError:             # nothing arrived: only update the stats
                data, drops = b"", None
            if drops is not None and drops != dropped:
                dropped = drops
                df.gap()
            nbytes += len(data)
            for f in df.feed(data):
                if self.save:
                    with open(os.path.join(self.save, f"rx_{df.frames:05d}{frame_ext(f)}"), "wb") as out:
                        out.write(f)
                if self.decode_h264 and f.startswith(ANNEXB):
                    if self.decoder is None:
                        self.decoder = threading.Thread(target=self.decode_loop, daemon=True)
                        self.decoder.start()
                    self.aus.put((df.h264.au_frame, f))
                    continue
                self.publish(f)
            dt = time.monotonic() - t0
            if dt >= 1.0:
                shown = self.shown
                st = self.stats = dict(
                    fps=(df.frames - last_frames) / dt, pkt_s=pk / dt, mbit_s=nbytes * 8 / dt / 1e6,
                    frames=df.frames, dropped=dropped,
                    broken=df.bad + self.undecodable + (self.player.bad if self.player else 0),
                    waiting_idr=self.player.waiting if self.player else 0,
                    incomplete=df.bad, undecodable=self.undecodable + (self.player.bad if self.player else 0),
                    decode_backlog=self.aus.qsize())
                if not self.quiet and pk:
                    print(f"{st['fps']:5.1f} fps  shown {(shown - last_shown) / dt:5.1f}  "
                          f"{st['pkt_s']:7.0f} pkt/s  {st['mbit_s']:6.2f} Mbit/s  frames {st['frames']}  "
                          f"broken {st['broken']} (incomplete {st['incomplete']}, undecodable {st['undecodable']})  "
                          f"dropped {dropped}"
                          + (f"  skipped until IDR {st['waiting_idr']}" if st['waiting_idr'] else "")
                          + (f"  decode backlog {st['decode_backlog']}" if st['decode_backlog'] > 2 else ""),
                          flush=True)
                t0, pk, nbytes = time.monotonic(), 0, 0
                last_frames, last_shown = df.frames, shown
        self.sock.close()


def ipv4_checksum_ok(hdr):
    s = sum(struct.unpack("!10H", hdr))
    s = (s & 0xFFFF) + (s >> 16)
    s = (s & 0xFFFF) + (s >> 16)
    return s == 0xFFFF


def pcap_payloads(path, port):
    data = open(path, "rb").read()
    magic = struct.unpack("<I", data[:4])[0]
    assert magic == 0xA1B2C3D4, "not a little-endian pcap"
    off, n = 24, 0
    while off + 16 <= len(data):
        _, _, incl, _ = struct.unpack("<IIII", data[off:off + 16])
        pkt = data[off + 16: off + 16 + incl]
        off += 16 + incl
        n += 1
        if pkt[12:14] != b"\x08\x00":
            continue
        ip = pkt[14:34]
        assert ipv4_checksum_ok(ip), f"packet {n}: bad IPv4 header checksum"
        total = struct.unpack("!H", ip[2:4])[0]
        udp = pkt[34:42]
        sport, dport, ulen, _ = struct.unpack("!HHHH", udp)
        assert ulen == total - 20, f"packet {n}: UDP/IP length mismatch"
        if dport == port:
            yield pkt[42:42 + ulen - 8]


class Window:
    """Freely resizable OpenCV window; the picture is fitted into it."""
    def __init__(self, cv2, title, size):
        self.cv2, self.title, self.full = cv2, title, False
        cv2.namedWindow(title, cv2.WINDOW_NORMAL | cv2.WINDOW_FREERATIO | cv2.WINDOW_GUI_NORMAL)
        cv2.resizeWindow(title, *size)
        self.img = self.drawn = None

    def size(self):
        _, _, w, h = self.cv2.getWindowImageRect(self.title)
        return (w, h) if w > 0 and h > 0 else None

    def decode(self, dec, frame):
        """Decoded picture; JPEG at half size if the window is no larger (saves CPU)."""
        size, dims = self.size(), jpeg_size(frame)
        half = bool(size and dims and (size[0] * 2 <= dims[0] or size[1] * 2 <= dims[1]))
        return dec.decode(frame, half)

    def show(self, img):
        self.img = img
        self.draw()

    def draw(self):
        cv2, size = self.cv2, self.size()
        if self.img is None or size is None:
            return
        self.drawn = size
        cv2.imshow(self.title, fit(cv2, self.img, *size))

    def poll(self):
        """Handle events; False once the user has quit or closed the window."""
        cv2 = self.cv2
        key = cv2.waitKey(1) & 0xFF
        if key in (27, ord("q")) or cv2.getWindowProperty(self.title, cv2.WND_PROP_VISIBLE) < 1:
            return False
        if key == ord("f"):
            self.full = not self.full
            cv2.setWindowProperty(self.title, cv2.WND_PROP_FULLSCREEN,
                                  cv2.WINDOW_FULLSCREEN if self.full else cv2.WINDOW_NORMAL)
        if self.size() != self.drawn:        # resized while no new frame arrives
            self.draw()
        return True


def jpeg_size(data):
    """(width, height) from the JPEG's SOF0 header, or None."""
    i = data.find(b"\xff\xc0", 0, 2048)
    if i < 0 or i + 9 > len(data):
        return None
    h, w = struct.unpack("!HH", data[i + 5:i + 9])
    return w, h


def fit(cv2, img, w, h):
    """img scaled to fit into w x h with its aspect ratio, black borders."""
    ih, iw = img.shape[:2]
    scale = min(w / iw, h / ih)
    nw, nh = max(1, min(w, round(iw * scale))), max(1, min(h, round(ih * scale)))
    if (nw, nh) != (iw, ih):
        img = cv2.resize(img, (nw, nh), interpolation=cv2.INTER_AREA if scale < 1 else cv2.INTER_LINEAR)
    x, y = (w - nw) // 2, (h - nh) // 2
    if (nw, nh) == (w, h):
        return img
    return cv2.copyMakeBorder(img, y, h - nh - y, x, w - nw - x, cv2.BORDER_CONSTANT)


def window_size(text):
    try:
        w, h = (int(v) for v in text.lower().split("x"))
        if w > 0 and h > 0:
            return w, h
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("expected WIDTHxHEIGHT, e.g. 960x540")


def env_int(key, default):
    """Integer setting from the environment, else from <repo>/.env, else default."""
    if os.environ.get(key):
        return int(os.environ[key])
    env = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env")
    try:
        with open(env) as f:
            for line in f:
                k, sep, v = line.strip().partition("=")
                v = v.strip().strip("'\"")
                if sep and k.strip() == key and v:
                    return int(v)
    except OSError:
        pass
    return default


def default_port():
    return env_int("HDMI2UDP_PORT", 5000)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=default_port(),
                    help="UDP port (default: HDMI2UDP_PORT from .env, else 5000)")
    ap.add_argument("--pcap", help="read a pcap file instead of the network")
    ap.add_argument("--ref", help="directory with reference frame_N.jpg (offline check)")
    ap.add_argument("--repeat", type=int, default=1, help="offline check: each reference frame is sent N times")
    ap.add_argument("--save", help="write received frames into this directory")
    ap.add_argument("--no-show", action="store_true")
    ap.add_argument("--size", type=window_size, default=(1280, 720), metavar="WxH",
                    help="initial window size (default 1280x720)")
    args = ap.parse_args()

    show = not args.no_show and not args.pcap
    if show or args.ref:
        import cv2, numpy as np
        # pip OpenCV's Qt build ships no fonts and sets QT_QPA_FONTDIR to its own
        # empty folder while importing; point it at the system fonts afterwards
        # (Qt reads it when the first window opens) - silences the warnings
        if os.path.isdir("/usr/share/fonts/truetype/dejavu"):
            os.environ["QT_QPA_FONTDIR"] = "/usr/share/fonts/truetype/dejavu"
    df = StreamDeframer()
    if args.save:
        os.makedirs(args.save, exist_ok=True)

    if args.pcap:
        frames = []
        for pl in pcap_payloads(args.pcap, args.port):
            frames += df.feed(pl)
        print(f"{len(frames)} frames, {df.bad} broken")
        ok = True
        refs = sorted(os.listdir(args.ref)) if args.ref else []
        for i, f in enumerate(frames):
            img = Decoder(cv2, np).decode(f) if args.ref else None
            msg = f"frame {i}: {len(f)} bytes"
            if args.ref:
                ref = open(os.path.join(args.ref, f"frame_{(i // args.repeat) % len(refs)}.jpg"), "rb").read()
                same = (f == ref)
                ok &= same and img is not None
                msg += f", decodes {img.shape[1]}x{img.shape[0]}" if img is not None else ", DOES NOT DECODE"
                msg += ", identical to reference" if same else ", DIFFERS from reference"
            print(msg)
            if args.save:
                open(os.path.join(args.save, f"rx_{i:05d}{frame_ext(f)}"), "wb").write(f)
        sys.exit(0 if ok and frames else 1)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if hasattr(socket, "SO_REUSEPORT"):   # several receivers may listen at once
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)
    try:
        sock.bind(("0.0.0.0", args.port))
    except OSError as e:
        sys.exit(f"UDP port {args.port}: {e.strerror} (is the dashboard running? switch its video off)")
    print(f"listening on UDP port {args.port} (Ctrl+C to stop)")
    rx = LiveReceiver(sock, args.save)
    rx.start()
    win = Window(cv2, "hdmi2udp", args.size) if show else None
    dec = Decoder(cv2, np) if show else None
    seen = 0
    try:
        while rx.is_alive():
            if not show:
                rx.join(1.0)
                continue
            seen, f = rx.newest(seen, 0.02)
            if f is not None:
                img = f if isinstance(f, np.ndarray) else win.decode(dec, f)   # H.264: decoded
                if img is None:
                    rx.undecodable += 1
                else:
                    win.show(img)
                    rx.shown += 1
            if not win.poll():
                break
        else:
            sys.exit("receiver thread stopped")
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
