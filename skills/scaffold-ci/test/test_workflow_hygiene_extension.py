"""Offline contracts for the repository extension seam in assert_workflow_hygiene.py.

A consumer that needs checks of its own (say, a deploy topology assertion) used to paste
them into its copy of the verbatim asset, so the copy could never match canonical again. The
seam is `.github/scripts/workflow_hygiene_extension.py`: it may only ADD failures, it runs after
every canonical check has already been decided, and an extension that cannot run fails closed.
Each case builds a mini repository and runs the shipped asset from inside it.
"""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

# HYGIENE_ASSET points the suite at another copy, so a red run on the pre-fix asset is one command.
ASSET = pathlib.Path(os.environ.get("HYGIENE_ASSET") or pathlib.Path(__file__).resolve().parents[1] / "assets" / "assert_workflow_hygiene.py").resolve()
CLEAN = "on:\n  pull_request:\npermissions:\n  contents: read\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n"
WRITE_ALL = CLEAN.replace("contents: read", "write-all").replace("permissions:\n  write-all", "permissions: write-all")


def run_hygiene(extension=None, workflow=CLEAN):
    """(exit code, output) of the asset over a one-workflow repo, optionally with an extension."""
    with tempfile.TemporaryDirectory(prefix="hygiene-extension-") as folder:
        repo = pathlib.Path(folder)
        files = {".github/workflows/ci.yml": workflow}
        if extension is not None:
            files[".github/scripts/workflow_hygiene_extension.py"] = extension
        for rel, content in files.items():
            path = repo / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8", newline="\n")
        env = {**os.environ, "PRIVILEGED_TRIGGER_NO_CHECKOUT": "", "TRUSTED_THIRD_PARTY_ACTIONS": ""}
        done = subprocess.run([sys.executable, str(ASSET)], cwd=repo, capture_output=True, text=True, env=env, timeout=120)
        return done.returncode, done.stdout + done.stderr


class ExtensionSeam(unittest.TestCase):
    def test_no_extension_is_unchanged(self):
        code, output = run_hygiene()
        self.assertEqual(code, 0, output)

    def test_workflow_violation_fails_with_the_extension_message(self):
        ext = "def workflow_violations(path, document):\n    return ['deploy topology is wrong'] if 'jobs' in document else []\n"
        code, output = run_hygiene(ext)
        self.assertEqual(code, 1, output)
        self.assertIn("::error file=.github/workflows/ci.yml::deploy topology is wrong", output.replace("\\", "/"))

    def test_repository_violation_fails_with_the_extension_message(self):
        ext = "def repository_violations():\n    return [('deploy/bicep/main.bicep', 'main.bicep does not exist')]\n"
        code, output = run_hygiene(ext)
        self.assertEqual(code, 1, output)
        self.assertIn("::error file=deploy/bicep/main.bicep::main.bicep does not exist", output)

    def test_clean_extension_passes_and_is_named(self):
        ext = "def repository_violations():\n    return []\n\ndef workflow_violations(path, document):\n    return []\n"
        code, output = run_hygiene(ext)
        self.assertEqual(code, 0, output)
        self.assertIn("workflow_hygiene_extension.py", output)

    def test_extension_is_registered_before_it_runs(self):
        # dataclasses and typing read sys.modules[__name__] at import.
        ext = ("import sys\nfrom dataclasses import dataclass\nassert sys.modules[__name__]\n\n@dataclass\nclass Finding:\n    text: str\n\n"
               "def workflow_violations(path, document):\n    return [Finding('dataclass ok').text]\n")
        code, output = run_hygiene(ext)
        self.assertEqual(code, 1, output)
        self.assertIn("dataclass ok", output)

    def test_extension_cannot_clear_a_canonical_failure(self):
        # Canonical results are decided before the extension loads, so even a module that
        # exits 0 at import cannot turn a write-all token into a pass.
        code, output = run_hygiene("import sys\nsys.exit(0)\n", WRITE_ALL)
        self.assertNotEqual(code, 0, output)
        self.assertIn("write-all", output)

    def test_extension_that_exits_fails_closed(self):
        code, output = run_hygiene("import sys\nsys.exit(0)\n")
        self.assertEqual(code, 2, output)
        self.assertIn("could not run", output)

    def test_extension_that_raises_fails_closed(self):
        code, output = run_hygiene("def workflow_violations(path, document):\n    raise RuntimeError('boom')\n")
        self.assertEqual(code, 2, output)
        self.assertIn("boom", output)

    def test_canonical_failure_outranks_a_broken_extension(self):
        # Exit-code precedence: 1 is a decided verdict, 2 is
        # "no verdict". A canonical violation is decided before the extension loads, so a broken
        # extension must not downgrade it to 2; the extension's own error is still printed.
        for ext in ("def workflow_violations(path, document):\n    raise RuntimeError('boom')\n",
                    "import sys\nsys.exit(0)\n", "X = 1\n"):
            with self.subTest(extension=ext):
                code, output = run_hygiene(ext, WRITE_ALL)
                self.assertEqual(code, 1, output)
                self.assertIn("write-all", output)
                self.assertIn("::error file=.github/scripts/workflow_hygiene_extension.py", output.replace("\\", "/"))

    def test_system_exit_from_a_hook_fails_closed(self):
        # SystemExit must not end the run, from a hook as well as at import, with a message or a code.
        for raised in ("SystemExit(0)", "SystemExit('bye')", "SystemExit(1)"):
            with self.subTest(raised=raised):
                code, output = run_hygiene(f"def workflow_violations(path, document):\n    raise {raised}\n")
                self.assertEqual(code, 2, output)
                self.assertIn("could not run", output)

    def test_keyboard_interrupt_is_not_swallowed(self):
        # The runner catches Exception and SystemExit, not BaseException: an interrupt must reach
        # the operator rather than be reported as "extension could not run".
        code, output = run_hygiene("def workflow_violations(path, document):\n    raise KeyboardInterrupt()\n")
        self.assertIn("KeyboardInterrupt", output)
        self.assertNotIn("could not run", output)
        self.assertNotIn(code, (0, 1, 2), output)

    def test_extension_defining_no_hook_fails_closed(self):
        code, output = run_hygiene("X = 1\n")
        self.assertEqual(code, 2, output)
        self.assertIn("defines neither", output)


if __name__ == "__main__":
    unittest.main()
