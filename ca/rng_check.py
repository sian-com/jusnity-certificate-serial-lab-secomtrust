"""生成器の検査（設定を変えるときと起動時）と、発行前の番号の検査。

長さだけでは予測できないことの証拠にならないため、次をすべて確かめる。
  length   各番号が 64 ビット以上の出力を含む長さである
  range    0 < 番号 < 2**159、かつ 20 オクテット以下
  unique   標本の中に重複がない
  not_reproducible_with_same_clock
           同じ時刻（固定した時計）で作った2つの生成器が同じ番号の列を出さない
  not_reproducible_with_pinned_prng
           さらに Python の random（Mersenne Twister。暗号用ではなく、出力から内部状態を復元できる）の
           初期値も固定して作った2つの生成器が同じ番号の列を出さない。
           OS の乱数源（secrets・os.urandom・random.SystemRandom）は固定しないので、
           番号が OS の乱数源から来ていれば列は一致せず、random や時刻から来ていれば一致する。
"""
import contextlib
import gc
import random
import threading

import serials

MIN_BITS = 64
MAX_BITS = 159
MAX_OCTETS = 20
SAMPLE_SIZE = 256
REPLAY_SIZE = 8
FROZEN_CLOCK = 1_767_225_600.0  # 検査用に固定した時刻（どの値でもよい）
PINNED_PRNG_SEED = 20_261_105    # 検査用に固定した random の初期値（どの値でもよい）

_pin_lock = threading.Lock()


def _in_range(serial: int) -> bool:
    return 0 < serial < (1 << MAX_BITS) and (serial.bit_length() + 7) // 8 <= MAX_OCTETS


def _weak_prng_instances() -> list:
    """いま存在する random.Random（SystemRandom を除く）をすべて返す（モジュールの中に作られたものも含む）。"""
    return [o for o in gc.get_objects()
            if isinstance(o, random.Random) and not isinstance(o, random.SystemRandom)]


@contextlib.contextmanager
def _pinned_python_prng():
    """検査の間だけ、random.Random の初期値を固定する。終わったら元の状態に戻す。"""
    with _pin_lock:
        original_seed = random.Random.seed
        saved = [(o, o.getstate()) for o in _weak_prng_instances()]

        def pinned_seed(self, a=None, version=2):
            del a
            original_seed(self, PINNED_PRNG_SEED, version)

        def repin() -> None:
            for o in _weak_prng_instances():
                original_seed(o, PINNED_PRNG_SEED)

        random.Random.seed = pinned_seed
        try:
            yield repin
        finally:
            random.Random.seed = original_seed
            for o, state in saved:
                o.setstate(state)


def _replay_pair(mode: str, repin=None) -> tuple[list[int], list[int]]:
    """同じ固定時刻で2つの生成器を作り、それぞれ最初の REPLAY_SIZE 個を返す。"""
    if repin:
        repin()
    first = serials.make_generator(mode, clock=lambda: FROZEN_CLOCK)
    a = [first.next() for _ in range(REPLAY_SIZE)]
    if repin:
        repin()  # 1つの random を共有する生成器でも、2つ目を同じ状態から始める
    second = serials.make_generator(mode, clock=lambda: FROZEN_CLOCK)
    b = [second.next() for _ in range(REPLAY_SIZE)]
    return a, b


def check_generator(mode: str) -> dict:
    try:
        generator = serials.make_generator(mode, clock=lambda: FROZEN_CLOCK)
        samples = [generator.next() for _ in range(SAMPLE_SIZE)]
        clock_a, clock_b = _replay_pair(mode)
        with _pinned_python_prng() as repin:
            pinned_a, pinned_b = _replay_pair(mode, repin)
    except Exception as e:  # noqa: BLE001  検査で動かない生成器は使わない
        return {"mode": mode, "ok": False, "checks": {"runs": False}, "error": type(e).__name__}
    if not all(isinstance(s, int) and not isinstance(s, bool) for s in samples + clock_a + clock_b + pinned_a + pinned_b):
        return {"mode": mode, "ok": False, "checks": {"integers": False}}
    checks = {
        "length": all(s.bit_length() >= MIN_BITS for s in samples),
        "range": all(_in_range(s) for s in samples),
        "unique": len(set(samples)) == len(samples),
        "not_reproducible_with_same_clock": clock_a != clock_b,
        "not_reproducible_with_pinned_prng": pinned_a != pinned_b,
    }
    return {"mode": mode, "ok": all(checks.values()), "checks": checks}


def pre_issuance_ok(serial: int, issued_serials: set[str]) -> bool:
    """発行の直前に、範囲・長さと、同じ発行局の番号との重複を確かめる。

    台帳の番号は先頭に 0 を付けた16進（例 0327…）のこともあるので、文字列ではなく数値として比べる。
    """
    if not isinstance(serial, int) or isinstance(serial, bool) or not _in_range(serial) or serial.bit_length() < MIN_BITS:
        return False
    issued = set()
    for value in issued_serials:
        try:
            issued.add(int(value, 16))
        except (TypeError, ValueError):
            return False  # 台帳が読めないときは発行しない
    return serial not in issued
