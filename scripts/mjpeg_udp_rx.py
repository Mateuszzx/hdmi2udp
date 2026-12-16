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

Stats line: "broken" = frames whose EOI never arrived (a new SOI came first),
i.e. bytes lost between the encoder and this socket. --save writes every frame.
"""
import argparse, os, socket, struct, sys, time

SOI, EOI = b"\xff\xd8", b"\xff\xd9"


class Deframer:
    """Concatenates payloads and returns complete JPEG frames."""
    def __init__(self):
        self.buf = bytearray()
        self.frames = self.bad = 0

    def feed(self, data):
        self.buf += data
        out = []
        while True:
            s = self.buf.find(SOI)
            if s < 0:
                self.buf.clear()     # junk without a start marker
                break
            e = self.buf.find(EOI, s + 2)
            if e < 0:
                del self.buf[:s]
                break
            nxt = self.buf.find(SOI, s + 2, e)
            if nxt >= 0:             # a frame lost its end: resync on the next SOI
                self.bad += 1
                del self.buf[:nxt]
                continue
            out.append(bytes(self.buf[s:e + 2]))
            del self.buf[:e + 2]
            self.frames += 1
        return out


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
    t0, pk, nbytes, last_frames = time.time(), 0, 0, 0
    try:
        while True:
            data = sock.recv(65535)
            pk += 1
            nbytes += len(data)
            for f in df.feed(data):
                if args.save:
                    open(os.path.join(args.save, f"rx_{df.frames:05d}.jpg"), "wb").write(f)
                if show:
                    img = cv2.imdecode(np.frombuffer(f, np.uint8), cv2.IMREAD_COLOR)
                    if img is None:
                        df.bad += 1
                        continue
                    cv2.imshow("hdmi2udp MJPEG", img)
                    if cv2.waitKey(1) & 0xFF in (27, ord("q")):
                        raise KeyboardInterrupt
            dt = time.time() - t0
            if dt >= 1.0:
                print(f"{(df.frames - last_frames) / dt:5.1f} fps  {pk / dt:7.0f} pkt/s  "
                      f"{nbytes * 8 / dt / 1e6:6.2f} Mbit/s  frames {df.frames}  broken {df.bad}")
                t0, pk, nbytes, last_frames = time.time(), 0, 0, df.frames
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
