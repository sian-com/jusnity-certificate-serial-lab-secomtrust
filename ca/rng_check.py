"""生成器の検査（設定を変えるときと起動時）と、発行前の番号の検査。"""
import serials

MIN_BITS = 64
MAX_BITS = 159
SAMPLE_SIZE = 16


def check_generator(mode: str) -> dict:
    """番号の長さを確かめる。"""
    generator = serials.make_generator(mode)
    samples = [generator.next() for _ in range(SAMPLE_SIZE)]
    length_ok = all(MIN_BITS <= s.bit_length() <= MAX_BITS for s in samples)
    return {"mode": mode, "ok": length_ok, "checks": {"length": length_ok}}


def pre_issuance_ok(serial: int, issued_serials: set[str]) -> bool:
    """発行の直前に、番号の長さを確かめる。"""
    del issued_serials
    return 0 < serial.bit_length() <= MAX_BITS
