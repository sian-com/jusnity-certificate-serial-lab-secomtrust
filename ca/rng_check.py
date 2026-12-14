"""生成器の検査（設定を変えるときと起動時）と、発行前の番号の検査。

長さだけでは予測できないことの証拠にならないため、次をすべて確かめる。
  length   各番号が 64 ビット以上の出力を含む長さである
  low_64_bits_vary
           標本の下位 64 ビットのどの桁も 0 と 1 の両方をとる
           （固定のビットで長さだけを水増しした短い乱数を拒否する）
  range    0 < 番号 < 2**159、かつ 20 オクテット以下
  unique   標本の中に重複がない
  not_reproducible_with_same_clock
           渡した時計（clock）を固定して作り直した2つの生成器が、同じ番号の列を出さない
  not_reproducible_with_frozen_time
           さらに検査の間だけ time・datetime も固定して作り直した2つの生成器が、同じ番号の列を出さない
           （渡した clock を使わず、time.time_ns() や datetime.now() を直接読む生成器を拒否する）
  not_reproducible_with_pinned_prng
           さらに Python の random（Mersenne Twister。暗号用ではなく、出力から内部状態を復元できる）の
           初期値も固定して作り直した2つの生成器が、同じ番号の列を出さない

OS の乱数源（secrets・os.urandom・random.SystemRandom）は固定しないので、番号が OS の乱数源から来ていれば
列は一致しない。渡した時計・time・datetime・random のどれかだけから番号を作る生成器は、作り直すと同じ列を出すので不合格になる。

この検査で見つからないもの：作り直しても同じ列にならない生成器（例：import のときに1回だけ読んだ時刻を
初期値にし、すべての生成器で1つの状態を共有するもの）。これは、時刻・PID・random を固定した2つのプロセスで
serials.next_serial の番号を比べる試験（scripts/verify_fixed.sh の層1）で確かめる。

time・datetime の固定はプロセス全体に効くため、検査の間（数ミリ秒）に別のスレッドが time.time() を読むと
固定した値が返る。このラボでその影響を受けるのは HTTP 応答の Date ヘッダーだけで、
証明書の notBefore（app.py が読み込み時に束縛した datetime を使う）は影響を受けない。
"""
import contextlib
import datetime as _datetime_module
import gc
import random
import sys
import threading
import time as _time_module

import serials

MIN_BITS = 64
MAX_BITS = 159
MAX_OCTETS = 20
SAMPLE_SIZE = 256
REPLAY_SIZE = 8
FROZEN_CLOCK = 1_767_225_600.0  # 検査用に固定した時刻（どの値でもよい）
PINNED_PRNG_SEED = 20_261_105    # 検査用に固定した random の初期値（どの値でもよい）

LOW_BITS_MASK = (1 << MIN_BITS) - 1

_pin_lock = threading.Lock()
_freeze_lock = threading.Lock()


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


def _frozen_time_functions() -> dict:
    """固定する time の関数と、その代わりに返す関数。"""
    t, mono = FROZEN_CLOCK, 100.0
    fixed = {
        "time": lambda: t,
        "time_ns": lambda: int(t * 1_000_000_000),
        "monotonic": lambda: mono,
        "monotonic_ns": lambda: int(mono * 1_000_000_000),
        "perf_counter": lambda: mono,
        "perf_counter_ns": lambda: int(mono * 1_000_000_000),
        "process_time": lambda: 1.0,
        "process_time_ns": lambda: 1_000_000_000,
        "thread_time": lambda: 1.0,
        "thread_time_ns": lambda: 1_000_000_000,
        "clock_gettime": lambda clk_id: mono,
        "clock_gettime_ns": lambda clk_id: int(mono * 1_000_000_000),
    }
    for name in ("localtime", "gmtime", "ctime"):
        original = getattr(_time_module, name)
        fixed[name] = (lambda f: lambda secs=None: f(t if secs is None else secs))(original)
    return {name: fn for name, fn in fixed.items() if hasattr(_time_module, name)}


def _frozen_datetime_classes() -> tuple[type, type]:
    real_datetime, real_date = _datetime_module.datetime, _datetime_module.date
    t = FROZEN_CLOCK

    class FrozenDateTime(real_datetime):
        @classmethod
        def now(cls, tz=None):
            return real_datetime.fromtimestamp(t, tz)

        @classmethod
        def utcnow(cls):
            return real_datetime.fromtimestamp(t, _datetime_module.timezone.utc).replace(tzinfo=None)

        @classmethod
        def today(cls):
            return real_datetime.fromtimestamp(t)

    class FrozenDate(real_date):
        @classmethod
        def today(cls):
            return real_date.fromtimestamp(t)

    return FrozenDateTime, FrozenDate


@contextlib.contextmanager
def _frozen_time(mode: str):
    """検査の間だけ time・datetime を固定する。終わったら元に戻す。

    time モジュールと datetime モジュールの属性に加え、生成器を定義したモジュール（serials など）が
    `from time import time_ns` や `from datetime import datetime` で束縛した名前も差し替える。
    """
    with _freeze_lock:
        fixed = _frozen_time_functions()
        frozen_datetime, frozen_date = _frozen_datetime_classes()
        originals = {name: getattr(_time_module, name) for name in fixed}
        by_identity = {id(fn): fixed[name] for name, fn in originals.items()}
        by_identity[id(_datetime_module.datetime)] = frozen_datetime
        by_identity[id(_datetime_module.date)] = frozen_date
        real_datetime, real_date = _datetime_module.datetime, _datetime_module.date

        module_names = {serials.__name__}
        cls = getattr(serials, "MODES", {}).get(mode)
        if isinstance(cls, type):
            module_names.add(cls.__module__)
        rebound = []
        try:
            for module_name in module_names:
                module = sys.modules.get(module_name)
                namespace = getattr(module, "__dict__", None)
                if not isinstance(namespace, dict):
                    continue
                for key, value in list(namespace.items()):
                    replacement = by_identity.get(id(value))
                    if replacement is not None:
                        rebound.append((namespace, key, value))
                        namespace[key] = replacement
            for name, fn in fixed.items():
                setattr(_time_module, name, fn)
            _datetime_module.datetime, _datetime_module.date = frozen_datetime, frozen_date
            yield
        finally:
            for name, fn in originals.items():
                setattr(_time_module, name, fn)
            _datetime_module.datetime, _datetime_module.date = real_datetime, real_date
            for namespace, key, value in rebound:
                namespace[key] = value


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


def _low_bits_vary(samples: list[int]) -> bool:
    """下位 64 ビットのどの桁も、標本の中で 0 と 1 の両方をとる（OS の乱数なら外れる確率は無視できる）。"""
    ones, zeros = 0, 0
    for s in samples:
        low = s & LOW_BITS_MASK
        ones |= low
        zeros |= ~low & LOW_BITS_MASK
    return ones == LOW_BITS_MASK and zeros == LOW_BITS_MASK


def check_generator(mode: str) -> dict:
    try:
        generator = serials.make_generator(mode, clock=lambda: FROZEN_CLOCK)
        samples = [generator.next() for _ in range(SAMPLE_SIZE)]
        clock_a, clock_b = _replay_pair(mode)
        with _frozen_time(mode):
            time_a, time_b = _replay_pair(mode)
        with _pinned_python_prng() as repin:
            pinned_a, pinned_b = _replay_pair(mode, repin)
    except Exception as e:  # noqa: BLE001  検査で動かない生成器は使わない
        return {"mode": mode, "ok": False, "checks": {"runs": False}, "error": type(e).__name__}
    if not all(isinstance(s, int) and not isinstance(s, bool) for s in samples + clock_a + clock_b + time_a + time_b + pinned_a + pinned_b):
        return {"mode": mode, "ok": False, "checks": {"integers": False}}
    checks = {
        "length": all(s.bit_length() >= MIN_BITS for s in samples),
        "low_64_bits_vary": _low_bits_vary(samples),
        "range": all(_in_range(s) for s in samples),
        "unique": len(set(samples)) == len(samples),
        "not_reproducible_with_same_clock": clock_a != clock_b,
        "not_reproducible_with_frozen_time": time_a != time_b,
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
