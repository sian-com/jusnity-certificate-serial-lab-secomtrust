"""生成器の検査（設定を変えるときと起動時）と、発行前の番号の検査。

長さだけでは予測できないことの証拠にならないため、次をすべて確かめる。
  length   各番号が 64 ビット以上の出力を含む長さである
  range    0 < 番号 < 2**159、かつ 20 オクテット以下
  unique   標本の中に重複がない
  not_reproducible_with_same_clock
           同じ時刻（固定した時計）で作った2つの生成器が同じ番号の列を出さない
"""
import serials

MIN_BITS = 64
MAX_BITS = 159
MAX_OCTETS = 20
SAMPLE_SIZE = 256
REPLAY_SIZE = 8
FROZEN_CLOCK = 1_767_225_600.0  # 検査用に固定した時刻（どの値でもよい）


def _in_range(serial: int) -> bool:
    return 0 < serial < (1 << MAX_BITS) and (serial.bit_length() + 7) // 8 <= MAX_OCTETS


def check_generator(mode: str) -> dict:
    first = serials.make_generator(mode, clock=lambda: FROZEN_CLOCK)
    second = serials.make_generator(mode, clock=lambda: FROZEN_CLOCK)
    samples = [first.next() for _ in range(SAMPLE_SIZE)]
    replay = [second.next() for _ in range(REPLAY_SIZE)]
    checks = {
        "length": all(s.bit_length() >= MIN_BITS for s in samples),
        "range": all(_in_range(s) for s in samples),
        "unique": len(set(samples)) == len(samples),
        "not_reproducible_with_same_clock": samples[:REPLAY_SIZE] != replay,
    }
    return {"mode": mode, "ok": all(checks.values()), "checks": checks}


def pre_issuance_ok(serial: int, issued_serials: set[str]) -> bool:
    """発行の直前に、範囲・長さと、同じ発行局の番号との重複を確かめる。"""
    if not isinstance(serial, int) or not _in_range(serial) or serial.bit_length() < MIN_BITS:
        return False
    return format(serial, "x") not in issued_serials
