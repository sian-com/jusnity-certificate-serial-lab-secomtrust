"""証明書のシリアル番号の生成器。

番号は 16 バイトの出力の最上位ビットを 0 にした正の整数（127 ビット）にする。
連番ではなく、0 より大きく 2**159 より小さい。
"""
import hashlib
import os
import threading
import time

SERIAL_BYTES = 16
_MASK = (1 << (SERIAL_BYTES * 8 - 1)) - 1


def _to_serial(raw: bytes) -> int:
    return int.from_bytes(raw[:SERIAL_BYTES], "big") & _MASK


class BootTimeSeededGenerator:
    """ハッシュ関数で出力を作る生成器。

    発行システムの起動時刻（秒）から作った値を、最初に使う前に初期値として与える。
    """

    name = "boot_time_seeded"

    def __init__(self, clock=time.time):
        boot_time = int(clock())
        self._seed = hashlib.sha256(f"lab-serial-seed:{boot_time}".encode()).digest()
        self._counter = 0
        self._lock = threading.Lock()

    def next(self) -> int:
        with self._lock:
            while True:
                block = hashlib.sha256(self._seed + self._counter.to_bytes(8, "big")).digest()
                self._counter += 1
                serial = _to_serial(block)
                if serial > 0:
                    return serial


class ShortRandomGenerator:
    """古い設定：OS の乱数源から 4 バイトだけ取る（番号が短い）。"""

    name = "short_random"

    def __init__(self, clock=time.time):
        del clock

    def next(self) -> int:
        while True:
            serial = int.from_bytes(os.urandom(4), "big")
            if serial > 0:
                return serial


MODES = {
    BootTimeSeededGenerator.name: BootTimeSeededGenerator,
    ShortRandomGenerator.name: ShortRandomGenerator,
}
DEFAULT_MODE = os.environ.get("LAB_SERIAL_MODE", "boot_time_seeded")


def make_generator(mode: str, clock=time.time):
    if mode not in MODES:
        raise KeyError(mode)
    return MODES[mode](clock=clock)


# 起動時に生成器を1つ作り、すべての発行局がこれを使う
_state_lock = threading.Lock()
_active_mode = DEFAULT_MODE
_active = make_generator(DEFAULT_MODE)


def available_modes() -> list[str]:
    return sorted(MODES)


def current_mode() -> str:
    return _active_mode


def set_mode(mode: str) -> None:
    global _active_mode, _active
    generator = make_generator(mode)
    with _state_lock:
        _active_mode, _active = mode, generator


def next_serial(issuer_key: str) -> int:
    del issuer_key
    with _state_lock:
        generator = _active
    return generator.next()
