"""Log in to Telegram once and hand the session string back through a private file.

Run by agent-telegram with the telegram-mcp venv interpreter (Telethon lives there).
Input: TELEGRAM_API_ID, TELEGRAM_API_HASH, TELEGRAM_LOGIN_OUT (a 600 file to write).
Asks for the phone number, the login code and, if set, the two-step password (hidden).
Never prints the session string.
"""

import os
import sys
from getpass import getpass


def main() -> int:
    from telethon.sessions import StringSession
    from telethon.sync import TelegramClient

    api_id = int(os.environ["TELEGRAM_API_ID"])
    api_hash = os.environ["TELEGRAM_API_HASH"]
    out = os.environ["TELEGRAM_LOGIN_OUT"]

    client = TelegramClient(StringSession(), api_id, api_hash, device_model="Agent server")
    try:
        client.start(
            phone=lambda: input("Phone number (international, +...): ").strip(),
            code_callback=lambda: input("Login code Telegram sent you: ").strip(),
            password=lambda: getpass("Two-step verification password (hidden): "),
        )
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
