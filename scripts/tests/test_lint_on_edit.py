#!/usr/bin/env python3
"""Tests for claude/hooks/lint_on_edit.py, with stubbed linters on PATH."""

from __future__ import annotations

import sys

if sys.version_info < (3, 14):
    sys.exit(f"the lint_on_edit tests need Python 3.14 or newer, not {sys.version.split()[0]}; "
             "run it with claude/scripts/pyrun")

import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / "claude" / "hooks" / "lint_on_edit.py"
_spec = importlib.util.spec_from_file_location("lint_on_edit", SCRIPT)
lint_on_edit = importlib.util.module_from_spec(_spec)
sys.modules["lint_on_edit"] = lint_on_edit
_spec.loader.exec_module(lint_on_edit)

# A stub linter: prints its arguments and exits with $STUB_RC (default 0).
STUB = """#!/bin/sh
echo "${0##*/} $*"
exit "${STUB_RC:-0}"
"""


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.home = self.tmp / "home"
        (self.home / ".claude").mkdir(parents=True)

    def config(self, data) -> None:
        text = data if isinstance(data, str) else json.dumps(data)
        (self.home / ".claude" / "lint-on-edit.json").write_text(text)

    def stub(self, *names: str) -> None:
        for name in names:
            p = self.bin / name
            p.write_text(STUB)
            p.chmod(0o755)

    def file(self, rel: str, text: str = "echo hi\n") -> Path:
        p = self.tmp / "work" / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
        return p

    def run_hook(self, payload, env: dict | None = None):
        """Run main() with PAYLOAD on stdin and only the stubs on PATH."""
        text = payload if isinstance(payload, str) else json.dumps(payload)
        out = io.StringIO()
        environ = {"PATH": str(self.bin), "HOME": str(self.home)}
        environ.update(env or {})
        with mock.patch.dict(os.environ, environ, clear=True):
            rc = lint_on_edit.main(io.StringIO(text), out)
        return rc, json.loads(out.getvalue()) if out.getvalue() else None

    def edit(self, path: Path, **env):
        return self.run_hook({"tool_name": "Edit", "tool_input": {"file_path": str(path)}}, env)


class LinterChoice(Base):
    def cmd(self, rel: str, text: str = "echo hi\n"):
        c = lint_on_edit.linter_for(self.file(rel, text))
        return c[0] if c else None

    def test_by_extension_and_name(self):
        cases = {
            "a.sh": "shellcheck",
            "a.bash": "shellcheck",
            "a.zsh": "zsh",
            ".zshrc": "zsh",
            ".config/zsh/.zprofile": "zsh",
            "repo/.github/workflows/ci.yml": "actionlint",
            "repo/.github/workflows/ci.yaml": "actionlint",
            "repo/.github/dependabot.yml": None,
            "repo/workflows/ci.yml": None,
            "notes.md": None,
            "init.lua": None,
        }
        for rel, want in cases.items():
            with self.subTest(rel=rel):
                self.assertEqual(self.cmd(rel), want)

    def test_by_shebang_when_no_extension(self):
        cases = {
            "#!/bin/sh\n": "shellcheck",
            "#!/usr/bin/env bash\n": "shellcheck",
            "#!/usr/bin/env -S bash -e\n": "shellcheck",
            "#!/usr/bin/env FOO=1 dash\n": "shellcheck",
            "#!/usr/bin/env -u FOO bash\n": "shellcheck",
            "#!/usr/bin/env -C /tmp zsh\n": "zsh",
            "#!/usr/bin/env -u\n": None,
            "#! /bin/zsh -f\n": "zsh",
            "#!/usr/bin/env python3\n": None,
            "#!/usr/bin/env\n": None,
            "#!\n": None,
            "echo no shebang\n": None,
        }
        for i, (head, want) in enumerate(cases.items()):
            with self.subTest(head=head):
                self.assertEqual(self.cmd(f"hooks/pre-push-{i}", head + "true\n"), want)

    def test_extension_wins_over_shebang(self):
        self.assertIsNone(self.cmd("tool.py", "#!/bin/sh\n"))

    def test_zsh_shebang_wins_over_sh_extension(self):
        # shellcheck would fail every zsh script with SC1071
        self.assertEqual(self.cmd("a.sh", "#!/bin/zsh\n"), "zsh")
        self.assertEqual(self.cmd("a.bash", "#!/usr/bin/env zsh\n"), "zsh")
        self.assertEqual(self.cmd("a.sh", "#!/bin/bash\n"), "shellcheck")

    def test_shellcheck_uses_compact_output(self):
        c = lint_on_edit.linter_for(self.file("a.sh"))
        self.assertEqual(c[1:3], ["-f", "gcc"])

    def test_shellcheck_keeps_warnings_errors_sc2086_and_unparsed_lines(self):
        out = "\n".join([
            "a.sh:1:1: error: Couldn't parse this [SC1073]",
            "a.sh:2:1: warning: x is unused [SC2034]",
            "a.sh:3:4: note: Double quote to prevent globbing and word splitting. [SC2086]",
            "a.sh:4:1: note: Note that A && B || C is not if-then-else. [SC2015]",
            "a.sh:5:1: style: Use $(...) [SC2006]",
            "mise ERROR No version is set for shim: shellcheck",
        ])
        kept = lint_on_edit.shellcheck_kept(out).splitlines()
        self.assertEqual([k.split("[")[-1] for k in kept],
                         ["SC1073]", "SC2034]", "SC2086]", "mise ERROR No version is set for shim: shellcheck"])

    def test_unreadable_file_has_no_interpreter(self):
        self.assertIsNone(lint_on_edit.interpreter(self.tmp / "missing"))


class HookAnswers(Base):
    def test_clean_file_is_silent(self):
        self.stub("shellcheck")
        self.assertEqual(self.edit(self.file("a.sh")), (0, None))

    def test_problems_block_with_linter_output(self):
        self.stub("shellcheck")
        p = self.file("a.sh")
        rc, out = self.edit(p, STUB_RC="1")
        self.assertEqual(rc, 0)
        self.assertEqual(out["decision"], "block")
        self.assertIn(f"exited 1 on {p}", out["reason"])
        self.assertIn(f"shellcheck -f gcc exited 1 on {p}", out["reason"])
        # the full path of the binary that ran, so a wrong one is visible
        self.assertIn(str(self.bin / "shellcheck"), out["reason"])

    def test_workflow_goes_to_actionlint(self):
        self.stub("actionlint")
        rc, out = self.edit(self.file("r/.github/workflows/ci.yml", "on: push\n"), STUB_RC="1")
        self.assertIn("actionlint -oneline -no-color", out["reason"])

    def test_zsh_file_goes_to_zsh_n(self):
        self.stub("zsh")
        rc, out = self.edit(self.file(".zshrc"), STUB_RC="1")
        self.assertIn("zsh -n", out["reason"])

    def test_missing_linter_is_a_note_not_silence(self):
        rc, out = self.edit(self.file("a.sh"))
        self.assertEqual(rc, 0)
        ctx = out["hookSpecificOutput"]
        self.assertEqual(ctx["hookEventName"], "PostToolUse")
        self.assertIn("shellcheck is not on PATH", ctx["additionalContext"])
        self.assertIn("not linted", ctx["additionalContext"])

    def test_other_files_are_ignored(self):
        self.stub("shellcheck")
        self.assertEqual(self.edit(self.file("README.md")), (0, None))

    def test_deleted_or_directory_path_is_ignored(self):
        self.assertEqual(self.edit(self.tmp / "gone.sh"), (0, None))
        self.assertEqual(self.edit(self.tmp), (0, None))

    def test_relative_path_resolves_against_event_cwd(self):
        self.stub("shellcheck")
        p = self.file("sub/a.sh")
        rc, out = self.run_hook({"cwd": str(p.parent.parent), "tool_input": {"file_path": "sub/a.sh"}},
                                {"STUB_RC": "1"})
        self.assertIn(str(p), out["reason"])

    def test_linter_runs_in_the_file_directory(self):
        # shellcheck finds .shellcheckrc and actionlint the repo from here
        self.stub("shellcheck")
        p = self.file("deep/dir/a.sh")
        with mock.patch.object(lint_on_edit.subprocess, "run", wraps=subprocess.run) as run:
            self.edit(p)
        self.assertEqual(run.call_args.kwargs["cwd"], str(p.parent))

    def test_long_output_is_truncated(self):
        self.stub("shellcheck")
        big = mock.Mock(returncode=1, stdout="x" * (lint_on_edit.MAX_OUTPUT * 2), stderr="")
        with mock.patch.object(lint_on_edit.subprocess, "run", return_value=big):
            rc, out = self.edit(self.file("a.sh"))
        self.assertIn("(output truncated)", out["reason"])
        self.assertLess(len(out["reason"]), lint_on_edit.MAX_OUTPUT + 500)

    def test_non_utf8_output_is_reported(self):
        # a real run decodes bytes; an undecodable one must not crash the hook
        self.stub("shellcheck")
        (self.bin / "shellcheck").write_text("#!/bin/sh\nprintf 'bad \\377 byte\\n'\nexit 1\n")
        rc, out = self.edit(self.file("a.sh"))
        self.assertEqual(rc, 0)
        self.assertIn("bad \ufffd byte", out["reason"])

    def test_failure_without_output_is_a_note(self):
        self.stub("zsh")
        (self.bin / "zsh").write_text("#!/bin/sh\nexit 3\n")
        rc, out = self.edit(self.file("a.zsh"))
        self.assertIn("exited 3", out["hookSpecificOutput"]["additionalContext"])
        self.assertIn("without output", out["hookSpecificOutput"]["additionalContext"])

    def test_shellcheck_with_only_dropped_findings_is_silent(self):
        self.stub("shellcheck")
        (self.bin / "shellcheck").write_text(
            "#!/bin/sh\necho 'a.sh:1:1: note: A && B || C [SC2015]'\nexit 1\n")
        self.assertEqual(self.edit(self.file("a.sh")), (0, None))

    def test_unexpected_error_is_a_note(self):
        with mock.patch.object(lint_on_edit, "lint", side_effect=RuntimeError("boom")):
            rc, out = self.edit(self.file("a.sh"))
        self.assertEqual(rc, 0)
        self.assertIn("boom", out["hookSpecificOutput"]["additionalContext"])

    def test_timeout_is_a_note(self):
        self.stub("shellcheck")
        err = subprocess.TimeoutExpired("shellcheck", lint_on_edit.TIMEOUT)
        with mock.patch.object(lint_on_edit.subprocess, "run", side_effect=err):
            rc, out = self.edit(self.file("a.sh"))
        self.assertIn("timed out", out["hookSpecificOutput"]["additionalContext"])

    def test_os_error_is_a_note(self):
        self.stub("shellcheck")
        with mock.patch.object(lint_on_edit.subprocess, "run", side_effect=OSError("exec format error")):
            rc, out = self.edit(self.file("a.sh"))
        self.assertIn("exec format error", out["hookSpecificOutput"]["additionalContext"])

    def test_older_python_is_a_note(self):
        self.stub("shellcheck")
        with mock.patch.object(lint_on_edit.sys, "version_info", (3, 9, 6)):
            rc, out = self.edit(self.file("a.sh"), STUB_RC="1")
        self.assertEqual(rc, 0)
        self.assertIn("older than 3.14", out["hookSpecificOutput"]["additionalContext"])
        self.assertNotIn("decision", out)

    def test_unreadable_input_fails_without_output(self):
        for payload in ("not json", "{}", '{"tool_input": null}', "[]"):
            with self.subTest(payload=payload):
                with mock.patch("sys.stderr", new=io.StringIO()) as err:
                    self.assertEqual(self.run_hook(payload), (1, None))
                self.assertIn("unreadable hook input", err.getvalue())


class MachineConfig(Base):
    def test_missing_file_means_defaults(self):
        self.assertEqual(lint_on_edit.load_config(self.home / "none.json"), lint_on_edit.Config())

    def test_valid_file(self):
        self.config({"skip": ["actionlint"], "shellcheck_also": ["SC2046"], "timeout": 5})
        c = lint_on_edit.load_config(self.home / ".claude" / "lint-on-edit.json")
        self.assertEqual((c.skip, c.shellcheck_also, c.timeout, c.invalid),
                         (frozenset({"actionlint"}), frozenset({"SC2046"}), 5.0, ""))

    def test_invalid_files_are_refused_with_a_reason(self):
        cases = {
            "{not json": "unreadable",
            "[]": "not a JSON object",
            '{"skp": []}': "unknown keys",
            '{"skip": ["eslint"]}': "skip must list",
            '{"skip": "actionlint"}': "skip must list",
            '{"skip": [["actionlint"]]}': "skip must list",
            '{"skip": [{}]}': "skip must list",
            '{"shellcheck_also": ["2046"]}': "shellcheck_also must list",
            '{"timeout": 0}': "timeout must be",
            '{"timeout": 0.5}': "timeout must be",
            '{"timeout": 51}': "timeout must be",
            '{"timeout": true}': "timeout must be",
            '{"timeout": "5"}': "timeout must be",
        }
        for text, want in cases.items():
            with self.subTest(text=text):
                self.config(text)
                c = lint_on_edit.load_config(self.home / ".claude" / "lint-on-edit.json")
                self.assertIn(want, c.invalid)
                self.assertEqual(c.skip, frozenset())

    def test_skipped_linter_is_silent(self):
        self.stub("actionlint", "shellcheck")
        self.config({"skip": ["actionlint"]})
        wf = self.file("r/.github/workflows/ci.yml", "on: push\n")
        self.assertEqual(self.edit(wf, STUB_RC="1"), (0, None))
        self.assertEqual(self.edit(self.file("a.sh"), STUB_RC="1")[1]["decision"], "block")

    def test_extra_shellcheck_codes_are_kept(self):
        self.stub("shellcheck")
        (self.bin / "shellcheck").write_text(
            "#!/bin/sh\necho 'a.sh:1:1: note: A && B || C [SC2015]'\nexit 1\n")
        p = self.file("a.sh")
        self.assertEqual(self.edit(p), (0, None))
        self.config({"shellcheck_also": ["SC2015"]})
        self.assertIn("SC2015", self.edit(p)[1]["reason"])

    def test_timeout_setting_is_used(self):
        self.stub("shellcheck")
        self.config({"timeout": 7})
        with mock.patch.object(lint_on_edit.subprocess, "run", wraps=subprocess.run) as run:
            self.edit(self.file("a.sh"))
        self.assertEqual(run.call_args.kwargs["timeout"], 7.0)

    def test_invalid_file_warns_and_still_lints(self):
        self.stub("shellcheck")
        self.config('{"skip": ["shellcheck"], "typo": 1}')
        rc, out = self.edit(self.file("a.sh"), STUB_RC="1")
        self.assertEqual(out["decision"], "block")  # defaults: shellcheck not skipped
        self.assertIn("lint-on-edit.json is unknown keys", out["hookSpecificOutput"]["additionalContext"])

    def test_invalid_file_warning_joins_other_notes(self):
        self.config("[]")
        rc, out = self.edit(self.file("a.sh"))  # shellcheck not on PATH
        ctx = out["hookSpecificOutput"]["additionalContext"]
        self.assertIn("not on PATH", ctx)
        self.assertIn("not a JSON object", ctx)

    def test_unexpected_settings_error_still_lints(self):
        self.stub("shellcheck")
        with mock.patch.object(lint_on_edit, "load_config", side_effect=RecursionError("deep")):
            rc, out = self.edit(self.file("a.sh"), STUB_RC="1")
        self.assertEqual(out["decision"], "block")
        self.assertIn("unusable", out["hookSpecificOutput"]["additionalContext"])

    def test_invalid_file_warns_on_a_clean_or_unlinted_file(self):
        self.config("[]")
        rc, out = self.edit(self.file("notes.md"))
        self.assertIn("defaults were used", out["hookSpecificOutput"]["additionalContext"])


@unittest.skipUnless(shutil.which("shellcheck") and shutil.which("zsh"), "needs shellcheck and zsh")
class RealLinters(Base):
    """The real tools, through the script as Claude Code runs it."""

    def hook(self, path: Path):
        proc = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True,
                              input=json.dumps({"tool_input": {"file_path": str(path)}}),
                              env={**os.environ, "HOME": str(self.home)})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout) if proc.stdout.strip() else None

    def test_shellcheck_finds_an_unquoted_variable(self):
        out = self.hook(self.file("bad.sh", '#!/bin/bash\nrm -rf $1/tmp\n'))
        self.assertIn("SC2086", out["reason"])

    def test_shellcheck_other_info_and_style_are_not_reported(self):
        # SC1091 (sourced file not followed) and SC2015 (A && B || C) are info level
        text = '#!/bin/bash\n. ./missing.sh\n[ -n "$1" ] && echo "$1" || echo none\n'
        self.assertIsNone(self.hook(self.file("ok.sh", text)))

    def test_zsh_syntax_error(self):
        self.assertEqual(self.hook(self.file("bad.zsh", "if true; then\n"))["decision"], "block")
        self.assertIsNone(self.hook(self.file("ok.zsh", 'for f in ${(f)x}; do print -r -- $f; done\n')))


if __name__ == "__main__":
    unittest.main()
