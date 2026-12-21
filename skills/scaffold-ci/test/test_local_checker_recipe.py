"""Offline contract for the local-run recipe in references/ci-workflow.md.

GATE_EXEMPT, GATE_STEP_IF_EXEMPT and PRIVILEGED_TRIGGER_NO_CHECKOUT live only in the workflow
step that runs each checker, so a bare local run fails on exemptions CI grants. The recipe runs a
checker with its step's own env. It is extracted from the doc and run against a fixture whose
"checker" prints the env it received.
"""
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

# CI_WORKFLOW_DOC points the suite at another copy, so a red run on the pre-fix doc is one command.
DOC = pathlib.Path(os.environ.get("CI_WORKFLOW_DOC") or pathlib.Path(__file__).resolve().parents[1] / "references" / "ci-workflow.md").resolve()
WORKFLOW = """name: CI
on: [pull_request]
jobs:
  gate-coverage:
    runs-on: ubuntu-latest
    steps:
      - name: Assert every job in this workflow is gated
        env:
          GATE_EXEMPT: ''
          GATE_STEP_IF_EXEMPT: secrets/scan-pr-range secrets/scan-push-range
        run: python3 .github/scripts/assert_gate_coverage.py .github/workflows/ci.yml
"""
MULTILINE = """name: CI
on: [pull_request]
jobs:
  gate-coverage:
    runs-on: ubuntu-latest
    steps:
      - name: Assert every job in this workflow is gated
        env:
          GATE_EXEMPT: ''
          GATE_STEP_IF_EXEMPT: secrets/scan-pr-range secrets/scan-push-range
        run: |
          echo SIDE EFFECT
          # python3 .github/scripts/assert_gate_coverage.py commented-out \\
          python3 .github/scripts/assert_gate_coverage.py --after-comment
          python3 .github/scripts/assert_gate_coverage.py .github/workflows
          python3 .github/scripts/assert_gate_coverage.py .github/workflows/ci.yml # gate coverage
          python3 .github/scripts/assert_gate_coverage.py \\
            --strict extra
"""
PROBE = ("import os, sys\nprint('ARGS', sys.argv[1:])\nprint('STEP_IF', os.environ.get('GATE_STEP_IF_EXEMPT'))\n"
         "print('STEP', os.environ.get('GATE_STEP_EXEMPT'))\nprint('PTNC', os.environ.get('PRIVILEGED_TRIGGER_NO_CHECKOUT'))\n"
         "print('TTPA', os.environ.get('TRUSTED_THIRD_PARTY_ACTIONS'))\nprint('GEX', os.environ.get('GATE_EXEMPT'))\nsys.exit(3)\n")
SCOPED = """name: CI
on: [pull_request]
env:
  GATE_EXEMPT: workflow-level
jobs:
  gate-coverage:
    runs-on: ubuntu-latest
    env:
      GATE_EXEMPT: publish
    steps:
      - name: Assert every job in this workflow is gated
%s        run: python3 .github/scripts/assert_gate_coverage.py .github/workflows/ci.yml
"""


def recipe():
    text = DOC.read_text(encoding="utf-8")
    block = re.search(r"(?ms)^\s*python3 - \.github/scripts/assert_gate_coverage\.py <<'PY'\n(.*?)^\s*PY\s*$", text)
    if not block:
        raise AssertionError("ci-workflow.md has no local-run recipe for the gate checkers")
    lines = block.group(1).split("\n")
    indent = min(len(line) - len(line.lstrip()) for line in lines if line.strip())
    return "\n".join(line[indent:] for line in lines)


class LocalRecipe(unittest.TestCase):
    def run_recipe(self, script, workflow=WORKFLOW, exported=None):
        with tempfile.TemporaryDirectory(prefix="local-recipe-") as folder:
            repo = pathlib.Path(folder)
            for rel, content in {".github/workflows/ci.yml": workflow, ".github/scripts/assert_gate_coverage.py": PROBE}.items():
                (repo / rel).parent.mkdir(parents=True, exist_ok=True)
                (repo / rel).write_text(content, encoding="utf-8", newline="\n")
            (repo / "recipe.py").write_text(recipe(), encoding="utf-8")
            env = {**{key: value for key, value in os.environ.items() if not key.startswith("GATE_")}, **(exported or {})}
            done = subprocess.run([sys.executable, "recipe.py", script], cwd=repo, capture_output=True, text=True, env=env, timeout=60)
            return done.returncode, done.stdout + done.stderr

    def test_runs_the_checker_with_the_steps_env_and_exit_code(self):
        code, output = self.run_recipe(".github/scripts/assert_gate_coverage.py")
        self.assertEqual(code, 3, output)
        self.assertIn("STEP_IF secrets/scan-pr-range secrets/scan-push-range", output)
        self.assertIn("ARGS ['.github/workflows/ci.yml']", output)

    def test_drops_exemptions_exported_in_the_shell(self):
        # An exemption the step does not declare must not leak in from the shell (code review).
        code, output = self.run_recipe(".github/scripts/assert_gate_coverage.py",
                                       exported={"GATE_STEP_EXEMPT": "backend/check", "PRIVILEGED_TRIGGER_NO_CHECKOUT": "ci.yml",
                                                 "TRUSTED_THIRD_PARTY_ACTIONS": "evil/action"})
        self.assertEqual(code, 3, output)
        self.assertIn("STEP None", output)
        self.assertIn("PTNC None", output)
        self.assertIn("TTPA None", output)

    def test_merges_workflow_then_job_then_step_env(self):
        # CI gives a job-level GATE_EXEMPT to the step; a step value wins over job, job over workflow.
        script = ".github/scripts/assert_gate_coverage.py"
        code, output = self.run_recipe(script, workflow=SCOPED % "")
        self.assertEqual(code, 3, output)
        self.assertIn("GEX publish", output)
        code, output = self.run_recipe(script, workflow=SCOPED % "        env:\n          GATE_EXEMPT: build\n")
        self.assertEqual(code, 3, output)
        self.assertIn("GEX build", output)
        code, output = self.run_recipe(script, workflow=SCOPED.replace("    env:\n      GATE_EXEMPT: publish\n", "") % "")
        self.assertEqual(code, 3, output)
        self.assertIn("GEX workflow-level", output)

    def test_refuses_to_guess_when_no_step_runs_the_script(self):
        code, output = self.run_recipe(".github/scripts/assert_workflow_hygiene.py")
        self.assertNotEqual(code, 0, output)
        self.assertIn("no workflow step runs", output)

    def test_runs_every_checker_line_of_a_multi_line_step(self):
        # A consumer runs gate coverage as a two-line `run: |` step.
        code, output = self.run_recipe(".github/scripts/assert_gate_coverage.py", workflow=MULTILINE)
        self.assertEqual(code, 3, output)
        self.assertIn("ARGS ['.github/workflows']", output)
        self.assertIn("ARGS ['.github/workflows/ci.yml']", output)
        self.assertIn("ARGS ['--strict', 'extra']", output)  # a backslash continuation is one command
        self.assertIn("STEP_IF secrets/scan-pr-range", output)
        self.assertNotIn("SIDE EFFECT", output)  # lines that do not run the checker are not run
        self.assertIn("ARGS ['--after-comment']", output)  # a continuation inside a comment joins nothing
        self.assertNotIn("'#'", output)  # a trailing shell comment is not passed as arguments

    def test_refuses_any_line_it_cannot_reproduce(self):
        # Silently skipping such a line would let the recipe exit 0 while CI also runs it (Gitar,
        # code review), so any line that names the checker and is not a plain call refuses.
        script = ".github/scripts/assert_gate_coverage.py"
        for name, line in {
            "pipe": f"python3 {script} .github/workflows | cat",
            "prefix": f"cd sub && python3 {script} a",
            "env prefix": f"FOO=1 python3 {script} a",
            "mention": f"echo Checking {script}",
            "glob": f"python3 {script} .github/workflows/*.yml",
            "bad quote": f"python3 {script} 'a",
        }.items():
            with self.subTest(case=name):
                workflow = MULTILINE.replace(f"          python3 {script} .github/workflows\n", f"          {line}\n", 1)
                code, output = self.run_recipe(script, workflow=workflow)
                self.assertNotEqual(code, 3, output)
                self.assertIn("cannot reproduce", output)


if __name__ == "__main__":
    unittest.main()
