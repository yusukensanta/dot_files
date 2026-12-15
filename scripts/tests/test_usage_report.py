#!/usr/bin/env python3
"""Tests for claude/scripts/usage_report.py, on fixture transcripts."""

from __future__ import annotations

import sys

if sys.version_info < (3, 14):
    sys.exit(f"the usage_report tests need Python 3.14 or newer, not {sys.version.split()[0]}; "
             "run it with claude/scripts/pyrun")

import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / "claude" / "scripts" / "usage_report.py"
_spec = importlib.util.spec_from_file_location("usage_report", SCRIPT)
usage_report = importlib.util.module_from_spec(_spec)
sys.modules["usage_report"] = usage_report
_spec.loader.exec_module(usage_report)

NOW = dt.datetime.now(dt.UTC)
RECENT = (NOW - dt.timedelta(hours=1)).isoformat()
OLD = (NOW - dt.timedelta(days=30)).isoformat()
USAGE = {"input_tokens": 10, "cache_creation_input_tokens": 0,
         "cache_read_input_tokens": 0, "output_tokens": 1}


def assistant(msg_id, blocks, ts=RECENT):
    return {"type": "assistant", "timestamp": ts,
            "message": {"id": msg_id, "usage": USAGE, "content": blocks}}


def tool(name, inp):
    return {"type": "tool_use", "name": name, "input": inp}


def user(text, ts=RECENT):
    return {"type": "user", "timestamp": ts, "message": {"content": text}}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.claude = self.tmp / "claude"
        (self.claude / "projects" / "proj").mkdir(parents=True)
        self.sources = {"LOCAL": {"claude_dir": str(self.claude),
                                  "projects": str(self.claude / "projects"),
                                  "config": str(self.tmp / "claude.json")}}

    def transcript(self, records, name="s.jsonl"):
        path = self.claude / "projects" / "proj" / name
        path.write_text("\n".join(json.dumps(r) for r in records) + "\nnot json\n")
        return path

    def skill(self, name, plugin=None):
        if plugin:
            d = self.claude / "plugins" / "cache" / "market" / plugin / "1.0.0" / "skills" / name
        else:
            d = self.claude / "skills" / name
        d.mkdir(parents=True)
        (d / "SKILL.md").write_text("---\nname: x\n---\n")

    def scan(self, known=None):
        return usage_report.scan(NOW - dt.timedelta(days=7), self.sources, known)


class CountingTest(Base):
    def test_skill_tool_repl_script_and_slash_command_all_count(self):
        self.transcript([
            assistant("a", [tool("Skill", {"skill": "direct"})]),
            assistant("b", [tool("REPL", {"code": 'await tools.Skill({skill: "in-repl"}); '
                                                  "tools.Skill({ 'skill': 'quoted' })"})]),
            user("<command-name>/typed</command-name>\n<command-args></command-args>"),
            user([{"type": "text", "text": "<command-name>/in-list</command-name>"}]),
        ])
        _, _, _, skills = self.scan()
        self.assertEqual(skills, {("LOCAL", n): 1 for n in
                                  ("direct", "in-repl", "quoted", "typed", "in-list")})

    def test_slash_commands_count_only_for_known_skills(self):
        self.transcript([user("<command-name>/clear</command-name>"),
                         user("<command-name>/mine</command-name>")])
        _, _, _, skills = self.scan({"LOCAL": {"mine"}})
        self.assertEqual(dict(skills), {("LOCAL", "mine"): 1})

    def test_mcp_calls_count_directly_and_from_repl(self):
        self.transcript([
            assistant("a", [tool("mcp__notion__search", {})]),
            assistant("b", [tool("REPL", {"code": 'await tools["mcp__local-llm__ask"]({})'})]),
        ])
        _, _, mcp, _ = self.scan()
        self.assertEqual(dict(mcp), {("LOCAL", "notion"): 1, ("LOCAL", "local-llm"): 1})

    def test_old_records_duplicate_ids_and_repeated_reads(self):
        read = tool("Read", {"file_path": "/f"})
        self.transcript([
            assistant("a", [read]), assistant("a", [read]), assistant("b", [read]),
            assistant("c", [read]), assistant("d", [tool("Read", {"file_path": "/f", "offset": 3})]),
            assistant("old", [tool("Skill", {"skill": "old"})], ts=OLD),
            user("<command-name>/old</command-name>", ts=OLD),
        ])
        sess, reads, _, skills = self.scan()
        self.assertEqual(sess[0]["calls"], 4)  # a, b, c, d: the repeat of a and the old one are not
        self.assertEqual(dict(reads), {("LOCAL", "/f"): 3})  # 4 full reads, 3 of them extra
        self.assertEqual(skills, {})

    def test_subagent_transcripts_are_marked(self):
        sub = self.claude / "projects" / "proj" / "x" / "subagents"
        sub.mkdir(parents=True)
        (sub / "agent.jsonl").write_text(json.dumps(assistant("a", [])) + "\n")
        sess, *_ = self.scan()
        self.assertEqual([s["sub"] for s in sess], [True])

    def test_stale_files_are_skipped(self):
        path = self.transcript([assistant("a", [])])
        old = (NOW - dt.timedelta(days=30)).timestamp()
        os.utime(path, (old, old))
        sess, *_ = self.scan()
        self.assertEqual(sess, [])


class ConfiguredTest(Base):
    def test_user_and_plugin_skills(self):
        self.skill("mine")
        self.skill("tool", plugin="plug")
        self.assertEqual(usage_report.configured_skills(self.sources), {"LOCAL": {"mine", "plug:tool"}})

    def test_mcp_servers_from_config_and_unreadable_config(self):
        self.assertEqual(usage_report.configured_mcp(self.sources), {"LOCAL": []})
        (self.tmp / "claude.json").write_text(json.dumps({"mcpServers": {"notion": {}}}))
        self.assertEqual(usage_report.configured_mcp(self.sources), {"LOCAL": ["notion"]})


class MainTest(Base):
    def run_main(self, *argv):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            usage_report.main(list(argv), self.sources)
        return buf.getvalue()

    def test_report_lists_every_used_skill_and_the_unused_installed_ones(self):
        for name in ("used", "idle", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8"):
            self.skill(name)
        self.transcript([assistant(str(i), [tool("Skill", {"skill": n})])
                         for i, n in enumerate(["used", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8"])])
        out = self.run_main("--days", "7")
        self.assertIn("- LOCAL s8: 1", out)  # more than 8 skills: none cut off
        self.assertIn("## Installed skills with no use this period\n- LOCAL: idle\n", out)

    def test_out_creates_its_directory(self):
        self.transcript([assistant("a", [])])
        target = self.tmp / "reports" / "nested" / "w.md"
        out = self.run_main("--out", str(target))
        self.assertEqual(target.read_text(), out.removesuffix("\n"))

    def test_empty_period(self):
        out = self.run_main()
        self.assertIn("Sessions/files: 0", out)
        self.assertIn("## Skill use (Skill calls, REPL tools.Skill and /commands)\n- none", out)


class LoadSourcesTest(unittest.TestCase):
    def test_default_and_config_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "c.json"
            with mock.patch.object(usage_report, "CONFIG_PATH", str(cfg)):
                self.assertEqual(list(usage_report.load_sources()), ["LOCAL"])
                cfg.write_text(json.dumps({"sources": {"W": {"claude_dir": tmp}}}))
                src = usage_report.load_sources()
        self.assertEqual(src["W"]["projects"], os.path.join(tmp, "projects"))


if __name__ == "__main__":
    unittest.main()
