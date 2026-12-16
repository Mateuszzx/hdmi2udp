"""tmds_symbol_check vs. a Python DVI 1.0 TMDS encoder, all 1024 symbols."""
import cocotb
from cocotb.triggers import Timer

from models import tmds_legal_symbols


@cocotb.test()
async def all_1024_symbols(dut):
    data, ctl = tmds_legal_symbols()
    wrong = []
    for sym in range(1024):
        dut.sym.value = sym
        await Timer(1, unit="ns")
        exp_valid = sym in data or sym in ctl
        exp_ctl = sym in ctl
        if (int(dut.valid.value), int(dut.is_ctl.value)) != (exp_valid, exp_ctl):
            wrong.append((sym, int(dut.valid.value), int(dut.is_ctl.value), exp_valid, exp_ctl))
    for w in wrong[:5]:
        dut._log.error("sym %03x: valid %d ctl %d, expected %d %d" % w)
    assert not wrong, f"{len(wrong)} symbols classified differently from the encoder model"
    dut._log.info(f"1024 symbols ok: {len(data | ctl)} legal ({len(ctl)} control tokens)")
