#!/usr/bin/env python3
"""Receive the FPGA's MJPEG-over-UDP stream and show it.

The FPGA sends raw JPEG bytes in UDP datagrams (broadcast, port 5000, no extra
header). Frames are cut at the JPEG markers SOI (FF D8) ... EOI (FF D9).

  live:     uv run scripts/mjpeg_udp_rx.py                 # window (OpenCV)
            uv run scripts/mjpeg_udp_rx.py --save out_dir  # also write .jpg files
            uv run scripts/mjpeg_udp_rx.py --no-show       # stats only
  offline:  uv run scripts/mjpeg_udp_rx.py --pcap sim_build/tb_udp_mjpeg/udp_mjpeg.pcap \\
                --ref build/test_mjpeg                      # check against reference frames

Alternative without this script:  ffplay -f mjpeg -fflags nobuffer udp://0.0.0.0:5000

A separate thread empties the socket, so slow decoding/drawing cannot make the
kernel drop packets; the window always shows the newest frame and skips the rest.

Stats line:
  fps      complete frames received       shown    frames drawn in the window
  broken   frames discarded: their EOI never arrived (a new SOI came first), or
           the kernel dropped packets inside them, or they did not decode
  dropped  packets lost in this PC's socket buffer (receiver too slow)
--save writes every complete frame.
"""
import argparse, os, socket, struct, sys, threading, time

SOI, EOI = b"\xff\xd8", b"\xff\xd9"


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


class LiveReceiver(threading.Thread):
    """Empties the socket, cuts frames, prints stats; keeps only the newest frame."""
    SO_RXQ_OVFL = 40                 # Linux: report the socket's drop counter

    def __init__(self, sock, save=None):
        super().__init__(daemon=True)
        self.sock, self.save = sock, save
        self.cond = threading.Condition()
        self.latest = None
        self.shown = self.undecodable = 0     # written by the display thread
        self.ovfl = sys.platform.startswith("linux")
        if self.ovfl:
            sock.setsockopt(socket.SOL_SOCKET, self.SO_RXQ_OVFL, 1)

    def take(self, timeout):
        """Newest frame not taken yet, or None after timeout."""
        with self.cond:
            if self.latest is None:
                self.cond.wait(timeout)
            f, self.latest = self.latest, None
            return f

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
        df = Deframer()
        dropped = pk = nbytes = last_frames = last_shown = 0
        t0 = time.monotonic()
        while True:
            data, drops = self.recv()
            if drops is not None and drops != dropped:
                dropped = drops
                df.gap()
            pk += 1
            nbytes += len(data)
            for f in df.feed(data):
                if self.save:
                    with open(os.path.join(self.save, f"rx_{df.frames:05d}.jpg"), "wb") as out:
                        out.write(f)
                with self.cond:
                    self.latest = f
                    self.cond.notify()
            dt = time.monotonic() - t0
            if dt >= 1.0:
                shown = self.shown
                print(f"{(df.frames - last_frames) / dt:5.1f} fps  shown {(shown - last_shown) / dt:5.1f}  "
                      f"{pk / dt:7.0f} pkt/s  {nbytes * 8 / dt / 1e6:6.2f} Mbit/s  frames {df.frames}  "
                      f"broken {df.bad + self.undecodable}  dropped {dropped}", flush=True)
                t0, pk, nbytes = time.monotonic(), 0, 0
                last_frames, last_shown = df.frames, shown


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


def default_port():
    """HDMI2UDP_PORT from the environment, else from <repo>/.env, else 5000."""
    if os.environ.get("HDMI2UDP_PORT"):
        return int(os.environ["HDMI2UDP_PORT"])
    env = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env")
    try:
        with open(env) as f:
            for line in f:
                k, sep, v = line.strip().partition("=")
                if sep and k.strip() == "HDMI2UDP_PORT" and v.strip().strip("'\""):
                    return int(v.strip().strip("'\""))
    except OSError:
        pass
    return 5000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=default_port(),
                    help="UDP port (default: HDMI2UDP_PORT from .env, else 5000)")
    ap.add_argument("--pcap", help="read a pcap file instead of the network")
    ap.add_argument("--ref", help="directory with reference frame_N.jpg (offline check)")
    ap.add_argument("--repeat", type=int, default=1, help="offline check: each reference frame is sent N times")
    ap.add_argument("--save", help="write received frames into this directory")
    ap.add_argument("--no-show", action="store_true")
    args = ap.parse_args()

    show = not args.no_show and not args.pcap
    if show or args.ref:
        import cv2, numpy as np
        # pip OpenCV's Qt build ships no fonts and sets QT_QPA_FONTDIR to its own
        # empty folder while importing; point it at the system fonts afterwards
        # (Qt reads it when the first window opens) - silences the warnings
        if os.path.isdir("/usr/share/fonts/truetype/dejavu"):
            os.environ["QT_QPA_FONTDIR"] = "/usr/share/fonts/truetype/dejavu"
    df = Deframer()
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
            img = cv2.imdecode(np.frombuffer(f, np.uint8), cv2.IMREAD_COLOR) if args.ref else None
            msg = f"frame {i}: {len(f)} bytes"
            if args.ref:
                ref = open(os.path.join(args.ref, f"frame_{(i // args.repeat) % len(refs)}.jpg"), "rb").read()
                same = (f == ref)
                ok &= same and img is not None
                msg += f", decodes {img.shape[1]}x{img.shape[0]}" if img is not None else ", DOES NOT DECODE"
                msg += ", identical to reference" if same else ", DIFFERS from reference"
            print(msg)
            if args.save:
                open(os.path.join(args.save, f"rx_{i:05d}.jpg"), "wb").write(f)
        sys.exit(0 if ok and frames else 1)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if hasattr(socket, "SO_REUSEPORT"):   # several receivers may listen at once
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)
    sock.bind(("0.0.0.0", args.port))
    print(f"listening on UDP port {args.port} (Ctrl+C to stop)")
    rx = LiveReceiver(sock, args.save)
    rx.start()
    try:
        while rx.is_alive():
            if not show:
                rx.join(1.0)
                continue
            f = rx.take(0.05)
            if f is not None:
                img = cv2.imdecode(np.frombuffer(f, np.uint8), cv2.IMREAD_COLOR)
                if img is None:
                    rx.undecodable += 1
                else:
                    cv2.imshow("hdmi2udp MJPEG", img)
                    rx.shown += 1
            if rx.shown and cv2.waitKey(1) & 0xFF in (27, ord("q")):
                break
        else:
            sys.exit("receiver thread stopped")
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
