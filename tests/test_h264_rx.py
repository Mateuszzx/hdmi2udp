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


# ---- H264Player: in-order decoding of P pictures, waiting for an IDR after a loss
# tests/data/h264_idr_5p_128x80.264: tb_h264's stream (scripts/sim.sh tb_h264 ->
# sim_build/tb_h264/out.264): one IDR then five P pictures, 128x80, every access unit
# starting with SPS + PPS.
STREAM = Path(__file__).resolve().parent / "data" / "h264_idr_5p_128x80.264"


def access_units():
    data = STREAM.read_bytes()
    sps = b"\x00\x00\x00\x01\x67"
    starts = [i for i in range(len(data)) if data.startswith(sps, i)]
    return [data[a:b] for a, b in zip(starts, starts[1:] + [len(data)])]


def test_player_decodes_idr_and_p_in_order():
    from mjpeg_udp_rx import H264Player, is_idr
    aus = access_units()
    assert len(aus) == 6 and is_idr(aus[0]) and not any(is_idr(a) for a in aus[1:])
    pl = H264Player()
    pics = [pl.push(n, au) for n, au in enumerate(aus)]
    assert all(p is not None and p.shape == (80, 128, 3) for p in pics)
    assert pl.waiting == 0 and pl.bad == 0


def test_player_waits_for_idr():
    from mjpeg_udp_rx import H264Player
    aus = access_units()
    pl = H264Player()
    assert pl.push(1, aus[1]) is None                # joined mid-GOP: no IDR yet
    assert pl.push(0, aus[0]) is not None            # (numbers wrap; any IDR starts it)
    assert pl.push(1, aus[1]) is not None
    assert pl.push(3, aus[3]) is None                # picture 2 lost
    assert pl.push(4, aus[4]) is None                # still waiting for an IDR
    assert pl.push(5, aus[0]) is not None            # the next IDR
    assert pl.waiting == 3
