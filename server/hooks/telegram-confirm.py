#!/usr/bin/env python3
"""PreToolUse guard for the owner's personal Telegram account (mcp__telegram__*).

Reading is free. Every other telegram-mcp tool (send, forward, edit, delete, join,
leave, contacts, admin, ...) runs only when the message that started this turn is
the owner's explicit confirmation in the bot chat: a short "yes" from
OWNER_CHAT_ID and nothing else. Anything else is denied with a reason that tells
the agent to ask the owner first.

A guardrail, not a sandbox: one "yes" covers the rest of that turn, and the hook
cannot see whether the yes was meant for this exact action.

Input: the PreToolUse JSON on stdin. AGENT_WS is the parent of this hooks dir
(TELEGRAM_CONFIRM_AGENT_WS overrides it for tests).
"""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

PREFIX = "mcp__telegram__"
# Not read-only by annotation, yet harmless: local files, read receipts, typing.
FREE_TOOLS = {
    "download_media", "download_story", "export_chat_history", "mark_as_read",
    "mark_messages_read", "mark_topic_as_read", "send_typing",
}
YES = {
    "да", "дa", "ага", "угу", "ок", "окей", "оке", "подтверждаю", "отправляй", "отправь",
    "делай", "давай", "можно", "разрешаю", "го", "конечно", "верно",
    "yes", "y", "yep", "yeah", "ok", "okay", "sure", "confirm", "confirmed", "go",
    "send", "approve", "approved", "👍",
}
MAX_WORDS = 4
TAIL_BYTES = 512 * 1024
ASK = ("Telegram account action blocked: ask the owner in the bot chat what exactly you "
       "are about to do (chat, text, action) and wait for an explicit yes in the next "
       "message. Reading needs no confirmation.")


def agent_ws() -> Path:
    override = os.environ.get("TELEGRAM_CONFIRM_AGENT_WS")
    return Path(override) if override else Path(__file__).resolve().parent.parent


def owner_id(ws: Path) -> str:
    conf = ws / "agent.conf"
    if conf.is_file():
        for raw in conf.read_text(encoding="utf-8").splitlines():
            match = re.match(r'^OWNER_CHAT_ID="?(-?[0-9]+)"?$', raw.strip())
            if match:
                return match[1]
    return ""


def readonly_tools(ws: Path) -> set[str]:
    path = ws / "kit" / "vendor" / "telegram-mcp" / "current" / "readonly-tools.txt"
    try:
        return {t.strip() for t in path.read_text(encoding="utf-8").splitlines() if t.strip()}
    except OSError:
        return set()


def text_of(content) -> str | None:
    """Prompt text of a user message; None for a tool_result-only (synthetic) message."""
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return None
    blocks = [b for b in content if isinstance(b, dict)]
    if blocks and all(b.get("type") == "tool_result" for b in blocks):
        return None
    return "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")


def last_prompt(transcript: str) -> str | None:
    """Text of the latest real user prompt in the transcript (JSONL).

    Records are split on a literal newline only (JSON strings may hold U+2028 and
    friends). A malformed record on the way back means None: never fall through
    to an older prompt. Only the cut first record of a bounded tail read is skipped.
    """
    try:
        with open(transcript, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            start = max(0, size - TAIL_BYTES)
            fh.seek(start)
            records = fh.read().split(b"\n")
    except OSError:
        return None
    if start > 0:
        records = records[1:]
    for raw in reversed(records):
        if not raw.strip():
            continue
        try:
            entry = json.loads(raw.decode("utf-8"))
        except ValueError:
            return None
        if not isinstance(entry, dict) or entry.get("type") != "user" or entry.get("isMeta"):
            continue
        message = entry.get("message") or {}
        text = text_of(message.get("content"))
        if text is not None:
            return text
    return None


CHANNEL_OPEN = re.compile(r"<channel\s([^>]*)>")
ATTR = re.compile(r'([a-z_]+)="([^"]*)"')
PASTED = re.compile(r"^<pasted_content[^>]*>\s*")
METADATA = re.compile(r"<untrusted_metadata\b.*?</untrusted_metadata>", re.S)


def is_owner_yes(prompt: str, owner: str) -> bool:
    """The prompt is one channel message from the owner saying only yes."""
    text = PASTED.sub("", prompt.strip(), count=1)
    if not owner or not text.startswith("<channel"):
        return False
    match = CHANNEL_OPEN.match(text)
    if not match:
        return False
    attrs = dict(ATTR.findall(match[1]))
    if attrs.get("source") != "telegram" or attrs.get("user_id") != owner:
        return False
    if attrs.get("chat_id") != owner or attrs.get("guest"):
        return False  # only the private chat with the bot
    end = text.rfind("</channel>")
    if end < match.end() or text[end + len("</channel>"):].strip():
        return False
    body = METADATA.sub(" ", text[match.end():end])
    if "<" in body:
        return False  # media, a second message, anything but plain words
    words = re.sub(r"[.,!?…:;()\"«»]", " ", body.lower().replace("ё", "е")).split()
    return 0 < len(words) <= MAX_WORDS and all(w in YES for w in words)


def deny(reason: str) -> None:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": reason,
    }}))


def main() -> int:
    try:
        data = json.load(sys.stdin)
    except ValueError:
        deny(ASK)
        return 0
    tool = str(data.get("tool_name", ""))
    if not tool.startswith(PREFIX):
        return 0
    name = tool[len(PREFIX):]
    ws = agent_ws()
    if name in FREE_TOOLS or name in readonly_tools(ws):
        return 0
    prompt = last_prompt(str(data.get("transcript_path", "")))
    if prompt is not None and is_owner_yes(prompt, owner_id(ws)):
        return 0
    deny(ASK)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # never fail open
        deny(ASK)
        sys.exit(0)
