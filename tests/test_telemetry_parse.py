"""scripts/telemetry.py: decoding of the DDR3 fields (memory test / frame buffer)."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
import telemetry  # noqa: E402


def record(dflags, passes, errors, pass_cyc):
    head = telemetry.MAGIC + bytes([2]) + bytes(telemetry.RECORD.size - 5)
    return head + telemetry.DDR3.pack(dflags, 0, passes, errors, pass_cyc, 0)


def test_frame_buffer_mode():
    t = telemetry.parse(record(1 | 3 << 1, 1200, 0, 0x5A_04AF))
    assert t["ddr_calibrated"] and t["ddr_phase"] == "framebuffer"
    assert (t["fb_frames_written"], t["fb_frames_read"], t["fb_words_lost"]) == (1200, 0x04AF, 0)
    assert t["fb_frames_p"] == 0x5A                  # H.264: P pictures in the high half
    assert t["ddr_passes"] is None and t["ddr_mb_s"] is None
    assert ("frame buffer: 1200 frames written, 1199 read (90 of them P pictures), 0 words lost"
            in telemetry.ddr_summary(t))
    t = telemetry.parse(record(1 | 3 << 1, 1200, 0, 0x04AF))      # MJPEG: no P count shown
    assert "1199 read, 0 words lost" in telemetry.ddr_summary(t)


def test_memory_test_mode():
    t = telemetry.parse(record(1 | 2 << 1, 7, 0, 53_687_091))
    assert t["ddr_phase"] == "read" and t["ddr_passes"] == 7 and t["ddr_mb_s"] == 1000
    assert t["fb_frames_written"] is None
