"""Log in to Telegram once and hand the session string back through a private file.

Run by agent-telegram with the telegram-mcp venv interpreter (Telethon lives there).
Input: TELEGRAM_API_ID, TELEGRAM_API_HASH, TELEGRAM_LOGIN_OUT (a 600 file to write).
Logs in by QR code (scanned in Telegram on the phone) or by phone number + login code;
either way asks for the two-step password (hidden) if the account has one.
Never prints the session string or the login token.
"""

import os
import shutil
import sys
from getpass import getpass

import tinyqr

QR_ROUNDS = 10  # a token lives ~30 s; give up after about five minutes
QUIET = 4  # light border around the code, in modules
SCAN_HINT = ("Telegram on your phone: Settings > Devices >\n"
             "Link Desktop Device, then scan this code.\n"
             "It refreshes by itself. Ctrl+C to stop.")
HINT_WIDTH = max(len(line) for line in SCAN_HINT.split("\n"))


def choose_method() -> str:
    if not sys.stdout.isatty():
        return "2"  # the QR picture is the login token: draw it only on a terminal
    print("How to log in:\n"
          "  1) QR code: scan it with Telegram on your phone (no phone number, no code)\n"
          "  2) phone number + login code (use this if the terminal is on that same phone)")
    while True:
        answer = input("Choose 1 or 2 [1]: ").strip() or "1"
        if answer in ("1", "2"):
            return answer
        print("Type 1 or 2.")


def ask_password(client) -> None:
    from telethon.errors import PasswordHashInvalidError

    for _ in range(3):
        try:
            client.sign_in(password=getpass("Two-step verification password (hidden): "))
            return
        except PasswordHashInvalidError:
            print("Wrong password, try again.")
    raise SystemExit("Telegram login failed: wrong two-step password three times")


def qr_login(client) -> bool:
    """Log in by QR; False when this terminal cannot show the code (caller falls back).

    The picture is the login token, so it is drawn only on a terminal, never into a
    pipe or a log file.
    """
    import asyncio

    from telethon.errors import SessionPasswordNeededError

    if not sys.stdout.isatty():
        return False
    client.connect()
    qr = client.qr_login()
    shown = 0
    for round_no in range(1, QR_ROUNDS + 1):
        matrix = tinyqr.encode(qr.url)
        need = max(len(matrix) + 2 * QUIET, HINT_WIDTH)
        columns = shutil.get_terminal_size((80, 24)).columns
        if columns < need:
            print(f"This window is {columns} columns wide; the QR code needs {need}. "
                  "Logging in by phone number instead.")
            return False
        picture = tinyqr.render(matrix, quiet=QUIET) + "\n" + SCAN_HINT
        if shown:
            sys.stdout.write(f"\x1b[{shown}F\x1b[J")  # redraw in place
        print(picture, flush=True)
        shown = picture.count("\n") + 1  # every line fits the window: no wrapped rows
        try:
            client.loop.run_until_complete(qr.wait())
            return True
        except SessionPasswordNeededError:
            ask_password(client)
            return True
        except asyncio.TimeoutError:
            if round_no < QR_ROUNDS:
                client.loop.run_until_complete(qr.recreate())
    raise SystemExit("Telegram login failed: the QR code was not scanned in time")


def main() -> int:
    from telethon.sessions import StringSession
    from telethon.sync import TelegramClient

    api_id = int(os.environ["TELEGRAM_API_ID"])
    api_hash = os.environ["TELEGRAM_API_HASH"]
    out = os.environ["TELEGRAM_LOGIN_OUT"]

    client = TelegramClient(StringSession(), api_id, api_hash, device_model="Agent server")
    try:
        if not (choose_method() == "1" and qr_login(client)):
            client.start(
                phone=lambda: input("Phone number (international, +...): ").strip(),
                code_callback=lambda: input("Login code Telegram sent you: ").strip(),
                password=lambda: getpass("Two-step verification password (hidden): "),
            )
        if not client.is_user_authorized():
            raise SystemExit("Telegram login failed: not authorized")
        me = client.get_me()
        session = client.session.save()
    finally:
        client.disconnect()

    fd = os.open(out, os.O_WRONLY | os.O_TRUNC)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(session)
    name = " ".join(p for p in (me.first_name, me.last_name) if p) or "account"
    print(f"Logged in as {name}" + (f" (@{me.username})" if me.username else ""))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\nstopped", file=sys.stderr)
        sys.exit(130)
    except Exception as exc:  # noqa: BLE001 -- one readable line, no traceback with values
        print(f"Telegram login failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
