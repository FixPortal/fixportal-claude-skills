"""A pull request must not decide what its own secret scan ignores.

The PR-range and tree steps are extracted from references/dependencies-and-security.md, the
canonical text consumers copy into ci.yml, and run with bash in a clone laid out as
actions/checkout leaves it: HEAD on the merge commit, the base branch at origin/main.

A stub scanner proves which files a scan can see, on every host. Where the pinned gitleaks is
on PATH, the same steps also run against the real scanner.
"""
import os
import pathlib
import re
import secrets
import shutil
import string
import subprocess
import tempfile
import unittest

DOC = pathlib.Path(__file__).resolve().parents[1] / "references" / "dependencies-and-security.md"
FILES = (".gitleaksignore", ".gitleaksignore-tree", ".gitleaks.toml")
STUB = """#!/usr/bin/env bash
echo "ARGS $*"
for f in .gitleaksignore .gitleaksignore-tree .gitleaks.toml; do
  if [ -e "$f" ]; then echo "SEES $1 $f=$(tr '\\n' ' ' < "$f")"; else echo "SEES $1 $f absent"; fi
done
"""


def find_bash():
    # On Windows `bash` on PATH may be WSL; Git for Windows' bash shares this filesystem view.
    git_bash = os.path.join(os.environ["ProgramFiles"], "Git", "bin", "bash.exe") if "ProgramFiles" in os.environ else None
    for candidate in (git_bash, shutil.which("bash")):
        if candidate and os.path.isfile(candidate) and "system32" not in candidate.lower():
            return candidate
    return None


def step_script(name):
    text = DOC.read_text(encoding="utf-8")
    step = re.search(rf"(?ms)^      - name: {re.escape(name)}\n(.*?)(?=^\s*$\n^      [-#]|^```)", text)
    if not step:
        raise AssertionError(f"the canonical step '{name}' is missing from dependencies-and-security.md")
    run = re.search(r"(?ms)^        run: \|\n(.*)", step.group(1)).group(1)
    return "\n".join(line[10:] if len(line) >= 10 else line.lstrip() for line in run.split("\n"))


def git(repo, *args):
    identity = ("-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.autocrlf=false")
    return subprocess.run(["git", *identity, *args], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()


def commit(repo, files, message):
    for name, content in files.items():
        (repo / name).write_text(content, encoding="utf-8", newline="\n")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD")


class PullRequestExemption(unittest.TestCase):
    def setUp(self):
        self.bash = find_bash()
        if not self.bash:
            print("SKIP: no bash on this host; the PR secret-scan steps were not executed")
            self.skipTest("no bash on this host")
        folder = tempfile.TemporaryDirectory(prefix="pr-exemption-")
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)
        self.origin = self.folder / "origin"
        self.origin.mkdir()
        git(self.origin, "init", "-q", "-b", "main")

    def scan(self, base_files, pr_commits, later_base=None, scanner=None, base_ref="main"):
        """Returns (range exit, tree exit, output). pr_commits: callables taking the previous sha."""
        base = commit(self.origin, {"readme.txt": "x\n", **base_files}, "base")
        git(self.origin, "switch", "-q", "-c", "pr")
        last = base
        for make in pr_commits:
            last = commit(self.origin, make(last), "pr")
        git(self.origin, "switch", "-q", "--detach", "main")
        git(self.origin, "merge", "-q", "--no-ff", "-m", "merge", "pr")
        merge = git(self.origin, "rev-parse", "HEAD")
        git(self.origin, "branch", "merge-ref", merge)
        git(self.origin, "switch", "-q", "main")
        if later_base:
            commit(self.origin, later_base(last), "a later base commit")
        work = self.folder / "work"
        git(self.folder, "clone", "-q", "origin", "work")
        git(work, "checkout", "-q", "--detach", merge)
        temp = self.folder / "runner-temp"
        temp.mkdir()
        body = STUB if scanner is None else f'#!/usr/bin/env bash\nexec "{pathlib.Path(scanner).as_posix()}" "$@"\n'
        (temp / "gitleaks").write_text(body, encoding="utf-8", newline="\n")
        # The steps invoke "$RUNNER_TEMP/gitleaks" directly, which needs the execute bit on Linux.
        (temp / "gitleaks").chmod(0o700)
        # Git for Windows' bash rewrites a "ref:path" argument as a path list unless told not to; Linux ignores this.
        env = {**os.environ, "MSYS_NO_PATHCONV": "1", "BASE_REF": base_ref, "BASE_SHA": base, "HEAD_SHA": merge,
               "RUNNER_TEMP": temp.as_posix()}
        codes, output = [], ""
        for index, name in enumerate(("Scan the PR commit range for secrets", "Scan the checked-out tree for secrets")):
            (self.folder / f"step{index}.sh").write_text(step_script(name), encoding="utf-8", newline="\n")
            done = subprocess.run([self.bash, f"../step{index}.sh"], cwd=work, capture_output=True, text=True, env=env, timeout=120)
            codes.append(done.returncode)
            output += done.stdout + done.stderr
        return codes[0], codes[1], output

    def test_files_added_by_the_pull_request_are_not_seen(self):
        _, _, output = self.scan({}, [lambda _: {name: "from-pr\n" for name in FILES}])
        for scan in ("git", "dir"):
            for name in FILES:
                self.assertIn(f"SEES {scan} {name} absent", output)

    def test_files_changed_by_the_pull_request_are_seen_as_on_the_base(self):
        base = {name: "from-base\n" for name in FILES}
        _, _, output = self.scan(base, [lambda _: {name: "from-pr\n" for name in FILES}])
        self.assertNotIn("from-pr", output)
        self.assertEqual(output.count("=from-base"), 6, output)

    def test_the_current_base_tip_is_used_not_the_event_base(self):
        # An ignore entry merged after the pull request opened must work on a re-run, without a rebase.
        _, _, output = self.scan({}, [lambda _: {"a.txt": "a\n"}], later_base=lambda _: {".gitleaksignore": "landed-later\n"})
        self.assertIn("SEES git .gitleaksignore=landed-later", output)

    def test_an_unresolvable_base_branch_fails_closed(self):
        code, _, output = self.scan({}, [lambda _: {"a.txt": "a\n"}], base_ref="no-such-branch")
        self.assertNotEqual(code, 0, output)
        self.assertIn("::error::", output)
        self.assertNotIn("ARGS git", output)

    def test_inline_allow_comments_are_ignored_by_both_scans(self):
        _, _, output = self.scan({}, [lambda _: {"a.txt": "a\n"}])
        for scan in ("git", "dir"):
            self.assertRegex(output, rf"ARGS {scan} .*--ignore-gitleaks-allow")

    def test_real_gitleaks(self):
        scanner = shutil.which("gitleaks")
        if not scanner:
            print("SKIP: gitleaks is not on PATH; the PR secret-scan steps ran against the stub only")
            self.skipTest("no gitleaks on this host")
        token = "ghp_" + "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(36))
        leak = {"s.py": f'token = "{token}"\n'}
        toml = '[extend]\nuseDefault = true\n[allowlist]\npaths = [".*"]\n'
        tree_entry = {".gitleaksignore-tree": "s.py:github-pat:1\n"}
        entry = lambda sha: {".gitleaksignore": f"{sha}:s.py:github-pat:1\n", **tree_entry}
        cases = {
            "no exemption": ([lambda _: leak], None, False),
            "ignore entries added by the PR": ([lambda _: leak, entry], None, False),
            "a config added by the PR": ([lambda _: {**leak, ".gitleaks.toml": toml}], None, False),
            "an inline allow": ([lambda _: {"s.py": f'token = "{token}" # gitleaks:allow\n'}], None, False),
            "ignore entries on the base": ([lambda _: leak], entry, True),
            "no secret": ([lambda _: {"a.txt": "a\n"}], None, True),
        }
        for name, (commits, later, clean) in cases.items():
            with self.subTest(name):
                self.setUp()
                range_exit, tree_exit, output = self.scan({}, commits, later_base=later, scanner=scanner)
                self.assertEqual((range_exit == 0, tree_exit == 0), (clean, clean), output)


if __name__ == "__main__":
    unittest.main()
