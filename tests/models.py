"""Reference models for the cocotb tests, written from the specs (not the RTL).

- rgb_to_yuyv_stream: JFIF / BT.601 full-range RGB -> YCbCr in 16-bit fixed
  point, packed as YUYV (Cb on the even pixel, Cr on the odd one).
- tmds_legal_symbols: every 10-bit symbol a DVI 1.0 TMDS encoder can emit.
- parse_gmii_frames / parse_udp: Ethernet + IPv4 + UDP decoding with checks.
"""
import struct
import zlib

# ---------------------------------------------------------------- BT.601 ----
# JFIF full-range coefficients * 2^16 (the values libjpeg calls FIX(...)).
_Y = (19595, 38470, 7471)
_CB = (-11056, -21712, 32768)
_CR = (32768, -27440, -5328)


def _clamp8(v):
    return 0 if v < 0 else 255 if v > 255 else v


def rgb_to_ycbcr(r, g, b):
    """Integer JFIF conversion: (sum + 2^15) >> 16, chroma + 128, clamped."""
    y = (_Y[0] * r + _Y[1] * g + _Y[2] * b + 32768) >> 16
    cb = ((_CB[0] * r + _CB[1] * g + _CB[2] * b + 32768) >> 16) + 128
    cr = ((_CR[0] * r + _CR[1] * g + _CR[2] * b + 32768) >> 16) + 128
    return _clamp8(y), _clamp8(cb), _clamp8(cr)


def rgb_to_yuyv_stream(pixels):
    """pixels: list of (r, g, b, last, sof) -> list of (word16, last, sof).

    Each pixel keeps its own Y; chroma alternates Cb (even) / Cr (odd);
    the start-of-frame pixel always counts as even.
    """
    out, odd = [], False
    for r, g, b, last, sof in pixels:
        y, cb, cr = rgb_to_ycbcr(r, g, b)
        if sof or not odd:
            out.append(((cb << 8) | y, last, sof))
            odd = True
        else:
            out.append(((cr << 8) | y, last, sof))
            odd = False
    return out


# ------------------------------------------------------------------ TMDS ----
TMDS_CTL_TOKENS = (0b1101010100, 0b0010101011, 0b0101010100, 0b1010101011)


def _ones(v, n=8):
    return bin(v & ((1 << n) - 1)).count("1")


def tmds_encode(d, cnt):
    """DVI 1.0 TMDS encoder for one data byte. Returns (symbol10, new_cnt)."""
    n1 = _ones(d)
    use_xnor = n1 > 4 or (n1 == 4 and (d & 1) == 0)
    qm = d & 1
    for i in range(1, 8):
        prev = (qm >> (i - 1)) & 1
        bit = (d >> i) & 1
        qm |= ((1 - (prev ^ bit)) if use_xnor else (prev ^ bit)) << i
    qm8 = 0 if use_xnor else 1
    qm |= qm8 << 8
    n1q = _ones(qm)
    n0q = 8 - n1q
    low = qm & 0xFF
    if cnt == 0 or n1q == n0q:
        if qm8:
            sym = (0 << 9) | (1 << 8) | low
            cnt += n1q - n0q
        else:
            sym = (1 << 9) | (0 << 8) | (~low & 0xFF)
            cnt += n0q - n1q
    elif (cnt > 0 and n1q > n0q) or (cnt < 0 and n0q > n1q):
        sym = (1 << 9) | (qm8 << 8) | (~low & 0xFF)
        cnt += 2 * qm8 + (n0q - n1q)
    else:
        sym = (0 << 9) | (qm8 << 8) | low
        cnt += -2 * (1 - qm8) + (n1q - n0q)
    return sym, cnt


def tmds_legal_symbols():
    """Data symbols for every byte from every reachable disparity, + tokens."""
    data = set()
    for d in range(256):
        for cnt in range(-10, 11, 2):
            data.add(tmds_encode(d, cnt)[0])
    return data, set(TMDS_CTL_TOKENS)


# ------------------------------------------------------- Ethernet / UDP ----
PREAMBLE_SFD = bytes([0x55] * 7 + [0xD5])


def ipv4_checksum(hdr):
    s = sum(struct.unpack("!10H", hdr))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (~s) & 0xFFFF


def parse_udp(frame):
    """frame: bytes from preamble through FCS. Returns dict or raises."""
    assert frame[:8] == PREAMBLE_SFD, f"bad preamble/SFD {frame[:8].hex()}"
    body, fcs = frame[8:-4], frame[-4:]
    assert zlib.crc32(body) == struct.unpack("<I", fcs)[0], "bad FCS"
    dst, src, ethertype = body[0:6], body[6:12], struct.unpack("!H", body[12:14])[0]
    assert ethertype == 0x0800, f"ethertype {ethertype:#06x}"
    ip = body[14:34]
    assert ip[0] == 0x45, "IPv4, IHL 5"
    assert ipv4_checksum(ip) == 0, "bad IPv4 header checksum"
    total_len = struct.unpack("!H", ip[2:4])[0]
    assert ip[9] == 17, "protocol UDP"
    udp = body[34:42]
    sport, dport, ulen, ucsum = struct.unpack("!HHHH", udp)
    payload = body[42:14 + total_len]
    assert ulen == 8 + len(payload) and total_len == 28 + len(payload), "lengths"
    return dict(dst_mac=dst, src_mac=src, src_ip=ip[12:16], dst_ip=ip[16:20],
                ip_id=struct.unpack("!H", ip[4:6])[0], sport=sport, dport=dport,
                udp_csum=ucsum, payload=payload)


def split_jpeg_frames(stream):
    """Cut a byte stream into JPEG files at SOI (FF D8) ... EOI (FF D9)."""
    frames, pos = [], 0
    while True:
        s = stream.find(b"\xff\xd8", pos)
        if s < 0:
            return frames
        e = stream.find(b"\xff\xd9", s + 2)
        if e < 0:
            return frames
        frames.append(stream[s:e + 2])
        pos = e + 2
