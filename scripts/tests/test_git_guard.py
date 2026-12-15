#!/usr/bin/env python3
"""Tests for claude/hooks/git_guard.py, against real git repos in a temp HOME."""

from __future__ import annotations

import sys

if sys.version_info < (3, 14):
    sys.exit(f"the git_guard tests need Python 3.14 or newer, not {sys.version.split()[0]}; "
             "run it with claude/scripts/pyrun")

import importlib.util
import io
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

    def decide(self, command, accounts=frozenset(), cwd=None, **settings):
        config = git_guard.Config(accounts, **settings)
        verdict = git_guard.evaluate(command, str(cwd or self.repo), config)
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
        verdict = git_guard.evaluate("git push origin feat/x", str(self.repo))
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

    def test_other_ways_to_start_a_push(self):
        self.assert_all("deny", [
            "coproc git push origin main",
            "find . -name x -exec git push origin main \\;",
            "git push --mirr origin", "git push --al",
        ])
        self.feature()
        self.assert_all("ask", [
            "echo main | xargs git push origin", "xargs -I{} git push origin {}",
            "git push --forc origin feat/x", "git push --del origin feat/x",
            "git send-pack origin feat/x", "git subtree push --prefix=d origin main",
            "gh repo sync owner/fork --force", "git push --prune origin feat/x",
        ])
        self.assert_all(None, [
            "git subtree split --prefix=d", "gh repo sync", "find . -name git",
            "git push --verbose --no-verify origin feat/x",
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

    def test_substitutions_in_an_unquoted_heredoc_run(self):
        self.assert_all("deny", [
            "cat > notes.md <<EOF\nRun `git push origin main` to deploy\nEOF",
            'git commit -m "$(cat <<EOF\nfix: run `git push origin main`\nEOF\n)"',
            "cat <<-EOF\n\t$(git push origin main)\n\tEOF",
        ])
        self.assert_all(None, [
            "cat <<'EOF'\nRun `git push origin main`\nEOF",
            'cat <<"EOF"\n$(git push origin main)\nEOF',
            "cat <<\\EOF\n`git push origin main`\nEOF",
            "cat <<EOF\nrun \\`git push origin main\\` in $HOME\nEOF",
        ])

    def test_other_commands_that_switch_branch(self):
        self.feature()
        self.assert_all("ask", [
            "git rebase origin/main main && git push", "gh pr checkout 5 && git push",
        ])
        self.assert_all(None, ["git rebase origin/main && git push"])

    def test_protected_branches_count_like_the_default_branch(self):
        self.feature()
        protected = ("develop", "release/*")
        pushes = [
            "git push origin develop", "git push origin release/1.2",
            "git push origin HEAD:develop", "git push origin :release/1",
        ]
        self.assert_all("deny", pushes, protected=protected)
        self.assert_all(None, ["git push origin feat/x", "git push origin developer"],
                        protected=protected)
        self.assert_all(None, pushes[:2])
        self.feature("develop")
        self.assert_all("deny", ["git push"], protected=protected)
        self.set_url(MY_URL)
        self.assert_all("ask", pushes, accounts=MINE, protected=protected)

    def test_unreadable_config_asks_about_every_push(self):
        self.feature()
        verdict = git_guard.evaluate("git push origin feat/x", str(self.repo),
                                     git_guard.Config(unreadable=True))
        self.assertEqual(verdict.decision, "ask")
        # not worded like a command the agent may rephrase and retry
        self.assertIn("git-guard.json is invalid", verdict.reason)
        self.assertNotIn("cannot read", verdict.reason)
        self.assert_all("deny", ["git push origin main"], unreadable=True)
        self.assert_all(None, ["git push -n", "git status"], unreadable=True)

    def test_push_options_that_queue_a_merge_ask(self):
        self.feature()
        self.assert_all("ask", [
            "git push -o merge_request.create -o merge_request.auto_merge origin feat/x",
            "git push --push-option=merge_request.merge_when_pipeline_succeeds origin feat/x",
            "git push -omerge_request.auto_merge origin feat/x",
            "git push --push-o merge_request.auto_merge origin feat/x",
            'git push -o "$OPT" origin feat/x',
            "git -c push.pushOption=merge_request.auto_merge push origin feat/x",
        ])
        self.assert_all(None, [
            "git push -o merge_request.create origin feat/x",
            "git push -o merge_request.auto_merge=false origin feat/x",
            'git push -o ci.variable="A=$B" origin feat/x',
        ])
        self.git("config", "push.pushOption", "merge_request.auto_merge")
        self.assert_all("ask", ["git push origin feat/x"])

    def test_unparsable_command_asks_only_when_it_mentions_git(self):
        self.assert_all("ask", ['git push origin "main'])
        self.assert_all(None, ['echo "oops'])

    def test_deny_beats_ask_across_a_chain(self):
        self.assert_all("deny", ["git push --tags; git push origin main"])


class HiddenDirectories(GuardCase):
    """Ways a command moves git to another repo than the one in front of it.

    The current repo is on a feature branch; `b` inside it is a work repo on main.
    """

    def setUp(self):
        super().setUp()
        self.feature()
        self.other = self.repo / "b"
        self.other.mkdir()
        for args in (("init", "-q", "-b", "main"), ("commit", "-q", "--allow-empty", "-m", "init"),
                     ("remote", "add", "origin", WORK_URL),
                     ("update-ref", "refs/remotes/origin/main", "HEAD"),
                     ("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")):
            subprocess.run(["git", "-C", str(self.other), *args], check=True, capture_output=True)

    def test_wrapper_directory_options_are_followed(self):
        moved = [
            "env -C b git push", "env --chdir=b git push", "env --chdir b git push",
            "env -Cb git push", "env -iC b git push", "env --ch=b git push",
            "env -u X -C b git push",            "sudo -D b git push", "sudo --chdir=b git push", "sudo --chdir b git push",
            "sudo -Db git push", "sudo -u bob -D b git push", "sudo --chd b git push",
            "timeout 5 env -C b git push", "nice env -C b git push",
            "env -C b bash -c 'git push'", "env -C b sudo git push",
            "env -S '-C b git push'", "env --split-string='-C b git push'",
            "env -C b env git push", "nohup env -C b git push &", "env -C b -- git push",
        ]
        self.assert_all("deny", moved)
        # the directory is resolved, not just unknown: from b back to the feature repo
        self.assert_all(None, [f"env -C {self.repo} git push", f"sudo -D {self.repo} git push",
                               "env -C .. git push"], cwd=self.other)

    def test_unknown_wrapper_directory_asks(self):
        self.assert_all("ask", [
            "env -C $D git push", "env -C nowhere git push", 'env --chdir="$D" git push',
            "sudo -i git push", "sudo --login git push", "sudo -R / git push",
            "sudo --chroot=/ git push", "sudo --ch=b git push",
            "find . -execdir git push \\;", "find . -okdir git push \\;",
            "env $X git push", "env -u GIT_DIR git push", "env -S \"$S\" git push",
            "env -$X git push", "builtin popd; git push", "time cd b && git push",
            "time eval cd b; git push",
        ])

    def test_cd_through_a_builtin_moves_the_shell(self):
        self.assert_all("deny", [
            "builtin cd b && git push", "command cd b && git push",
            "builtin pushd b && git push", "command builtin cd b; git push",
            "cd b; git push", "cd b && git push", "pushd b && git push", "(cd b && git push)",
            "eval 'cd b'; git push", "builtin eval cd b; git push", "cd -- b && git push",
        ])
        # an external program named cd cannot move the shell
        self.assert_all(None, ["env cd b; git push", "sudo cd b && git push",
                               "command -v cd && git push", "(cd b); git push",
                               "find . -exec cd b \\;; git push",
                               "/usr/bin/command cd b; git push", "time eval true; git push"])

    def test_git_environment_changes_make_the_repo_unknown(self):
        self.assert_all("ask", [
            "export GIT_DIR=b/.git; git push", "export GIT_WORK_TREE=b GIT_DIR=b/.git && git push",
            "declare -x GIT_DIR=b/.git; git push", "typeset -x GIT_DIR=b/.git; git push",
            "readonly GIT_DIR=b/.git; git push", "export GIT_DIR; git push",
            "GIT_DIR=b/.git; git push", "GIT_DIR=b/.git\ngit push",
            "GIT_WORK_TREE=b GIT_DIR=b/.git; git push",
            "export GIT_COMMON_DIR=b/.git; git push", "export GIT_INDEX_FILE=x; git push",
            "export GIT_CONFIG_PARAMETERS=\"'push.default'='matching'\"; git push",
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=push.default GIT_CONFIG_VALUE_0=matching git push",
            "env GIT_DIR=b/.git git push", "sudo GIT_DIR=b/.git git push",
            "command export GIT_DIR=b/.git; git push", "builtin export GIT_DIR=b/.git; git push",
            "eval 'export GIT_DIR=b/.git'; git push", 'eval "$X"; git push',
            "source ./env.sh; git push", ". ./env.sh && git push",
            'export "$V"=b/.git; git push', "$X GIT_DIR=b/.git; git push",
            "unset GIT_DIR; git push", "set -k; git push GIT_DIR=b/.git",
            "bash -c 'export GIT_DIR=b/.git; git push'",
            'git() { command git -C b "$@"; }; git push',
            'function git { command git -C b "$@"; }; git push',
            "alias git='git -C b'\ngit push",
        ])
        self.assert_all(None, [
            "export GIT_EDITOR=true; git push", "GIT_TERMINAL_PROMPT=0 git push",
            "export FOO=1; git push", "X=1; git push", "git push; export GIT_DIR=b/.git",
            "set -euo pipefail; git push", "GIT_PAGER=cat git log; git push",
            "export GIT_AUTHOR_NAME=x GIT_TRACE=1; git push", '"$DIR"/run.sh; git push',
        ])

    def test_sudo_and_doas_shells_read_the_command(self):
        self.assert_all("deny", [
            "sudo -s 'git push origin main'", "sudo --shell 'git push origin main'",
            "doas -s 'git push origin main'", "sudo -s 'cd b && git push'",
            "sudo -u bob -s git push origin main", "sudo -s -- 'git push origin main'",
            "sudo -s git push origin main", "env -C b sudo -s 'git push'",
        ])
        self.assert_all("ask", [
            "sudo -i 'git push origin main'", "sudo --login 'git push'",
            "sudo -s 'git push origin $B'", "GIT_DIR=b/.git sudo -s 'git push'",
            "sudo 'git push origin main'", "doas 'git push origin main'",
            "env 'git push origin main'",
        ])
        self.assert_all(None, ["sudo -s", "sudo -s 'git status'", "sudo 'ls -l'"])

    def test_env_split_string_escapes_ask(self):
        self.assert_all("ask", [
            "env -S 'git\\_push\\_origin\\_main'", "env -S 'g\\it push origin main'",
            "env -S '${G} push origin main'", "env -S'git push origin main\\c' x",
            "env -C b -S 'git push ${R}'", "env --split-string='git\\tpush'",
        ])
        self.assert_all("deny", ["env -S 'git push origin main'", "env -S '-C b git push'"])

    def test_xargs_and_coproc_options_are_not_the_command(self):
        self.assert_all("deny", [
            "cd b && xargs -a git git push origin main", "cd b && xargs -I git git push origin main",
            "cd b && xargs --arg-file=git git push origin main",
            "cd b && xargs --arg-file git git push origin main",
            "cd b && xargs -d gh -n 1 git push origin main",
            "cd b && xargs -P 2 -L 1 -s 100 -E x git push origin main",
            "coproc git { git push origin main; }", "coproc gh { git push origin main; }",
            "coproc git push origin main", "exec -a git git push origin main",
            "cd b && timeout -s KILL 5 git git push",
        ])
        self.assert_all(None, ["xargs -I git echo hi", "coproc git { echo hi; }",
                               "xargs -a gh grep -l x", "coproc cat"])

    def test_less_common_assignments_change_the_git_environment(self):
        self.assert_all("ask", [
            "set -a; source x; git push", "set -a\ngit push", "set -o allexport; git push",
            "declare -n r=GIT_DIR; r=b/.git; git push", "typeset -n r; git push",
            "local -n r=GIT_DIR; git push",
            "printf -v GIT_DIR %s b/.git; git push", "printf -vGIT_DIR %s b/.git; git push",
            "read GIT_DIR <<< b/.git; git push", "read -r GIT_DIR < f; git push",
            "read -r -a GIT_CONFIG_PARAMETERS < f; git push",
            "mapfile -t GIT_X < f; git push", "readarray GIT_DIR < f; git push",
            'read -r "$V" < f; git push', 'printf -v "$V" %s x; git push',
        ])
        self.assert_all(None, [
            "read -r line < f; git push", "printf -v out %s x; git push", "printf '%s' GIT_DIR; git push",
            "mapfile -t lines < f; git push", "declare -a arr=(1); git push", "set -e; git push",
            "set -euo pipefail; git push", "declare -n r=OTHER; git push",
        ])

    def test_functions_defined_after_keywords_are_seen(self):
        self.assert_all("ask", [
            'if true; then git() { command git -C b "$@"; }; fi; git push',
            'while false; do :; done; { git() { :; }; }; git push',
            'if false; then :; else git() { :; }; fi; git push',
            'for x in 1; do git () { :; }; done; git push',
            'if true; then function git { :; }; fi; git push',
            'function git() { :; }; git push', '! git() { :; }; git push',
        ])
        self.assert_all(None, ['if true; then f() { :; }; fi; git push', 'if true; then git status; fi; git push'])

    def test_review_follow_ups(self):
        self.assert_all("ask", [
            "coproc { cd b; git push; }", "coproc c { cd b; git push; }",
            "time git() { :; }; git push", "time -p git() { :; }; git push",
            "printf -v x -v GIT_DIR %s b/.git; git push",
            "builtin read GIT_DIR < f; git push", "command printf -v GIT_DIR %s b/.git; git push",
            "read -a GIT_X < f; git push", "read -raGIT_X < f; git push",
            "getopts ab GIT_DIR; git push", "mapfile -d , GIT_X < f; git push",
        ])
        self.assert_all("deny", [
            "cd b && /usr/bin/time -o git -v git push", "cd b && \\time -f gh -p git push",
            "cd b && /usr/bin/time -o git -- git push", "cd b && /usr/bin/time --output=git git push",
            "cd b && timeout -s git 5 git push",
        ])
        self.assert_all(None, [
            "read -d $'\\0' x; git push origin feat/x",
            'read -r -p "Branch $B? " ans; git push origin feat/x',
            'read -t "$T" x; git push origin feat/x', "read -u 3 -n 1 x; git push",
            "mapfile -t -d , -n 2 -O 0 -s 1 -u 3 -C cb -c 5 arr < f; git push",
            "set -- -a b; git push origin feat/x", "set x -a; git push",
            "printf -v x %s y; git push", "time git status; git push",
        ])

    def test_sourcing_through_a_builtin_is_seen(self):
        self.assert_all("ask", [
            "builtin . ./env.sh && git push", "command . ./env.sh && git push",
            "builtin source ./env.sh; git push", "command -p . ./env.sh; git push",
        ])
        self.assert_all("deny", ["command find . -exec git push origin main \\;",
                                 "builtin cd . && git push origin main"])

    def test_other_wrappers_are_seen_through(self):
        self.assert_all("deny", [
            "cd b && " + command for command in (
                "doas git push", "doas -u root git push", "chrt -o 0 git push",
                "ionice -c3 git push", "taskset -c 0 git push", "nohup git push",
                "stdbuf -oL git push", "nice -n 5 git push", "setsid git push",
                "sudo -u git git push", "find . -name git -exec git push \\;",
                "command -p git push", "exec git push",
            )
        ])


class MergeRules(GuardCase):
    def test_merges_ask_in_work_and_personal_repos(self):
        commands = [
            "gh pr merge 5 --squash", "gh pr merge --auto", "gh -R o/r pr merge 5",
            "gh pr -R o/r merge 5", "gh api -X PUT repos/o/r/pulls/5/merge",
            "gh api --method=PUT /repos/o/r/pulls/5/merge",
            "gh api -XPUT 'repos/{owner}/{repo}/pulls/5/merge'",
            "gh api -X PUT https://api.github.com/repos/o/r/pulls/5/merge",
            "gh api repos/o/r/merges -f base=main -f head=x",
            "gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=a",
            "gh api repos/o/r/git/refs --input body.json",
            "gh api -X PUT repos/o/r/contents/f -f message=m",
            "gh api repos/o/r/merge-upstream -f branch=main",
            "gh api -X $METHOD repos/o/r/pulls/5/merge", 'gh api -X PUT "$URL"',
            "gh api graphql -F query=@q.graphql", 'gh api graphql -f query="$Q"',
            "gh api graphql --input body.json",
        ]
        commands += [
            f"gh api graphql -f query='mutation{{{name}(input:{{}}){{clientMutationId}}}}'"
            for name in ("mergePullRequest", "mergeBranch", "updateRef", "updateRefs",
                         "deleteRef", "createCommitOnBranch", "enablePullRequestAutoMerge")
        ]
        self.assert_all("ask", commands)
        self.set_url(MY_URL)
        self.assert_all("ask", commands, accounts=MINE)

    def test_reads_and_pr_creation_have_no_opinion(self):
        self.assert_all(None, [
            "gh pr create --fill", "gh pr view 5", "gh pr checks 5 --watch", "gh pr merge --help",
            "gh api repos/o/r/pulls/5/merge", "gh api repos/o/r/git/refs",
            "gh api -X GET repos/o/r/contents/f -f ref=main",
            "gh api -X PATCH repos/o/r/pulls/5 -f base=main",
            "gh api repos/o/r/issues/$N/comments -f body=hi",
            "gh api graphql -f query='query($n:Int!){viewer{login}}' -F n=1",
            "gh api repos/o/r/contents/f -H 'Accept: application/vnd.github.raw'",
        ])


ALLOWED = frozenset({"github.com/acme/app"})


class MergeAllowedRepos(GuardCase):
    """`gh pr merge` on a repo listed in merge_allowed_repos goes through."""

    def decide(self, command, cwd=None, merge_allowed=ALLOWED):
        return super().decide(command, cwd=cwd, merge_allowed=merge_allowed)

    def test_merge_in_an_allowed_repo_has_no_opinion(self):
        self.assert_all(None, [
            "gh pr merge 5 --squash --admin --delete-branch",
            "gh pr merge feat/x --squash", "gh pr merge --auto -s",
            "gh pr merge 5 --squash --subject 'feat: x' --body \"$BODY\"",
            "gh pr merge 5 -t title -b body -A me@example.invalid --match-head-commit abc",
            "gh pr merge -R acme/app 5", "gh pr merge --repo=github.com/acme/app 5",
            "gh -R https://github.com/acme/app.git pr merge 5", "gh pr merge -Racme/app 5",
            "gh pr merge https://github.com/acme/app/pull/5 --squash",
            "gh pr merge -R acme/app https://github.com/acme/app/pull/5",
            "gh pr merge -R=acme/app 5", "gh pr merge -dRacme/app 5", "gh pr merge -sd 5",
            "gh pr merge --repo acme/app -- 5", "gh pr merge -tR -bR 5",
            "gh pr checks 5 --required && gh pr merge 5 --squash --admin",
            f"cd {self.repo} && gh pr merge 5",
        ])

    def test_remote_url_forms_match(self):
        for url in ("git@github.com:acme/app.git", "ssh://git@github.com/acme/app",
                    "https://github.com/Acme/App/"):
            self.set_url(url)
            self.assert_all(None, ["gh pr merge 5"])

    def test_other_targets_still_ask(self):
        self.assert_all("ask", [
            "gh pr merge -R acme/other 5", "gh pr merge --repo github.com/acme/app2 5",
            "gh pr merge -R gitlab.com/acme/app 5", "gh pr merge -R \"$REPO\" 5",
            "gh pr merge -R acme/app -R acme/other 5", "gh pr merge -R acme 5",
            "gh pr merge https://github.com/acme/other/pull/5",
            "gh pr merge -R acme/app https://github.com/acme/other/pull/5",
            "gh pr merge \"$PR\"", "gh pr merge 5 6",
            "gh pr merge -dR acme/other 5", "gh pr merge -dR acme/other",
            "gh pr merge -sdR=acme/other", "gh pr merge -- https://github.com/acme/other/pull/5",
            "gh pr merge https://example.invalid/x", "echo 5 | xargs gh pr merge",
            "GH_REPO=acme/other gh pr merge 5", "export GH_REPO=acme/other; gh pr merge 5",
            "GH_HOST=ghe.example gh pr merge 5",
            "cd /tmp && gh pr merge 5", "cd \"$DIR\" && gh pr merge 5",
        ])

    def test_what_changes_gh_context_asks(self):
        self.assert_all("ask", [
            "gh pr merge -$(echo R) acme/other", "gh pr merge --$X acme/other",
            "gh pr merge -R= acme/app",
            "env 'GH_R'EPO=acme/other gh pr merge 5", "env GH_$(echo REPO)=x gh pr merge 5",
            "GIT_DIR=/elsewhere/.git gh pr merge 5", "env -C /elsewhere gh pr merge 5",
            "timeout 60 gh pr merge 5", "X=1; gh pr merge 5",
            "declare -x G=1; gh pr merge 5", "set -a; gh pr merge 5", "source .envrc && gh pr merge 5",
            ". ./env.sh; gh pr merge 5", "eval true; gh pr merge 5",
            "git remote set-url origin https://github.com/acme/other && gh pr merge 5",
            "git config remote.origin.url x; gh pr merge 5",
            "gh repo set-default acme/other; gh pr merge 5",
            "bash -c 'export G=1; gh pr merge 5'",
            "command export G=1; gh pr merge 5", "builtin source x; gh pr merge 5",
            "git $(echo remote) set-url origin x; gh pr merge 5",
            "gh $SUB acme/other; gh pr merge 5",
            "$X export G=1; gh pr merge 5", "env $X; gh pr merge 5",
            "GIT_DIR=/x/.git git su; gh pr merge 5", "cd \"$D\"; git su; cd -; gh pr merge 5",
        ])
        self.assert_all(None, [
            "if gh pr checks 5; then gh pr merge 5; fi",
            "gh pr merge 5 && git remote -v",  # after the merge, too late to matter
        ])

    def test_cd_in_a_pipeline_or_background_does_not_move(self):
        other = self.tmp / "other"
        other.mkdir()
        subprocess.run(["git", "-C", str(other), "init", "-q"], check=True)
        for command in (f"cd {self.repo} | gh pr merge 5", f"cd {self.repo} & gh pr merge 5",
                        f"cd {self.repo} |& gh pr merge 5", f"true | cd {self.repo}; gh pr merge 5"):
            with self.subTest(command=command):
                self.assertEqual(self.decide(command, cwd=other), "ask")
                self.assertEqual(self.decide(command), "ask")  # unknown either way
        self.assertIsNone(self.decide(f"cd {self.repo} && gh pr merge 5", cwd=other))
        self.assertIsNone(self.decide(f"false || cd {self.repo}; gh pr merge 5", cwd=other))

    def test_git_alias_that_changes_remotes_asks(self):
        self.git("config", "alias.su", "remote set-url")
        self.assert_all("ask", ["git su origin x; gh pr merge 5"])
        self.git("config", "alias.st", "status")
        self.assert_all(None, ["git st; gh pr merge 5"])

    def test_gh_resolved_must_be_base(self):
        self.git("config", "remote.origin.gh-resolved", "base")
        self.assert_all(None, ["gh pr merge 5"])
        self.git("config", "remote.origin.gh-resolved", "acme/other")
        self.assert_all("ask", ["gh pr merge 5"])
        self.assert_all(None, ["gh pr merge -R acme/app 5"])

    def test_only_pr_merge_is_exempt(self):
        self.assert_all("ask", [
            "gh api -X PUT repos/acme/app/pulls/5/merge", "gh workflow run deploy.yml",
            "gh release create v1",
        ])
        self.assert_all("deny", ["git push origin main"])

    def test_every_remote_must_be_allowed(self):
        self.git("remote", "add", "fork", "https://github.com/someone/app.git")
        self.assert_all("ask", ["gh pr merge 5"])
        self.assert_all(None, ["gh pr merge -R acme/app 5"])

    def test_no_repo_to_read_asks(self):
        self.set_url("/tmp/bare.git")
        self.assert_all("ask", ["gh pr merge 5"])
        self.git("remote", "remove", "origin")
        self.assert_all("ask", ["gh pr merge 5"])
        self.assert_all("ask", ["gh pr merge 5"], cwd=self.tmp)

    def test_gh_env_in_the_hook_environment_asks(self):
        for name in ("GH_REPO", "GH_HOST"):
            with self.subTest(name=name), mock.patch.dict(os.environ, {name: "x"}):
                self.assertEqual(self.decide("gh pr merge 5"), "ask")

    def test_unlisted_repo_asks(self):
        self.assertEqual(self.decide("gh pr merge 5", merge_allowed=frozenset()), "ask")


class DeployRules(GuardCase):
    def test_github_deploys_releases_and_protection_changes_ask(self):
        commands = [
            "gh workflow run deploy.yml --ref main", "gh -R o/r workflow run 1",
            "gh release create v1.0.0", "gh release new v1.0.0 --notes x",
            "gh api -X DELETE repos/o/r/branches/main/protection",
            "gh api -X PUT repos/o/r/branches/release/1/protection --input p.json",
            "gh api -X DELETE repos/o/r/rulesets/7",
            "gh api repos/o/r/actions/workflows/deploy.yml/dispatches -f ref=main",
            "gh api repos/o/r/dispatches -f event_type=deploy",
            "gh api repos/o/r/releases -f tag_name=v1",
            "gh api repos/o/r/deployments -f ref=main",
        ]
        commands += [
            f"gh api graphql -f query='mutation{{{name}(input:{{}}){{clientMutationId}}}}'"
            for name in ("createBranchProtectionRule", "deleteBranchProtectionRule",
                         "updateBranchProtectionRule", "deleteRepositoryRuleset",
                         "updateRepositoryRuleset", "createDeployment")
        ]
        self.assert_all("ask", commands)

    def test_gitlab_merges_and_deploys_ask(self):
        self.assert_all("ask", [
            "glab mr merge 5", "glab mr accept 5 --yes", "glab -R g/p mr merge 5",
            "glab mr create --fill --auto-merge", "glab mr new --auto-merge=true",
            "glab ci run -b main", "glab ci create", "glab ci trigger deploy",
            "glab pipeline run", "glab release create v1",
            "glab api -X PUT projects/1/merge_requests/5/merge",
            "glab api --method=POST projects/g%2Fp/pipeline -f ref=main",
            "glab api projects/1/jobs/9/play -X POST",
            "glab api -X DELETE projects/1/protected_branches/main",
            "glab api projects/1/repository/commits --input c.json",
            "glab api projects/1/releases --form tag_name=v1",
            "glab api graphql -f query='mutation{x}'", "glab api graphql -F query=@q.graphql",
            "env GITLAB_HOST=h glab mr merge 5", "bash -c 'glab mr merge 5'",
            "glab mr checkout 5 && git push",
        ])

    def test_azure_completions_and_pipeline_runs_ask(self):
        self.assert_all("ask", [
            "az repos pr update --id 5 --status completed",
            "az repos pr update --id=5 --status=Completed",
            "az repos pr update --id 5 --status $STATE",
            "az repos pr update --id 5 --auto-complete true",
            "az repos pr update --id 5 --auto-complete",
            "az repos pr update --id 5 --bypass-policy true",
            "az repos pr create --title x --auto-complete true",
            "az pipelines run --name deploy", "az pipelines build queue --definition-id 1",
            "az pipelines release create --definition-id 1",
            "az repos ref delete --name heads/feat", "sudo az pipelines run --id 1",
        ])

    def test_publishing_a_draft_release_asks(self):
        self.assert_all("ask", [
            "gh release edit v1.0 --draft=false", "gh release edit v1.0 -d=false",
            'gh release edit v1.0 --draft="$DRAFT"', "gh -R o/r release edit v1 --draft=0",
        ])
        self.assert_all(None, [
            "gh release edit v1.0 --notes x", "gh release edit v1.0 --draft",
            "gh release edit v1.0 --draft=true",
        ])

    def test_gitlab_schedules_and_pipeline_triggers_ask(self):
        self.assert_all("ask", [
            "glab schedule run 4", "glab sched run 4 -R g/p", "glab skd run 4",
            "glab ci run-trig -t tok -b main",
            "glab api projects/:id/pipeline_schedules/4/play -X POST",
        ])
        self.assert_all(None, [
            "glab schedule list", "glab api projects/1/pipeline_schedules",
        ])

    def test_github_deployment_approvals_ask(self):
        self.assert_all("ask", [
            "gh api repos/o/r/actions/runs/1/pending_deployments -f state=approved",
            "gh api -X POST repos/o/r/actions/runs/1/approve",
            "gh api repos/o/r/actions/runs/1/deployment_protection_rule -f state=approved",
        ])
        self.assert_all(None, [
            "gh api repos/o/r/actions/runs/1/pending_deployments",
            "gh api -X POST repos/o/r/actions/runs/1/rerun-failed-jobs",
        ])

    def test_ordinary_platform_commands_have_no_opinion(self):
        self.feature()
        self.assert_all(None, [
            "gh workflow view deploy.yml", "gh workflow list", "gh release view v1",
            "gh run rerun 5 --failed", "gh workflow run --help",
            "gh api repos/o/r/branches/main/protection", "gh api repos/o/r/releases",
            "glab mr create --fill", "glab mr create --auto-merge=false", "glab mr view 5",
            "glab ci status", "glab ci retry lint", "glab mr merge --help",
            "glab api projects/1/merge_requests",
            "glab api -X PUT projects/1/merge_requests/5 -f title=x",
            "glab api graphql -f query='query{currentUser{name}}'",
            "az repos pr create --title x --description y",
            "az repos pr update --id 5 --status abandoned",
            "az repos pr update --id 5 --auto-complete false",
            "az repos pr show --id 5", "az pipelines list", "az login", "find . -name az",
        ])


class EntryPoint(GuardCase):
    def run_main(self, stdin):
        output = io.StringIO()
        self.assertEqual(git_guard.main(io.StringIO(stdin), output), 0)
        text = output.getvalue()
        return json.loads(text)["hookSpecificOutput"] if text else None

    def event(self, command, tool="Bash"):
        return json.dumps({"tool_name": tool, "cwd": str(self.repo),
                           "tool_input": {"command": command}})

    def test_main_round_trip(self):
        output = self.run_main(self.event("git push origin main"))
        self.assertEqual(output["hookEventName"], "PreToolUse")
        self.assertEqual(output["permissionDecision"], "deny")
        self.assertIn("work repo", output["permissionDecisionReason"])
        self.assertIsNone(self.run_main(self.event("ls")))

    def test_main_reads_the_accounts_file(self):
        self.set_url(MY_URL)
        (self.tmp / ".claude").mkdir()
        (self.tmp / ".claude" / "git-guard.json").write_text(
            '{"personal_accounts": ["github.com/me"]}')
        output = self.run_main(self.event("git push origin main"))
        self.assertEqual(output["permissionDecision"], "ask")

    def test_main_reads_the_protected_branches(self):
        self.feature()
        (self.tmp / ".claude").mkdir()
        (self.tmp / ".claude" / "git-guard.json").write_text(
            '{"protected_branches": ["feat/*"]}')
        output = self.run_main(self.event("git push"))
        self.assertEqual(output["permissionDecision"], "deny")

    def test_main_asks_about_other_tools_it_cannot_read(self):
        for command in ('glab mr merge "5', 'az pipelines run "x'):
            output = self.run_main(self.event(command))
            self.assertEqual(output["permissionDecision"], "ask", command)

    def test_main_asks_when_checking_fails(self):
        with mock.patch.object(git_guard, "evaluate", side_effect=RuntimeError("boom")):
            for command in ("git push", "gh pr merge 1"):
                output = self.run_main(self.event(command))
                self.assertEqual(output["permissionDecision"], "ask", command)
            self.assertIsNone(self.run_main(self.event("ls")))

    def test_main_asks_on_an_older_python(self):
        with mock.patch.object(git_guard.sys, "version_info", (3, 9, 6)):
            output = self.run_main(self.event("git status"))
            self.assertEqual(output["permissionDecision"], "ask")
            self.assertIn("older than 3.14", output["permissionDecisionReason"])
            self.assertIn("pyrun", output["permissionDecisionReason"])
            self.assertIsNone(self.run_main(self.event("ls")))

    def test_main_asks_when_git_times_out(self):
        timeout = subprocess.TimeoutExpired("git", 5)
        with mock.patch.object(git_guard.subprocess, "run", side_effect=timeout):
            output = self.run_main(self.event("git push"))
        self.assertEqual(output["permissionDecision"], "ask")

    def test_main_ignores_what_it_is_not_for(self):
        self.assertIsNone(self.run_main("not json"))
        self.assertIsNone(self.run_main("[]"))
        self.assertIsNone(self.run_main(self.event("git push origin main", tool="Read")))
        self.assertEqual(self.run_main(self.event('git push "x'))["permissionDecision"], "ask")

    def test_script_runs_as_a_hook(self):
        done = subprocess.run([sys.executable, str(SCRIPT)], input=self.event("git push"),
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(
            json.loads(done.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")


class Settings(unittest.TestCase):
    def test_load_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "git-guard.json"
            self.assertEqual(git_guard.load_config(path), git_guard.Config())
            for bad in ("{", "[]", '{"personal_accounts": "me"}',
                        '{"protected_branches": "develop"}',
                        '{"protected_branch": ["develop"]}',
                        '{"protected_branches": ["develop", null]}',
                        '{"personal_accounts": ["github.com/me", 3]}',
                        '{"merge_allowed_repos": "github.com/acme/app"}',
                        '{"merge_allowed_repos": ["acme/app"]}',
                        '{"merge_allowed_repos": ["github.com/acme"]}',
                        '{"merge_allowed_repos": ["github.com//app"]}',
                        '{"merge_allowed_repos": ["github.com/acme/app/x"]}'):
                path.write_text(bad)
                self.assertEqual(git_guard.load_config(path),
                                 git_guard.Config(unreadable=True), bad)
            path.write_text("{}")
            self.assertEqual(git_guard.load_config(path), git_guard.Config())
            path.write_text(json.dumps({"personal_accounts": ["GitHub.com/Me/"],
                                        "protected_branches": ["develop"]}))
            self.assertEqual(git_guard.load_config(path),
                             git_guard.Config(MINE, ("develop",)))
            path.write_text(json.dumps({"merge_allowed_repos": ["GitHub.com/Acme/App.git/"]}))
            self.assertEqual(git_guard.load_config(path),
                             git_guard.Config(merge_allowed=ALLOWED))


if __name__ == "__main__":
    unittest.main()
