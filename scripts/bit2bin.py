#!/usr/bin/env python3
"""Strip the header of a Xilinx .bit file -> raw .bin for the SPI flash.

    python3 scripts/bit2bin.py in.bit out.bin

Refuses a bitstream that is not for the Mimas A7's xc7a50tfgg484.
Standard library only.
"""
import struct
import sys

PART = "7a50tfgg484"


def bit_payload(data):
    """(fields, payload) of a .bit file: fields a..d are strings, e the raw data."""
    n = struct.unpack(">H", data[:2])[0]
    pos = 2 + n + 2                       # magic block, then 0x0001
    fields = {}
    while True:
        key = chr(data[pos])
        pos += 1
        if key == "e":
            size = struct.unpack(">I", data[pos:pos + 4])[0]
            payload = data[pos + 4:pos + 4 + size]
            if len(payload) != size:
                raise ValueError("truncated file")
            return fields, payload
        if key not in "abcd":
            raise ValueError(f"unexpected field {key!r}")
        size = struct.unpack(">H", data[pos:pos + 2])[0]
        fields[key] = data[pos + 2:pos + 2 + size].rstrip(b"\0").decode()
        pos += 2 + size


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    with open(sys.argv[1], "rb") as f:
        data = f.read()
    try:
        fields, payload = bit_payload(data)
    except (ValueError, IndexError, struct.error) as e:
        sys.exit(f"ERROR: {sys.argv[1]} is not a valid .bit file ({e})")
    if fields.get("b") != PART:
        sys.exit(f"ERROR: bitstream is for {fields.get('b')}, expected {PART}")
    with open(sys.argv[2], "wb") as f:
        f.write(payload)
    print(f"{sys.argv[1]}: {fields['b']}, built {fields.get('c')} {fields.get('d')}, {len(payload)} bytes")


if __name__ == "__main__":
    main()
