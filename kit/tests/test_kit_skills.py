"""Behaviour tests for kit skills: yt-transcript fallback, reminders path, descriptions."""
import importlib.util
import json
import os
import re
import stat
import sys
import subprocess
import tempfile
import unittest
import unittest.mock
from importlib.machinery import SourceFileLoader
from pathlib import Path
from types import ModuleType

SKILLS = Path(__file__).resolve().parents[1] / "skills"
YT = SKILLS / "media" / "youtube-transcript" / "scripts" / "yt-transcript.sh"
REMINDERS = SKILLS / "system" / "quick-reminders" / "scripts" / "reminders.sh"
SITE_LOGIN = SKILLS / "office" / "site-login" / "site-login"
FINANCE = SKILLS / "office" / "finance" / "finance-table"
GROQ = SKILLS / "media" / "groq-voice" / "scripts" / "transcribe.sh"
SECRET = "sk-test-SECRET-123"

# skill -> skills its "Not for ... use X" lines must point to.
DISAMBIGUATION = {
    "groq-voice": ["youtube-transcript"],
    "youtube-transcript": ["groq-voice"],
    "markdown-new": ["crawl4ai", "agent-browser"],
    "crawl4ai": ["agent-browser"],
    "agent-browser": ["markdown-new", "crawl4ai", "site-login"],
    "site-login": ["agent-browser"],
    "perplexity-research": ["last30days"],
    "last30days": ["perplexity-research"],
    "learnings": ["agent-introspection"],
    "agent-introspection": ["learnings"],
    "skill-creator": ["skill-finder"],
    "skill-finder": ["skill-creator"],
    "finance": ["gws"],
}


def write_exe(path: Path, body: str) -> None:
    path.write_text("#!/usr/bin/env bash\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class YtTranscriptTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = Path(self.tmp.name) / "bin"
        self.bin.mkdir()
        self.argv_log = Path(self.tmp.name) / "curl.argv"
        # yt-dlp always fails (no subtitles written); curl logs argv and serves JSON.
        write_exe(self.bin / "yt-dlp", "exit 1\n")
        write_exe(
            self.bin / "curl",
            f'printf "%s\\n" "$@" > "{self.argv_log}"\n'
            'while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done\n'
            'printf \'{"transcript": "hello from api"}\' > "$out"\n',
        )

    def run_script(self, key: str | None) -> subprocess.CompletedProcess:
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": self.tmp.name}
        if key:
            env["TRANSCRIPT_API_KEY"] = key
        return subprocess.run(
            ["bash", str(YT), "https://youtu.be/abc", "en"],
            env=env, capture_output=True, text=True, timeout=30,
        )

    def test_api_fallback_used_and_key_not_in_argv(self) -> None:
        res = self.run_script(SECRET)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("hello from api", res.stdout)
        argv = self.argv_log.read_text()
        self.assertNotIn(SECRET, argv)
        self.assertIn("transcriptapi.com/api/v2/youtube/transcript", argv)
        self.assertIn("video_url=https://youtu.be/abc", argv)
        self.assertNotIn(SECRET, res.stdout + res.stderr)

    def test_no_key_gives_clear_error(self) -> None:
        res = self.run_script(None)
        self.assertEqual(res.returncode, 1)
        self.assertIn("no subtitles", res.stderr)
        self.assertIn("TRANSCRIPT_API_KEY", res.stderr)
        self.assertFalse(self.argv_log.exists())

    def test_api_failure_exits_nonzero(self) -> None:
        write_exe(self.bin / "curl", "exit 22\n")
        res = self.run_script(SECRET)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("transcriptapi request failed", res.stderr)
        self.assertNotIn(SECRET, res.stdout + res.stderr)


class GroqVoiceTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.argv_log = root / "curl.argv"
        self.hdr_copy = root / "curl.hdr"
        # curl logs argv, keeps a copy of the header file it was given, prints a transcript.
        write_exe(
            self.bin / "curl",
            f'printf "%s\\n" "$@" > "{self.argv_log}"\n'
            'while [ $# -gt 0 ]; do case "$1" in -H) case "$2" in @*) '
            f'cat "${{2#@}}" > "{self.hdr_copy}" ;; esac ;; esac; shift; done\n'
            'echo "привет, это тест"\n',
        )
        self.audio = root / "file_12.oga"
        self.audio.write_bytes(b"OggS fake")

    def run_script(self, key: str | None, **extra: str) -> subprocess.CompletedProcess:
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": self.tmp.name, **extra}
        if key:
            env["GROQ_API_KEY"] = key
        return subprocess.run(
            ["bash", str(GROQ), str(self.audio)],
            env=env, capture_output=True, text=True, timeout=30,
        )

    def test_telegram_oga_is_sent_as_ogg_in_russian(self) -> None:
        res = self.run_script(SECRET)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("привет, это тест", res.stdout)
        argv = self.argv_log.read_text()
        self.assertRegex(argv, r"(?m)^file=@/\S+/audio\.ogg$")
        self.assertIn("--form-string\nlanguage=ru\n", argv)
        self.assertIn("--form-string\nmodel=whisper-large-v3-turbo\n", argv)
        self.assertNotIn(SECRET, argv)
        self.assertIn(SECRET, self.hdr_copy.read_text())
        self.assertNotIn(SECRET, res.stdout + res.stderr)

    def test_language_auto_lets_whisper_detect(self) -> None:
        res = self.run_script(SECRET, GROQ_VOICE_LANG="auto")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("language=", self.argv_log.read_text())

    def test_language_override(self) -> None:
        res = self.run_script(SECRET, GROQ_VOICE_LANG="en")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("language=en", self.argv_log.read_text())

    def test_odd_file_name_never_reaches_form_syntax(self) -> None:
        odd = Path(self.tmp.name) / "-a,b;type=x.OGA"
        odd.write_bytes(b"OggS fake")
        self.audio = odd
        res = self.run_script(SECRET)
        self.assertEqual(res.returncode, 0, res.stderr)
        argv = self.argv_log.read_text()
        self.assertRegex(argv, r"(?m)^file=@/\S+/audio\.ogg$")
        self.assertNotIn("a,b", argv)

    def test_no_key_points_to_agent_keys(self) -> None:
        res = self.run_script(None)
        self.assertEqual(res.returncode, 1)
        self.assertIn("agent-keys add groq", res.stderr)
        self.assertFalse(self.argv_log.exists())

    def test_api_failure_exits_nonzero_without_key(self) -> None:
        write_exe(self.bin / "curl", "exit 22\n")
        res = self.run_script(SECRET)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Groq request failed", res.stderr)
        self.assertNotIn(SECRET, res.stdout + res.stderr)


class RemindersPathTest(unittest.TestCase):
    def run_reminders(self, env_extra: dict, cwd: str) -> subprocess.CompletedProcess:
        env = {"PATH": "/usr/bin:/bin", "HOME": cwd, **env_extra}
        return subprocess.run(
            ["bash", str(REMINDERS), "add", "call dentist"],
            env=env, cwd=cwd, capture_output=True, text=True, timeout=30,
        )

    def test_store_under_agent_ws_core(self) -> None:
        with tempfile.TemporaryDirectory() as ws:
            res = self.run_reminders({"AGENT_WS": ws}, ws)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("call dentist", (Path(ws) / "core" / "reminders.md").read_text())

    def test_reminders_file_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as ws:
            target = Path(ws) / "custom.md"
            self.run_reminders({"AGENT_WS": ws, "REMINDERS_FILE": str(target)}, ws)
            self.assertIn("call dentist", target.read_text())
            self.assertFalse((Path(ws) / "core").exists())

    def test_without_agent_ws_falls_back_to_project_dir(self) -> None:
        with tempfile.TemporaryDirectory() as ws:
            res = self.run_reminders({"CLAUDE_PROJECT_DIR": ws}, ws)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertTrue((Path(ws) / ".claude" / "core" / "reminders.md").exists())


class DescriptionTest(unittest.TestCase):
    @staticmethod
    def description(skill: str) -> str:
        path = next(SKILLS.glob(f"*/{skill}/SKILL.md"))
        front = path.read_text().split("---")[1]
        match = re.search(r"^description:\s*(.*?)(?=^\S|\Z)", front, re.S | re.M)
        assert match, skill
        return " ".join(match.group(1).replace(">", "", 1).split())

    def test_every_disambiguation_line_points_to_its_target(self) -> None:
        for skill, targets in DISAMBIGUATION.items():
            desc = self.description(skill)
            for target in targets:
                pattern = (rf"not for [^.]*?(use|используй) (?:\w+ (?:or|/) )?{re.escape(target)}\b"
                           rf"|не для [^.]*?(use|используй) (?:\w+ (?:or|/) )?{re.escape(target)}\b")
                self.assertRegex(desc, re.compile(pattern, re.I), f"{skill} -> {target}")

    def test_learnings_description_is_fully_russian_in_disambiguation(self) -> None:
        desc = self.description("learnings")
        self.assertNotIn("Not for", desc)
        self.assertIn("Не для", desc)


class SiteLoginTest(unittest.TestCase):
    """site-login wraps agent-browser with a per-site profile and a desktop User-Agent."""

    COOKIES = (
        '{"success": true, "data": {"cookies": ['
        '{"domain": ".trip.com", "name": "cticket", "value": "SECRET-VALUE", "expires": 1799625600, "session": false},'
        '{"domain": ".trip.com", "name": "tmp", "value": "x", "expires": 1700000000, "session": false},'
        '{"domain": "www.trip.com", "name": "s", "value": "y", "expires": -1, "session": true}'
        ']}}'
    )

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.argv_log = root / "ab.argv"
        self.profiles = root / ".local" / "share" / "agent-browser" / "profiles"
        self.browsers = root / ".agent-browser" / "browsers"
        for version in ("155.0.1.2", "158.0.8200.1", "99.0.0.0"):
            (self.browsers / f"chrome-{version}").mkdir(parents=True)
        write_exe(
            self.bin / "agent-browser",
            f'printf "%s\\n" "$@" > "{self.argv_log}"\n'
            f'case " $* " in *" cookies "*) echo \'{self.COOKIES}\' ;; esac\n',
        )

    def run_tool(self, *args: str) -> subprocess.CompletedProcess:
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin", "HOME": self.tmp.name,
            "SITE_LOGIN_PROFILES": "/", "XDG_DATA_HOME": "/",  # ignored: root stays under HOME
        }
        return subprocess.run(["bash", str(SITE_LOGIN), *args], env=env,
                              capture_output=True, text=True, timeout=30)

    def argv(self) -> list[str]:
        return self.argv_log.read_text().splitlines()

    def test_run_uses_site_profile_session_and_desktop_ua(self) -> None:
        res = self.run_tool("run", "tripcom", "open", "https://www.trip.com/")
        self.assertEqual(res.returncode, 0, res.stderr)
        argv = self.argv()
        profile = self.profiles / "tripcom"
        self.assertEqual(argv[argv.index("--session") + 1], "site-tripcom")
        self.assertEqual(argv[argv.index("--profile") + 1], str(profile))
        ua = argv[argv.index("--user-agent") + 1]
        self.assertIn("Chrome/158.0.0.0", ua)
        self.assertNotIn("Headless", ua)
        self.assertEqual(argv[-2:], ["open", "https://www.trip.com/"])
        self.assertEqual(stat.S_IMODE(profile.stat().st_mode), 0o700)

    def test_fallback_chrome_major_without_downloaded_chrome(self) -> None:
        for d in self.browsers.iterdir():
            d.rmdir()
        res = self.run_tool("run", "x", "snapshot")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertRegex(" ".join(self.argv()), r"Chrome/\d+\.0\.0\.0")

    def test_rejects_unsafe_site_names(self) -> None:
        for name in ("../etc", "Trip", "a b", ""):
            res = self.run_tool("run", name, "open", "x")
            self.assertNotEqual(res.returncode, 0, name)
        self.assertFalse(self.argv_log.exists())
        self.assertFalse(self.profiles.exists())

    def test_run_without_command_fails(self) -> None:
        self.assertNotEqual(self.run_tool("run", "tripcom").returncode, 0)

    def test_expiry_lists_login_cookies_without_values(self) -> None:
        (self.profiles / "tripcom").mkdir(parents=True)
        res = self.run_tool("expiry", "tripcom")
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = res.stdout.strip().splitlines()
        self.assertIn("login-like cookies", lines[0])
        self.assertEqual(lines[1].split(), ["2027-01-11", "trip.com", "cticket"])
        self.assertEqual(len(lines), 2)  # "tmp" is not a login cookie, "s" is a session one
        self.assertNotIn("SECRET-VALUE", res.stdout + res.stderr)

    def test_expiry_falls_back_to_all_cookies(self) -> None:
        self.COOKIES = self.COOKIES.replace("cticket", "prefs")
        self.setUp()
        (self.profiles / "tripcom").mkdir(parents=True)
        res = self.run_tool("expiry", "tripcom")
        self.assertIn("no cookie looks like a login", res.stdout)
        self.assertIn("2027-01-11", res.stdout)

    def test_expiry_needs_a_profile(self) -> None:
        res = self.run_tool("expiry", "nosite")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("log in first", res.stderr)

    def test_list_and_forget(self) -> None:
        for site in ("tripcom", "ozon"):
            (self.profiles / site).mkdir(parents=True)
        self.assertEqual(self.run_tool("list").stdout.split(), ["ozon", "tripcom"])
        res = self.run_tool("forget", "ozon")
        self.assertNotEqual(res.returncode, 0)
        self.assertTrue((self.profiles / "ozon").exists())
        res = self.run_tool("forget", "ozon", "--yes")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse((self.profiles / "ozon").exists())
        self.assertTrue((self.profiles / "tripcom").exists())
        self.assertIn("close", self.argv())

    def test_refuses_symlinked_profile(self) -> None:
        outside = Path(self.tmp.name) / "workspace"
        outside.mkdir()
        self.profiles.mkdir(parents=True)
        (self.profiles / "evil").symlink_to(outside)
        self.assertNotEqual(self.run_tool("run", "evil", "open", "x").returncode, 0)
        self.assertNotEqual(self.run_tool("forget", "evil", "--yes").returncode, 0)
        self.assertTrue(outside.exists())
        self.assertFalse(self.argv_log.exists())

    def test_forget_keeps_profile_when_browser_does_not_close(self) -> None:
        (self.profiles / "ozon").mkdir(parents=True)
        write_exe(self.bin / "agent-browser", "exit 1\n")
        res = self.run_tool("forget", "ozon", "--yes")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("profile kept", res.stderr)
        self.assertTrue((self.profiles / "ozon").exists())

    def test_list_without_profiles_is_empty(self) -> None:
        res = self.run_tool("list")
        self.assertEqual((res.returncode, res.stdout), (0, ""))


def load_finance() -> ModuleType:
    """Import finance-table (no .py suffix) as a module."""
    loader = SourceFileLoader("finance_table", str(FINANCE))
    spec = importlib.util.spec_from_loader("finance_table", loader)
    assert spec
    module = importlib.util.module_from_spec(spec)
    sys.modules["finance_table"] = module  # dataclasses look the module up here
    loader.exec_module(module)
    return module


class FinanceTableTest(unittest.TestCase):
    """finance-table: offline layout, ledger formulas, row validation, statement matching."""

    ft = load_finance()
    good = {"Дата": "2026-12-05", "Тип": "Расходы", "Категория": "Такси", "Сумма": 1200,
            "Счет": "Основная карта", "Откуда": "чат"}

    def test_layout_only_runs_offline(self) -> None:
        res = subprocess.run([str(FINANCE), "create", "--layout-only"],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(res.returncode, 0, res.stderr)
        tabs = json.loads(res.stdout)["tabs"]
        self.assertEqual(tabs[:2], ["Как пользоваться", "Итоги года"])
        self.assertEqual(tabs[2:14], self.ft.MONTHS)
        self.assertEqual(tabs[14:], ["Операции", "Категории", "Балансы", "Подписки",
                                     "Настройки"])

    def test_ledger_refs_are_whole_columns(self) -> None:
        # Bounded refs like 'Операции'!$D$5:$D shift when rows are inserted.
        bounded = re.compile(r"'Операции'!\$?[A-K]\$?\d")
        whole = re.compile(r"'Операции'!\$[A-K]:\$[A-K]")
        cells = [str(c) for t in self.ft.build_layout("RUB", 2026)
                 for rows in t.values.values() for row in rows for c in row]
        self.assertEqual([c for c in cells if bounded.search(c)], [])
        self.assertTrue(any(whole.search(c) for c in cells))

    def test_validate_row_orders_columns(self) -> None:
        row = self.ft.validate_row({**self.good, "Подкатегория": "до работы"})
        self.assertEqual(len(row), 11)
        # The date goes out as a Sheets serial so the row can be written RAW.
        self.assertEqual(row[:4], [46361, "Расходы", "Такси", 1200])
        self.assertEqual(row[5], "до работы")

    def test_validate_row_rejects_bad_input(self) -> None:
        bad = [
            {**self.good, "Сумма": "1200"},
            {**self.good, "Сумма": -5},
            {**self.good, "Сумма": float("nan")},
            {**self.good, "Тип": "Трата"},
            {**self.good, "Откуда": "банк"},
            {**self.good, "Дата": "05.12.2026"},
            {**self.good, "Дата": "20261205"},
            {**self.good, "Сумма ": 1},
            {**self.good, "Категория": "Такси*"},
            {k: v for k, v in self.good.items() if k != "Счет"},
            {**self.good, "Исходная сумма": 15, "Валюта": "USD", "Курс": 80},
            {**self.good, "Исходная сумма": 15, "Валюта": "USD"},
            {**self.good, "Валюта": "USD"},
            ["not", "an", "object"],
        ]
        for row in bad:
            with self.assertRaises(ValueError, msg=row):
                self.ft.validate_row(row)

    def test_validate_row_checks_category_against_its_kind(self) -> None:
        cats = {"Расходы": {"Такси"}, "Поступления": {"Зарплата"}}
        self.ft.validate_row(self.good, cats)
        with self.assertRaises(ValueError):
            self.ft.validate_row({**self.good, "Категория": "Такcи"}, cats)
        with self.assertRaises(ValueError):
            self.ft.validate_row({**self.good, "Тип": "Поступления"}, cats)

    def test_validate_row_accepts_consistent_rate(self) -> None:
        row = {**self.good, "Исходная сумма": 15, "Валюта": "USD", "Курс": 0.0125}
        self.assertEqual(self.ft.validate_row(row)[6:9], [15, "USD", 0.0125])

    def test_records_convert_serial_dates_and_skip_blank_rows(self) -> None:
        values = [[46361, "Расходы", "Такси", 1200], [], ["", "", ""]]
        recs = self.ft.to_records(values)
        self.assertEqual(len(recs), 1)
        self.assertEqual((recs[0]["row"], recs[0]["Дата"]), (5, "2026-12-05"))

    def test_match_by_account_amount_and_two_days(self) -> None:
        import datetime as dt
        base = {"Тип": "Расходы", "Откуда": "чат", "Счет": "Основная карта"}
        recs = [
            {**base, "row": 5, "Дата": "2026-12-03", "Сумма": 1200},
            {**base, "row": 6, "Дата": "2026-12-01", "Сумма": 1200},
            {**base, "row": 7, "Дата": "2026-12-05", "Сумма": 1200, "Счет": "Наличные"},
            {**base, "row": 8, "Дата": "2026-12-06", "Сумма": 960, "Исходная сумма": 1200,
             "Счет": "основная карта"},
            {**base, "row": 9, "Дата": "2026-12-05", "Сумма": 1200, "Откуда": "чат+выписка"},
            {**base, "row": 10, "Дата": "2026-12-05", "Сумма": 1200, "Тип": "Поступления"},
            {**base, "row": 11, "Дата": "2026-12-05", "Сумма": 1225},
            {**base, "row": 12, "Дата": "2026-12-05", "Сумма": 1300},
        ]
        day = dt.date(2026, 12, 5)
        found = self.ft.match_rows(recs, day, -1200, "Основная карта", direction="out")
        self.assertEqual([r["row"] for r in found], [5, 8, 11])
        found = self.ft.match_rows(recs, day, 1200, "Основная карта", direction="in")
        self.assertEqual([r["row"] for r in found], [10])

    def test_append_writes_raw_below_last_row_not_into_a_gap(self) -> None:
        import argparse
        import io
        api = unittest.mock.MagicMock()
        api.values().update().execute.return_value = {"updatedRange": "x"}
        api.get().execute.return_value = {"sheets": []}
        ledger = [{"row": 5}, {"row": 7}]   # row 6 was cleared by hand
        cats = {"Расходы": {"Такси"}}
        with unittest.mock.patch.multiple(
                self.ft, ledger_api=lambda a: api, spreadsheet_id=lambda a: "sid",
                read_ledger=lambda a: ledger, read_categories=lambda a, s: cats), \
                unittest.mock.patch("sys.stdin", io.StringIO(json.dumps([self.good] * 2))):
            self.ft.append(argparse.Namespace())
        kwargs = api.values().update.call_args.kwargs
        self.assertEqual(kwargs["valueInputOption"], "RAW")
        self.assertEqual(kwargs["range"], "'Операции'!A8:K9")
        self.assertEqual(kwargs["body"]["values"][0][0], 46361)

    def test_summary_fact_counts_every_category(self) -> None:
        # The headline fact per Тип must not depend on the category list, so an
        # entry under a renamed category still reaches the balance.
        month = next(t for t in self.ft.build_layout("RUB", 2026) if t.title == "Декабрь")
        facts = [str(c) for rows in month.values.values() for row in rows for c in row
                 if "SUMIFS" in str(c) and "'Операции'!$C:$C" not in str(c)]
        self.assertGreaterEqual(len(facts), len(self.ft.KINDS))

    def test_balance_lookup_is_array_and_by_latest_date(self) -> None:
        # LOOKUP(2,1/cond) only sees an array inside ARRAYFORMULA in Sheets.
        tab = next(t for t in self.ft.build_layout("RUB", 2026) if t.title == "Балансы")
        cells = [str(c) for rows in tab.values.values() for row in rows for c in row
                 if "LOOKUP(2" in str(c)]
        self.assertTrue(cells)
        for cell in cells:
            self.assertTrue(cell.startswith("=ARRAYFORMULA("), cell)
            self.assertIn("MAXIFS(", cell)

    def test_config_path_follows_agent_ws(self) -> None:
        env = {k: v for k, v in os.environ.items() if k != "FINANCE_CONFIG"}
        with unittest.mock.patch.dict(os.environ, {**env, "AGENT_WS": "/ws"}, clear=True):
            self.assertEqual(self.ft.config_path(), Path("/ws/core/finance.json"))


if __name__ == "__main__":
    unittest.main()
