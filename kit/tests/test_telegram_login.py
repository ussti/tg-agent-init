"""Tests for kit/bin/tinyqr.py and the QR path of kit/bin/telegram-login.py.

The QR vectors were checked when written: the same matrices come out of the `qrcode`
library with the same mask, and a barcode reader decodes every length 1-213.
Telethon is not installed here: a fake client and fake telethon.errors stand in.
"""

import asyncio
import hashlib
import importlib.util
import io
import re
import sys
import types
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

BIN = Path(__file__).resolve().parents[1] / "bin"
sys.path.insert(0, str(BIN))
import tinyqr  # noqa: E402

spec = importlib.util.spec_from_file_location("telegram_login", BIN / "telegram-login.py")
tl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tl)


def digest(matrix: list[list[bool]]) -> str:
    bits = "".join("1" if c else "0" for row in matrix for c in row)
    return hashlib.sha256(bits.encode()).hexdigest()


class TinyQrTest(unittest.TestCase):
    VECTORS = {
        "tg://login?token=AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA":
            (33, "2c00c2b97b5058720596b2192237c305534be1636410fe520f361c33f509b733"),
        "HELLO": (21, "3e46edc4531321e7fd0376f170a34f7401b798e06a75c1eef7fcc77744552966"),
        "x" * 200: (57, "750d745db4aee09b5c9b697460b281158c0082a31e53c4f09d5f822ae023e10f"),
    }

    def test_known_matrices(self) -> None:
        for text, (size, want) in self.VECTORS.items():
            m = tinyqr.encode(text)
            self.assertEqual(len(m), size, text)
            self.assertEqual(digest(m), want, text)

    def test_capacity(self) -> None:
        self.assertEqual(len(tinyqr.encode("a" * 213)), 57)  # version 10-M holds 213 bytes
        with self.assertRaises(ValueError):
            tinyqr.encode("a" * 214)

    def test_render_round_trip(self) -> None:
        m = tinyqr.encode("tg://login?token=abc")
        with mock.patch.dict("os.environ", {}, clear=True):
            text = tinyqr.render(m, quiet=4)
        cells = [re.findall(r"\x1b\[(\d+);(\d+)m▀", line) for line in text.split("\n")]
        full = len(m) + 8
        self.assertEqual(len(cells), (full + 1) // 2)
        back = [[False] * full for _ in range(len(cells) * 2)]
        for r, row in enumerate(cells):
            self.assertEqual(len(row), full)
            for x, (fg, bg) in enumerate(row):
                back[2 * r][x], back[2 * r + 1][x] = fg == "30", bg == "40"
        self.assertEqual([row[4:-4] for row in back[4:4 + len(m)]], m)
        self.assertFalse(any(back[0]) or any(row[0] for row in back))  # quiet zone

    def test_render_no_color(self) -> None:
        with mock.patch.dict("os.environ", {"NO_COLOR": "1"}):
            text = tinyqr.render(tinyqr.encode("x"))
        self.assertNotIn("\x1b", text)


class TtyIO(io.StringIO):
    def isatty(self) -> bool:
        return True


class PasswordNeeded(Exception):
    pass


class BadPassword(Exception):
    pass


class FakeQr:
    def __init__(self, outcomes: list) -> None:
        self.outcomes = outcomes
        self.url = "tg://login?token=first"
        self.recreated = 0

    async def wait(self) -> None:
        outcome = self.outcomes.pop(0)
        if outcome is not None:
            raise outcome

    async def recreate(self) -> None:
        self.recreated += 1
        self.url = f"tg://login?token=n{self.recreated}"


class FakeClient:
    def __init__(self, qr: FakeQr, passwords: list[bool] = ()) -> None:
        self.loop = asyncio.new_event_loop()
        self.qr = qr
        self.passwords = list(passwords)
        self.connected = False
        self.signed_with = []

    def connect(self) -> None:
        self.connected = True

    def qr_login(self) -> FakeQr:
        assert self.connected
        return self.qr

    def sign_in(self, password: str) -> None:
        self.signed_with.append(password)
        if not self.passwords.pop(0):
            raise BadPassword()


class QrLoginTest(unittest.TestCase):
    def setUp(self) -> None:
        errors = types.ModuleType("telethon.errors")
        errors.SessionPasswordNeededError = PasswordNeeded
        errors.PasswordHashInvalidError = BadPassword
        telethon = types.ModuleType("telethon")
        telethon.errors = errors
        patcher = mock.patch.dict(sys.modules, {"telethon": telethon, "telethon.errors": errors})
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_login(self, client: FakeClient, out: io.StringIO | None = None,
                  columns: int = 80) -> str:
        out = out if out is not None else TtyIO()
        size = mock.patch.object(tl.shutil, "get_terminal_size",
                                 return_value=tl.os.terminal_size((columns, 24)))
        with redirect_stdout(out), size:
            try:
                self.result = tl.qr_login(client)
            finally:
                client.loop.close()
        return out.getvalue()

    def test_no_terminal_no_qr(self) -> None:
        client = FakeClient(FakeQr([None]))
        self.assertEqual(self.run_login(client, out=io.StringIO()), "")
        self.assertFalse(self.result)
        self.assertFalse(client.connected)
        with redirect_stdout(io.StringIO()), mock.patch("builtins.input") as ask:
            self.assertEqual(tl.choose_method(), "2")
        ask.assert_not_called()

    def test_narrow_window_falls_back(self) -> None:
        client = FakeClient(FakeQr([None]))
        out = self.run_login(client, columns=30)
        self.assertFalse(self.result)
        self.assertIn("phone number instead", out)
        self.assertNotIn("\x1b[", out)

    def test_lines_fit_the_window(self) -> None:
        qr = FakeQr([None])
        qr.url = "tg://login?token=" + "A" * 43  # the real length: a 33-module code
        out = self.run_login(FakeClient(qr), columns=44)
        self.assertTrue(self.result)
        for line in out.splitlines():
            self.assertLessEqual(len(re.sub(r"\x1b\[[0-9;]*m", "", line)), 44)

    def test_scanned_first_time(self) -> None:
        client = FakeClient(FakeQr([None]))
        out = self.run_login(client)
        self.assertTrue(self.result)
        self.assertIn("Link Desktop Device", out)
        self.assertNotIn("token=", out)  # the token is drawn, never printed
        self.assertEqual(client.qr.recreated, 0)

    def test_expired_codes_are_refreshed(self) -> None:
        client = FakeClient(FakeQr([asyncio.TimeoutError(), asyncio.TimeoutError(), None]))
        self.run_login(client)
        self.assertEqual(client.qr.recreated, 2)

    def test_gives_up_after_rounds(self) -> None:
        client = FakeClient(FakeQr([asyncio.TimeoutError()] * tl.QR_ROUNDS))
        with self.assertRaises(SystemExit):
            self.run_login(client)
        self.assertEqual(client.qr.recreated, tl.QR_ROUNDS - 1)  # none after the last code

    def test_two_step_password_with_retry(self) -> None:
        client = FakeClient(FakeQr([PasswordNeeded()]), passwords=[False, True])
        with mock.patch.object(tl, "getpass", side_effect=["wrong", "right"]):
            self.run_login(client)
        self.assertEqual(client.signed_with, ["wrong", "right"])

    def test_two_step_password_three_misses(self) -> None:
        client = FakeClient(FakeQr([PasswordNeeded()]), passwords=[False] * 3)
        with mock.patch.object(tl, "getpass", return_value="nope"), \
                self.assertRaises(SystemExit):
            self.run_login(client)

    def test_choose_method(self) -> None:
        with redirect_stdout(TtyIO()):
            with mock.patch("builtins.input", side_effect=[""]):
                self.assertEqual(tl.choose_method(), "1")
            with mock.patch("builtins.input", side_effect=["x", "2"]):
                self.assertEqual(tl.choose_method(), "2")


if __name__ == "__main__":
    unittest.main()
