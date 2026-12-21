"""Offline contract for the canonical push-range secret step (raised by code review on a
consuming repository).

The step's run script is extracted from references/dependencies-and-security.md, which is the
canonical text consumers copy into ci.yml, and run with bash in a throwaway git repository. A
stub stands in for gitleaks and runs the same `git log` its --log-opts would, so a range git
cannot resolve fails here exactly as it fails the real scan.
"""
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

DOC = pathlib.Path(__file__).resolve().parents[1] / "references" / "dependencies-and-security.md"
STUB = """#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do
  case "$arg" in
    --log-opts=*) opts="${arg#--log-opts=}" ;;
  esac
done
echo "RANGE ${opts##* }"
git log ${opts} >/dev/null
"""


def find_bash():
    # On Windows `bash` on PATH may be WSL; Git for Windows' bash shares this filesystem view.
    git_bash = os.path.join(os.environ["ProgramFiles"], "Git", "bin", "bash.exe") if "ProgramFiles" in os.environ else None
    for candidate in (git_bash, shutil.which("bash")):
        if candidate and os.path.isfile(candidate) and "system32" not in candidate.lower():
            return candidate
    return None


def push_range_script():
    text = DOC.read_text(encoding="utf-8")
    step = re.search(r"(?ms)^      - name: Scan the pushed commit range for secrets\n(.*?)(?=^\s*$\n^      [-#])", text)
    if not step:
        raise AssertionError("the canonical push-range step is missing from dependencies-and-security.md")
    run = re.search(r"(?ms)^        run: \|\n(.*)", step.group(1)).group(1)
    return "\n".join(line[10:] if len(line) >= 10 else line.lstrip() for line in run.split("\n"))


def git(repo, *args):
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()


class PushRange(unittest.TestCase):
    def setUp(self):
        self.bash = find_bash()
        if not self.bash:
            self.skipTest("no bash on this host")

    def run_step(self, before_of):
        with tempfile.TemporaryDirectory(prefix="push-range-") as folder:
            repo = pathlib.Path(folder) / "repo"
            temp = pathlib.Path(folder) / "runner-temp"
            repo.mkdir()
            temp.mkdir()
            git(repo, "init", "-q")
            git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one")
            first = git(repo, "rev-parse", "HEAD")
            git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "two")
            head = git(repo, "rev-parse", "HEAD")
            (temp / "gitleaks").write_text(STUB, encoding="utf-8", newline="\n")
            # The step invokes "$RUNNER_TEMP/gitleaks" directly, which needs the execute bit on Linux.
            (temp / "gitleaks").chmod(0o700)
            (repo.parent / "step.sh").write_text(push_range_script(), encoding="utf-8", newline="\n")
            env = {**os.environ, "BEFORE_SHA": before_of(first), "HEAD_SHA": head, "RUNNER_TEMP": temp.as_posix()}
            done = subprocess.run([self.bash, "../step.sh"], cwd=repo, capture_output=True, text=True, env=env, timeout=60)
            return done.returncode, done.stdout + done.stderr, first, head

    def test_resolvable_before_scans_the_pushed_range(self):
        code, output, first, head = self.run_step(lambda first: first)
        self.assertEqual(code, 0, output)
        self.assertIn(f"RANGE {first}..{head}", output)

    def test_all_zero_before_scans_history_from_head(self):
        code, output, _, head = self.run_step(lambda first: "0" * 40)
        self.assertEqual(code, 0, output)
        self.assertIn(f"RANGE {head}", output)

    def test_unresolvable_before_scans_history_from_head(self):
        # A force-moved tag: its old target is absent from the clone.
        code, output, _, head = self.run_step(lambda first: "1" * 40)
        self.assertEqual(code, 0, output)
        self.assertIn(f"RANGE {head}", output)
        self.assertIn("::notice::", output)


if __name__ == "__main__":
    unittest.main()
