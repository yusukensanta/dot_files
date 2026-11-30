#!/usr/bin/env python3
"""Tests for claude/hooks/git_guard.py, against real git repos in a temp HOME."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / "claude" / "hooks" / "git_guard.py"
_spec = importlib.util.spec_from_file_location("git_guard", SCRIPT)
git_guard = importlib.util.module_from_spec(_spec)
sys.modules["git_guard"] = git_guard
_spec.loader.exec_module(git_guard)

WORK_URL = "https://github.com/acme/app.git"
MY_URL = "https://github.com/me/app.git"
MINE = frozenset({"github.com/me"})

DEFAULT_PUSHES = (
    "git push",
    "git push origin main",
    "git push origin HEAD",
    "git push origin HEAD:refs/heads/main",
    "git push -f origin main",
    "git push origin +main",
    "git push --all",
    "git push --mirror",
    "git push origin :main",
    "git push --delete origin main",
)


class GuardCase(unittest.TestCase):
    """A repo on main whose origin belongs to someone else."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env.update(
            HOME=str(self.tmp),
            GIT_CONFIG_GLOBAL=str(self.tmp / "gitconfig"),
            GIT_CONFIG_NOSYSTEM="1",
        )
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        (self.tmp / "gitconfig").write_text(
            "[user]\n\tname = t\n\temail = t@example.invalid\n"
        )
        self.repo = self.tmp / "app"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.git("commit", "-q", "--allow-empty", "-m", "init")
        self.git("remote", "add", "origin", WORK_URL)
        self.set_remote_head("main")

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True)

    def set_remote_head(self, branch):
        self.git("update-ref", f"refs/remotes/origin/{branch}", "HEAD")
        self.git("symbolic-ref", "refs/remotes/origin/HEAD", f"refs/remotes/origin/{branch}")

    def set_url(self, url):
        self.git("remote", "set-url", "origin", url)

    def feature(self, name="feat/x"):
        self.git("switch", "-q", "-c", name)

    def decide(self, command, accounts=frozenset(), cwd=None):
        verdict = git_guard.evaluate(command, str(cwd or self.repo), accounts)
        return None if verdict is None else verdict.decision

    def assert_all(self, expected, commands, **kwargs):
        for command in commands:
            with self.subTest(command=command):
                self.assertEqual(self.decide(command, **kwargs), expected)


class PushRules(GuardCase):
    def test_work_default_push_is_denied(self):
        self.assert_all("deny", DEFAULT_PUSHES)

    def test_personal_default_push_asks(self):
        self.set_url(MY_URL)
        self.assert_all("ask", DEFAULT_PUSHES, accounts=MINE)

    def test_remote_url_forms(self):
        for url in ("git@github.com:me/app.git", "ssh://git@github.com/me/app.git",
                    "https://github.com/Me/app"):
            self.set_url(url)
            self.assert_all("ask", ["git push origin main"], accounts=MINE)
        for url in ("git@github-work:me/app.git", "/tmp/bare.git", "git@github.com:acme/app.git"):
            self.set_url(url)
            self.assert_all("deny", ["git push origin main"], accounts=MINE)

    def test_any_foreign_push_url_makes_it_work(self):
        self.set_url(MY_URL)
        self.git("remote", "set-url", "--add", "--push", "origin", MY_URL)
        self.git("remote", "set-url", "--add", "--push", "origin", WORK_URL)
        self.assert_all("deny", ["git push origin main"], accounts=MINE)

    def test_url_given_instead_of_a_remote_name(self):
        self.assert_all("deny", [f"git push {WORK_URL} main"])
        self.assert_all("ask", [f"git push {MY_URL} main"], accounts=MINE)

    def test_feature_branch_push_has_no_opinion(self):
        self.feature()
        self.assert_all(None, [
            "git push", "git push -u origin feat/x", "git push origin HEAD",
            "git push --dry-run origin main", "git push -n origin main",
            "git push -o ci.skip origin feat/x", "git push -u origin feat/x 2>&1 | tail -n 5",
        ])

    def test_risky_feature_pushes_ask(self):
        self.feature()
        self.git("tag", "v1")
        self.assert_all("ask", [
            "git push -f", "git push --force-with-lease", "git push -fu origin feat/x",
            "git push origin +feat/x", "git push origin :feat/x",
            "git push --delete origin feat/x", "git push -d origin feat/x",
            "git push --tags", "git push --follow-tags", "git push origin v1",
            "git push origin tag v1", "git push origin refs/tags/v2",
        ])

    def test_push_default_upstream_follows_the_merge_ref(self):
        self.feature()
        self.git("config", "push.default", "upstream")
        self.git("config", "branch.feat/x.remote", "origin")
        self.git("config", "branch.feat/x.merge", "refs/heads/main")
        self.assert_all("deny", ["git push"])

    def test_push_default_matching_reaches_the_default_branch(self):
        self.feature()
        self.assert_all("deny", ["git -c push.default=matching push"])
        self.git("config", "push.default", "matching")
        self.assert_all("deny", ["git push", "git push origin :"])

    def test_default_branch_other_than_main(self):
        self.set_remote_head("develop")
        self.assert_all("deny", ["git push origin develop", "git push origin main"])

    def test_unset_remote_head_asks_except_for_main(self):
        self.git("symbolic-ref", "-d", "refs/remotes/origin/HEAD")
        self.feature()
        verdict = git_guard.evaluate("git push origin feat/x", str(self.repo), frozenset())
        self.assertEqual(verdict.decision, "ask")
        self.assertIn("set-head origin -a", verdict.reason)
        self.assert_all("deny", ["git push origin main"])

    def test_undeterminable_target_asks(self):
        self.feature()
        self.assert_all("ask", [
            "git push origin $BRANCH", 'git push origin "$(git branch --show-current)"',
            "git push $REMOTE feat/x", "git push nowhere feat/x",
            "cd /nonexistent && git push", "cd $DIR && git push",
            "git --git-dir=x push", "GIT_DIR=x git push", 'git -C "$D" push',
            "git switch -c y && git push -u origin HEAD", "git checkout -b y && git push",
        ])
        self.assert_all("ask", ["git push"], cwd=self.tmp)
        self.git("config", "remote.origin.push", "refs/heads/*:refs/heads/*")
        self.assert_all("ask", ["git push"])

    def test_switching_branch_does_not_hide_an_explicit_target(self):
        self.assert_all(None, ["git switch -c y && git push -u origin y"])
        self.assert_all("ask", ["git switch -c y && git push -u origin HEAD"])

    def test_equivalent_spellings(self):
        repo = self.repo
        self.assert_all("deny", [
            f"git -C {repo} push origin main", f"cd {repo} && git push origin main",
        ], cwd=self.tmp)
        self.assert_all("deny", [
            "VAR=1 git push origin main", "env git push origin main",
            "timeout 60 git push origin main", "sudo -u bob git push origin main",
            "/usr/bin/git push origin main", "bash -c 'git push origin main'",
            'sh -lc "git push origin main"', "eval 'git push origin main'",
            "true; git push origin main", "(git push origin main)",
            "git status\ngit push origin main", "echo a # note\ngit push origin main",
            "git push \\\n  origin main", "git push origin main 2>&1 | tail -n 5",
            "git push origin main >/tmp/log", "if true; then git push origin main; fi",
            'echo "$(git push origin main)"', "bash <<'EOF'\ngit push origin main\nEOF",
            "cat <<'EOF'\ntext\nEOF\ngit push origin main",
        ])

    def test_cd_in_a_subshell_does_not_leak(self):
        self.assert_all("deny", [f"(cd {self.tmp}) && git push origin main",
                                 f"x=$(cd {self.tmp}; pwd); git push origin main"])

    def test_alias_that_pushes(self):
        self.git("config", "alias.p", "push")
        self.git("config", "alias.ship", "!git push origin main")
        self.assert_all("deny", ["git p origin main", "git ship"])

    def test_alias_loop_asks_instead_of_recursing_forever(self):
        self.git("config", "alias.a", "b")
        self.git("config", "alias.b", "a")
        self.assert_all("ask", ["git a"])

    def test_config_option_alias_is_followed(self):
        self.assert_all("deny", ["git -c alias.x=push x origin main"])

    def test_mentions_are_not_commands(self):
        self.assert_all(None, [
            'git commit -m "docs: git push origin main"', "echo git push origin main",
            "cat <<'EOF'\ngit push origin main\nEOF", "git log", "ls",
            "# git push origin main",
            'git commit -m "$(cat <<\'EOF\'\nsay "git push origin main"\ngit push origin main\nEOF\n)"',
        ])

    def test_unparsable_command_asks_only_when_it_mentions_git(self):
        self.assert_all("ask", ['git push origin "main'])
        self.assert_all(None, ['echo "oops'])

    def test_deny_beats_ask_across_a_chain(self):
        self.assert_all("deny", ["git push --tags; git push origin main"])


class Accounts(unittest.TestCase):
    def test_load_accounts(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "git-guard.json"
            self.assertEqual(git_guard.load_accounts(path), frozenset())
            for bad in ("{", "[]", '{"personal_accounts": "me"}', '{"other": 1}'):
                path.write_text(bad)
                self.assertEqual(git_guard.load_accounts(path), frozenset(), bad)
            path.write_text(json.dumps({"personal_accounts": ["GitHub.com/Me/", 3]}))
            self.assertEqual(git_guard.load_accounts(path), MINE)


if __name__ == "__main__":
    unittest.main()
