"""scripts/mjpeg_udp_rx.py: joining the H.264 chunks of rtl/h264_merge.v into access units."""
import random
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from mjpeg_udp_rx import H264Deframer, StreamDeframer  # noqa: E402


def chunks(frame, sl, data, size=5):
    parts = [data[i:i + size] for i in range(0, len(data), size)] or [b""]
    return [b"H4" + bytes([sl]) + struct.pack("!HH", frame, i) + p + bytes([i == len(parts) - 1])
            for i, p in enumerate(parts)]


def picture(frame, top=b"\x00\x00\x00\x01top-slice-bytes", bottom=b"\x00\x00\x00\x01bottom"):
    return chunks(frame, 0, top + bytes([frame & 0xFF])), chunks(frame, 1, bottom), \
        top + bytes([frame & 0xFF]) + bottom


def test_in_order_and_interleaved():
    df = H264Deframer()
    out, want = [], []
    for f in range(3):
        a, b, au = picture(f)
        want.append(au)
        mixed = [x for pair in zip(a, b) for x in pair] + a[len(b):] + b[len(a):]
        for p in mixed:
            out += df.feed(p)
    assert out == want and df.frames == 3 and df.bad == 0


def test_shuffled_and_lost_chunk():
    random.seed(4)
    df = H264Deframer()
    a0, b0, _ = picture(0)
    a1, b1, au1 = picture(1)
    pk = a0[1:] + b0 + a1 + b1               # picture 0 lost its first chunk
    random.shuffle(pk)
    out = [au for p in pk for au in df.feed(p)]
    assert out == [au1] and df.bad == 1


def test_frame_number_wraps():
    df = H264Deframer()
    out = []
    for f in (0xFFFF, 0):
        a, b, au = picture(f)
        out += [x for p in a + b for x in df.feed(p)]
    assert len(out) == 2 and df.bad == 0


def test_jpeg_and_h264_side_by_side():
    df = StreamDeframer()
    a, b, au = picture(7)
    out = df.feed(b"\xff\xd8jpeg\xff\xd9") + [x for p in a + b for x in df.feed(p)]
    assert out == [b"\xff\xd8jpeg\xff\xd9", au] and df.frames == 2
