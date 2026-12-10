#!/usr/bin/env python3
"""secret-scan -- find likely secrets in a git patch before it leaves the server.

Reads `git diff -U0` / `git log -p -U0` output on stdin. Checks every added line
against known token formats and every touched path against secret file names.
Prints one path per hit (never the matched value) and exits 3 (HITS_EXIT) when anything was
found, 0 when the patch is clean.

Used by snapshot.sh (each new snapshot, before it is committed) and by
backup-github.sh (the whole local snapshot history, before the first push).
"""

from __future__ import annotations

import re
import sys
from collections.abc import Iterable

# Exit code for "secrets found". Not 1: an uncaught Python error also exits 1, and a
# crashed scan must never read as a finding with no paths, or as clean.
HITS_EXIT = 3

# Same token formats as scripts/leak-scan.sh, plus Google credentials.
CONTENT_PATTERNS: tuple[re.Pattern[str], ...] = tuple(re.compile(p) for p in (
    r"[0-9]{8,10}:AA[A-Za-z0-9_-]{30,}",      # Telegram bot token
    r"sk-ant-[A-Za-z0-9_-]{20,}",             # Anthropic key / OAuth token
    r"gh[pousr]_[A-Za-z0-9]{30,}",            # GitHub token
    r"github_pat_[A-Za-z0-9_]{30,}",          # GitHub fine-grained token
    r"gsk_[A-Za-z0-9]{20,}",                  # Groq key
    r"sk-[A-Za-z0-9]{32,}",                   # generic sk- key
    r"sk-(proj|svcacct|admin)-[A-Za-z0-9_-]{20,}",  # OpenAI project / service key
    r"[sr]k_live_[A-Za-z0-9]{20,}",           # Stripe live key
    r"xox[abprs]-[A-Za-z0-9-]{10,}",          # Slack token
    r"npm_[A-Za-z0-9]{36}",                   # npm token
    r"AKIA[0-9A-Z]{16}",                      # AWS access key id
    r"AIza[0-9A-Za-z_-]{35}",                 # Google API key
    r"ya29\.[0-9A-Za-z_-]{20,}",              # Google OAuth access token
    r"1//0[0-9A-Za-z_-]{30,}",                # Google OAuth refresh token
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----",    # PEM private key
))

# File names that hold secrets whatever their content.
NAME_PATTERN = re.compile(
    r"(^|/)("
    r"\.env(\.[^/]*)?"
    r"|[^/]*\.(key|pem|p12|pfx)"
    r"|id_(rsa|ed25519|ecdsa)"
    r"|credentials\.json|token\.json|client_secret[^/]*\.json"
    r"|\.credentials\.json"
    r")$"
    r"|(^|/)secrets/"
)
NAME_ALLOWED = re.compile(r"(^|/)\.env\.(example|sample|template)$")

DIFF_HEADER = re.compile(r'^diff --git "?a/.* "?b/(.*?)"?$')


def unquote(path: str) -> str:
    """Git quotes paths with unusual characters; strip the quotes for matching."""
    if len(path) >= 2 and path[0] == '"' and path[-1] == '"':
        return path[1:-1]
    return path


def scan(lines: Iterable[str]) -> list[str]:
    """Return the sorted, unique paths with a hit in the patch lines."""
    hits: set[str] = set()
    current = ""
    in_header = False  # between "diff --git" and the first hunk
    for raw in lines:
        line = raw.rstrip("\n")
        header = DIFF_HEADER.match(line)
        if header:
            current = unquote(header.group(1))
            in_header = True
            if NAME_PATTERN.search(current) and not NAME_ALLOWED.search(current):
                hits.add(current)
            continue
        if line.startswith("@@"):
            in_header = False
            continue
        if in_header and line.startswith("+++ "):
            target = unquote(line[len("+++ "):])
            if target.startswith("b/"):
                current = target[len("b/"):]
            continue
        if line.startswith("+") and any(p.search(line) for p in CONTENT_PATTERNS):
            hits.add(current or "?")
    return sorted(hits)


def main() -> int:
    """CLI entry point: patch on stdin, hit paths on stdout."""
    stdin = open(sys.stdin.fileno(), encoding="utf-8", errors="replace", closefd=False)
    hits = scan(stdin)
    for path in hits:
        print(path)
    return HITS_EXIT if hits else 0


if __name__ == "__main__":
    sys.exit(main())
