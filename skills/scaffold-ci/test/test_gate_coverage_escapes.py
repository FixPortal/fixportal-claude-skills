"""Escapes found by code review on assert_gate_coverage.py, each reproduced before it was fixed.

Every case builds a mini repository and runs the shipped asset the way CI does. The review policy tiers
only `.github/workflows/**` HIGH, so exit 0 means the checker did not discover the script the step runs
(an escape), and exit 1 naming the path means it required that script to be tiered HIGH. A control per
group keeps the accepted shape accepted. Over-approximation (extra HIGH requirements) is accepted by
design and is not asserted here.
"""
import ast
import pathlib
import sys
import unittest

ASSET = pathlib.Path(__file__).resolve().parent.parent / "assets" / "assert_gate_coverage.py"
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
sys.path.insert(0, str(ASSET.parent))
import assert_gate_coverage as checker  # noqa: E402
from test_gate_coverage_consumer_review import gate_yaml, run_gate  # noqa: E402


def step(run, working_directory=None):
    """One feeder step; `run` may be several lines."""
    lines = run.splitlines()
    head = f"      - working-directory: {working_directory}\n        run: " if working_directory else "      - run: "
    if len(lines) == 1:
        return head + lines[0] + "\n"
    return head + "|\n" + "".join(f"          {line}\n" for line in lines)


class DiscoveryEscapes(unittest.TestCase):
    def refused(self, files, body, needle="not tiered HIGH"):
        code, output = run_gate(files, gate_yaml(body))
        self.assertNotEqual(code, 0, f"the gate accepted a script it should have required HIGH: {output}")
        self.assertIn(needle, output)
        return output

    def accepted(self, files, body):
        code, output = run_gate(files, gate_yaml(body))
        self.assertEqual(code, 0, output)

    # A1: patterns belong to the command that supplies them.
    def test_a1_a_glob_in_another_command_does_not_narrow_pytest(self):
        files = {"tests/test_api.py": "def test_x(): pass"}
        for run in ("pytest tests && echo 'release-*'", "pytest tests; echo '*slow*'", "pytest tests && tar -czf r.tgz *.xml"):
            with self.subTest(run=run):
                self.refused(files, step(run), "tests/test_api.py")

    def test_a1_unittest_pattern_does_not_narrow_pytest(self):
        files = {"tests/test_smoke.py": "x = 1", "checks/spec_a.py": "x = 1"}
        out = self.refused(files, step("pytest tests; python -m unittest discover -s checks -p 'spec_*.py'"), "tests/test_smoke.py")
        self.assertIn("checks/spec_a.py", out)

    # A2: a pytest node id names its module before the `::`.
    def test_a2_pytest_node_id_resolves_its_module(self):
        files = {"tests/test_api.py": "def test_health(): pass"}
        self.refused(files, step("pytest tests/test_api.py::test_health"), "tests/test_api.py")

    # A3: `unittest discover` starts at `.` without -s.
    def test_a3_unittest_discover_defaults_to_the_working_directory(self):
        files = {"test_quality.py": "x = 1"}
        for run in ("python -m unittest discover", "python3 -m unittest discover -p 'test*.py'"):
            with self.subTest(run=run):
                self.refused(files, step(run), "test_quality.py")

    def test_a3_an_explicit_start_directory_is_still_honoured(self):
        files = {"test_quality.py": "x = 1", "checks/test_other.py": "x = 1"}
        out = self.refused(files, step("python -m unittest discover -s checks"), "checks/test_other.py")
        self.assertNotIn("  test_quality.py", out)

    # Code review: `-k` filters test names and takes a value, so it is not a start directory.
    def test_review_unittest_k_option_is_not_a_start_directory(self):
        files = {"test_smoke.py": "x = 1"}
        for run in ("python -m unittest discover -k smoke", "python -m unittest discover -p 'test*.py' -k smoke"):
            with self.subTest(run=run):
                self.refused(files, step(run), "test_smoke.py")

    # Code review: a shell token appended to `words` (`\npm` parses to `npm`) has no span of its own.
    def test_review_an_escaped_package_manager_token_does_not_crash_and_still_follows_hooks(self):
        files = {"package.json": '{"scripts":{"preinstall":"node scripts/pre.js"}}', "scripts/pre.js": "x = 1"}
        for run in ("\\npm ci", "\\npm ci --ignore-scripts"):
            with self.subTest(run=run):
                code, output = run_gate(files, gate_yaml(step(run)))
                self.assertNotIn("Traceback", output)
                # An escape is quotation information the tokenizer loses, so no suppression flag is trusted on that
                # line (code review): hooks are followed with or without the flag.
                self.assertNotEqual(code, 0, output)

    # Code review: unittest also takes the pattern positionally (`discover checks 'spec_*.py'`).
    def test_review_unittest_positional_pattern_filters_its_start_directory(self):
        files = {"checks/spec_a.py": "x = 1", "checks/helper.py": "x = 1"}
        policy = '{"version":1,"high":[".github/workflows/**","checks/spec_a.py"],"low":[]}'
        code, output = run_gate(files, gate_yaml(step("python -m unittest discover checks 'spec_*.py'")), policy)
        self.assertEqual(code, 0, output)

    # Code review: `--durations N` takes a value, so N is not the start directory or the pattern.
    def test_review_unittest_durations_value_is_not_a_positional(self):
        files = {"tests/test_api.py": "x = 1"}
        self.refused(files, step("python3 -m unittest discover --durations 5 tests* 'test_*.py'"), "tests/test_api.py")

    # Code review: `-m` is only a Python module launcher in a Python command (git commit -m is a message).
    def test_review_git_commit_message_option_is_not_a_python_module(self):
        for run in ("cd web && git commit -m release", "cd web && docker run -m 512m img"):
            with self.subTest(run=run):
                code, output = run_gate({}, gate_yaml(step(run)))
                self.assertEqual(code, 0, output)

    # Review of consumer re-syncs.
    def test_review_echo_unittest_is_not_a_discovery_root(self):
        files = {"test_smoke.py": "x = 1"}
        for run in ("echo unittest discover", "git log --grep unittest discover"):
            with self.subTest(run=run):
                self.accepted(files, step(run))
        self.refused(files, step("python -m unittest discover"), "test_smoke.py")
        self.refused(files, step("python3.12 -m unittest discover"), "test_smoke.py")

    # Review of consumer re-syncs: free-threaded and debug interpreter names launch the same runner.
    def test_review_free_threaded_interpreter_names_are_python_launches(self):
        files = {"test_smoke.py": "x = 1", "qa/quality.py": "x = 1"}
        for name in ("python3.13t", "python3.13t.exe", "python3.13td", "python3.13d", "pythonw"):
            with self.subTest(name=name):
                self.refused(files, step(f"{name} -m unittest discover"), "test_smoke.py")
                self.refused(files, step(f"cd qa && {name} -m quality"), "directory change")
        self.accepted(files, step("echo python3.13t unittest discover"))

    # Review of a consumer re-sync: a command that only prints or searches its arguments launches nothing.
    def test_review_printing_a_python_launch_is_not_a_launch(self):
        files = {"test_smoke.py": "x = 1", "qa/quality.py": "x = 1"}
        for run in ("echo python3 -m unittest discover", "printf '%s' python3 -m unittest discover", "git log --grep python3 -m unittest discover",
                    "FOO=1 echo python3 -m unittest discover", "env echo python3 -m unittest discover", "time echo python3 -m unittest discover",
                    "command echo python3 -m unittest discover", "env FOO=1 command printf x python3 -m unittest discover"):
            with self.subTest(run=run):
                self.accepted(files, step(run))
        self.accepted(files, step("cd qa && echo python3 -m quality"))
        # Real launches, including wrappers this checker does not know, stay recognised.
        for run in ("python3 -m unittest discover", "env python3 -m unittest discover", "FOO=1 python3 -m unittest discover",
                    "poetry run python -m unittest discover", "xvfb-run -a python3 -m unittest discover"):
            with self.subTest(run=run):
                self.refused(files, step(run), "test_smoke.py")
        self.refused(files, step("cd qa && poetry run python -m quality"), "directory change")

    # A git subcommand that runs its arguments is a launch, and `env` options and a wrapper's path do not hide
    # the command word.
    def test_review_git_bisect_run_and_env_options_are_read_by_the_command_word(self):
        files = {"test_smoke.py": "x = 1"}
        for run in ("git bisect run python3 -m unittest discover", "git -c core.pager=cat bisect run python3 -m unittest discover"):
            with self.subTest(run=run):
                self.refused(files, step(run), "test_smoke.py")
        for run in ("git log --grep python3 -m unittest discover", "git -c core.pager=cat log --grep python3 -m unittest discover",
                    "env -i echo python3 -m unittest discover", "env -u FOO echo python3 -m unittest discover",
                    "/usr/bin/env echo python3 -m unittest discover", "/usr/bin/env -i FOO=1 printf x python3 -m unittest discover"):
            with self.subTest(run=run):
                self.accepted(files, step(run))
        for run in ("env -i python3 -m unittest discover", "env -u FOO python3 -m unittest discover", "/usr/bin/env python3 -m unittest discover"):
            with self.subTest(run=run):
                self.refused(files, step(run), "test_smoke.py")

    # `env -S '<command line>'` splits its operand into a command, so the words after it are not known to be printed.
    def test_review_env_split_string_is_not_a_printing_command(self):
        files = {"qa/test.py": "x = 1", "test_smoke.py": "x = 1"}
        self.refused(files, step("cd qa && env -S python3 -m test"), "directory change")
        self.refused(files, step("env -S echo python3 -m unittest discover"), "test_smoke.py")

    # A `#` starts a comment only at the start of a word. Literal `run: |` bodies reach the tokenizer without the
    # single-line comment strip, so the shell rule itself is tested, and directly on the tokenizer output.
    def test_review_an_in_word_hash_is_not_a_comment(self):
        files = {"package.json": '{"scripts":{"postinstall":"node scripts/check.js"}}', "scripts/check.js": "x = 1", "test_smoke.py": "x = 1"}
        for run in ("true\nnpm ci --ignore-scripts --user-agent=ci#build --ignore-scripts=false",
                    "true\nnpm ci --ignore-scripts --user-agent 'a #b' --ignore-scripts=false"):
            with self.subTest(run=run):
                self.refused(files, step(run), "scripts/check.js")
        self.refused(files, step("true\nenv LABEL=ci\\ #build python3 -m unittest discover"), "test_smoke.py")
        self.accepted(files, step("true\nnpm ci --ignore-scripts # --ignore-scripts=false"))
        for line, expected in (("npm ci --user-agent=ci#build --ignore-scripts=false", [["npm", "ci", "--user-agent=ci#build", "--ignore-scripts=false"]]),
                               ("npm ci # --ignore-scripts=false", [["npm", "ci"]]),
                               ("npm ci;# note", [["npm", "ci"]]),
                               ("echo 'a #b' \"c #d\"", [["echo", "a #b", "c #d"]]),
                               ("env LABEL=ci\\ #build python3 -m x", [["env", "LABEL=ci #build", "python3", "-m", "x"]])):
            with self.subTest(line=line):
                self.assertEqual(checker.shell_commands(line), expected)

    # A top-level name defined twice is silently shadowed by the later definition, for every caller of the earlier
    # one. A shell `strip_comment` beside the YAML one once changed about thirty callers this way.
    def test_no_top_level_name_is_defined_twice_and_the_yaml_comment_strip_is_unchanged(self):
        tree = ast.parse(ASSET.read_text(encoding="utf-8"))
        names = [node.name for node in tree.body if isinstance(node, (ast.FunctionDef, ast.ClassDef))]
        self.assertEqual(sorted({name for name in names if names.count(name) > 1}), [])
        # The job/needs grammar cuts a line at the first `#`, wherever it is.
        self.assertEqual(checker.strip_comment("needs: [a] #x#y"), "needs: [a] ")
        self.assertEqual(checker.strip_comment("x#y z"), "x")
        # This mirror nests the skill under skills/, one level deeper than the canonical home.
        copy = ASSET.parents[3] / ".github" / "scripts" / "assert_gate_coverage.py"
        self.assertEqual(copy.read_bytes().replace(b"\r\n", b"\n"), ASSET.read_bytes().replace(b"\r\n", b"\n"))

    def test_review_quotes_make_the_suppression_flag_untrusted(self):
        files = {"package.json": '{"scripts":{"postinstall":"node scripts/check.js"}}', "scripts/check.js": "x = 1"}
        for run in ("npm ci --ignore-scripts --user-agent '>' --ignore-scripts=false", "npm ci --ignore-scripts --user-agent \\> --ignore-scripts=false"):
            with self.subTest(run=run):
                self.refused(files, step(run), "scripts/check.js")
        self.accepted(files, step("npm ci --ignore-scripts"))

    # Code review: a Windows-style interpreter path still launches a repository module.
    def test_review_windows_style_python_paths_are_still_python_launches(self):
        files = {"qa/quality.py": "x = 1"}
        for run in ("cd qa && .venv\\Scripts\\python -m quality", "cd qa && '%LOCALAPPDATA%\\Programs\\Python\\Python312\\python.exe' -m quality",
                    "cd qa && C:/Python312/python.exe -m quality", "cd qa && .venv/bin/python3.12 -m quality"):
            with self.subTest(run=run):
                self.refused(files, step(run), "directory change")

    # Code review: flags belong to the parsed invocation, never to a raw-word occurrence count.
    def test_review_npm_flags_follow_the_parsed_command_not_the_raw_word_count(self):
        files = {"package.json": '{"scripts":{"postinstall":"node scripts/check.js"}}', "scripts/check.js": "x = 1"}
        for run in ("n\\pm ci --ignore-scripts; npm ci", "npm ci --ignore-scripts; n\\pm ci", "n\\pm ci; n\\pm ci --ignore-scripts"):
            with self.subTest(run=run):
                self.refused(files, step(run), "scripts/check.js")

    # Code review: a pytest target glob is a target, never a filename filter for another target.
    def test_review_a_pytest_target_glob_does_not_filter_other_targets(self):
        files = {"checks_unit/test_api.py": "x = 1"}
        self.refused(files, step("pytest checks*"), "checks_unit/test_api.py")

    def test_review_an_always_skipped_composite_step_with_uppercase_hex_is_refused(self):
        action = ("name: x\nruns:\n  using: composite\n  steps:\n    - if: ${{ '0X10' == 0 }}\n      shell: bash\n      run: exit 1\n")
        policy = '{"version":1,"high":[".github/workflows/**",".github/actions/**"],"low":[]}'
        code, output = run_gate({".github/actions/x/action.yml": action}, gate_yaml("      - uses: ./.github/actions/x\n"), policy)
        self.assertNotEqual(code, 0, output)
        self.assertIn("always-skipped", output)

    # A4/A5: a recognised invocation counts even when its target does not resolve from the original directory.
    def test_a4_cd_then_pytest_is_refused_on_purpose(self):
        files = {"app/tests/test_a.py": "x = 1"}
        for run in ("cd app\npytest tests", "cd zzz\npytest tests", "cd app && pytest tests"):
            with self.subTest(run=run):
                self.refused(files, step(run), "directory change")

    def test_a5_cd_then_python_module_is_refused(self):
        files = {"qa/quality.py": "x = 1"}
        self.refused(files, step("cd qa && python3 -m quality"), "directory change")

    def test_a5_working_directory_resolves_the_module_normally(self):
        files = {"qa/quality.py": "x = 1"}
        self.refused(files, step("python3 -m quality", "qa"), "qa/quality.py")

    # A6: a dotted working directory is the same package.
    def test_a6_dotted_working_directory_finds_the_package(self):
        files = {"web/package.json": '{"scripts":{"lint":"node scripts/lint.js"}}', "web/scripts/lint.js": "x = 1"}
        for wd in ("web", "./web", "./web/"):
            with self.subTest(wd=wd):
                self.refused(files, step("npm run lint", wd), "web/scripts/lint.js")

    # A8: a shell token with punctuation but no whitespace is one path.
    def test_a8_punctuated_path_tokens_are_kept(self):
        for name, run in (("scripts/check,fast.py", "python 'scripts/check,fast.py'"),
                          ("scripts/check(quick).py", 'python3 "scripts/check(quick).py"')):
            with self.subTest(name=name):
                self.refused({name: "x = 1"}, step(run), name)

    # A9: a single-segment glob expands.
    def test_a9_pytest_glob_without_a_slash_expands(self):
        self.refused({"test_smoke.py": "x = 1"}, step("pytest test_*.py"), "test_smoke.py")

    # A10: a redirect target is not an npm flag.
    def test_a10_redirect_target_is_not_an_npm_flag(self):
        files = {"package.json": '{"scripts":{"preinstall":"node scripts/pre.js"}}', "scripts/pre.js": "x = 1"}
        for run in ("npm ci > --ignore-scripts", "npm ci 2>--ignore-scripts"):
            with self.subTest(run=run):
                self.refused(files, step(run), "scripts/pre.js")

    def test_a10_a_real_ignore_scripts_flag_still_skips_hooks(self):
        files = {"package.json": '{"scripts":{"preinstall":"node scripts/pre.js"}}', "scripts/pre.js": "x = 1"}
        self.accepted(files, step("npm ci --ignore-scripts"))

    # Code review: a flag or a pattern belongs to ITS command occurrence, not the first command naming the word.
    def test_review_a_later_npm_command_does_not_inherit_an_earlier_ignore_scripts(self):
        files = {"package.json": '{"scripts":{"preinstall":"node scripts/pre.js"}}', "scripts/pre.js": "x = 1"}
        for run in ("npm ci --ignore-scripts; npm ci", "npm ci --ignore-scripts && npm install", "npm ci; npm ci --ignore-scripts"):
            with self.subTest(run=run):
                self.refused(files, step(run), "scripts/pre.js")

    def test_review_every_npm_command_with_the_flag_still_skips_the_hooks(self):
        files = {"package.json": '{"scripts":{"preinstall":"node scripts/pre.js"}}', "scripts/pre.js": "x = 1"}
        self.accepted(files, step("npm ci --ignore-scripts && npm install --ignore-scripts"))

    def test_review_a_repeated_target_keeps_the_pattern_of_each_command(self):
        files = {"checks/test_a.py": "x = 1", "checks/spec_b.py": "x = 1"}
        out = self.refused(files, step("python -m unittest discover -s checks -p 'spec_*.py'; python -m unittest discover -s checks -p 'test_*.py'"), "checks/test_a.py")
        self.assertIn("checks/spec_b.py", out)

    # A11: `npm restart` without a restart script runs prerestart and the stop/start hooks.
    def test_a11_npm_restart_fallback_keeps_the_outer_hooks(self):
        files = {"package.json": '{"scripts":{"prerestart":"node scripts/pr.js","start":"node app.js"}}',
                 "scripts/pr.js": "x = 1", "app.js": "x = 1"}
        self.refused(files, step("npm restart"), "scripts/pr.js")


class FeederStepReading(unittest.TestCase):
    """A12: a step's `run`, `uses`, `if` and `id` are read from the step mapping, not from the first `run:` line."""

    def test_a12_with_before_uses_and_an_input_named_run_still_reads_the_step_condition(self):
        body = ("      - with:\n          run: x\n        uses: actions/checkout@v4\n"
                "        if: github.event_name == 'push'\n        id: s\n")
        code, output = run_gate({}, gate_yaml(body))
        self.assertNotEqual(code, 0, output)
        self.assertIn("can skip it on a healthy run", output)

    def test_a12_the_control_orders_are_refused_too(self):
        for label, body in (
            ("uses first", "      - uses: actions/checkout@v4\n        with:\n          run: x\n        if: github.event_name == 'push'\n        id: s\n"),
            ("input named foo", "      - with:\n          foo: x\n        uses: actions/checkout@v4\n        if: github.event_name == 'push'\n        id: s\n"),
        ):
            with self.subTest(label):
                code, output = run_gate({}, gate_yaml(body))
                self.assertNotEqual(code, 0, output)
                self.assertIn("can skip it on a healthy run", output)

    def test_a12_an_action_input_named_if_is_still_not_a_step_condition(self):
        body = "      - with:\n          run: x\n          if: github.event_name == 'push'\n        uses: actions/checkout@v4\n"
        code, output = run_gate({}, gate_yaml(body))
        self.assertEqual(code, 0, output)


def run_gate_directory(workflows, extra_env=None):
    """(exit code, output) of the asset over a workflow DIRECTORY holding `workflows` (name -> text)."""
    import os
    import subprocess
    import tempfile
    from test_gate_coverage_consumer_review import ASSET, POLICY_WORKFLOWS
    with tempfile.TemporaryDirectory(prefix="gate-escapes-") as folder:
        repo = pathlib.Path(folder)
        (repo / ".claude").mkdir()
        (repo / ".claude" / "review-policy.json").write_text(POLICY_WORKFLOWS, encoding="utf-8")
        directory = repo / ".github" / "workflows"
        directory.mkdir(parents=True)
        for name, text in workflows.items():
            (directory / name).write_text(text, encoding="utf-8")
        env = {**os.environ, "GATE_EXEMPT": "", "GATE_CONDITIONAL_EXEMPT": "", "GATE_FILE_EXEMPT": "", "GATE_STEP_EXEMPT": "", "GATE_STEP_IF_EXEMPT": "", **(extra_env or {})}
        done = subprocess.run([sys.executable, "-S", str(ASSET), str(directory)], capture_output=True, text=True, env=env, timeout=120)
        return done.returncode, done.stdout + done.stderr


class StepIfExemptScope(unittest.TestCase):
    """A14: a GATE_STEP_IF_EXEMPT entry is `<job>/<step id>` with no workflow, so it must not silently exempt two files."""
    PUBLISH = "      - id: publish\n        if: github.event_name == 'push'\n        run: echo publish\n"
    PLAIN = "      - id: publish\n        run: echo publish\n"
    EXEMPT = {"GATE_STEP_IF_EXEMPT": "build/publish"}

    def test_a14_one_entry_exempting_the_same_step_in_two_workflows_is_refused(self):
        code, output = run_gate_directory({"a.yml": gate_yaml(self.PUBLISH), "b.yml": gate_yaml(self.PUBLISH)}, self.EXEMPT)
        self.assertNotEqual(code, 0, output)
        self.assertIn("build/publish", output)
        self.assertIn("2 workflows", output)

    def test_a14_the_entry_still_works_when_only_one_workflow_needs_it(self):
        code, output = run_gate_directory({"a.yml": gate_yaml(self.PUBLISH), "b.yml": gate_yaml(self.PLAIN)}, self.EXEMPT)
        self.assertEqual(code, 0, output)

    def test_a14_without_the_entry_both_are_refused(self):
        code, output = run_gate_directory({"a.yml": gate_yaml(self.PUBLISH), "b.yml": gate_yaml(self.PLAIN)})
        self.assertNotEqual(code, 0, output)


def load_asset():
    import importlib.util
    import os
    path = pathlib.Path(os.environ.get("GATE_COVERAGE_ASSET") or pathlib.Path(__file__).resolve().parents[1] / "assets" / "assert_gate_coverage.py")
    spec = importlib.util.spec_from_file_location("gate_asset_under_test", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RunnerNumberConversion(unittest.TestCase):
    """A13: the runner converts a string operand with a leading sign or a 0x/0o prefix to a number."""

    @classmethod
    def setUpClass(cls):
        cls.asset = load_asset()

    def test_a13_signed_and_hex_strings_compare_as_the_runner_does(self):
        # Each comparison is FALSE on the runner, so the step skips on a healthy run and must not read as unconditional.
        for condition in ("${{ '+0' != 0 && !cancelled() }}", "${{ ('0x10' != 16) && !cancelled() }}",
                          "${{ '-0' != 0 && !cancelled() }}", "${{ ' 0o10 ' != 8 && !cancelled() }}"):  # the last is UNKNOWN, never folded
            with self.subTest(condition=condition):
                self.assertFalse(self.asset.step_runs_unconditionally(condition))

    def test_a13_a_genuinely_unequal_comparison_still_folds_true(self):
        for condition in ("${{ '+1' != 0 && !cancelled() }}", "${{ always() && !cancelled() }}"):
            with self.subTest(condition=condition):
                self.assertTrue(self.asset.step_runs_unconditionally(condition))

    def test_a13_equality_helper(self):
        equal = self.asset.github_equal
        self.assertIs(equal("+0", 0.0), True)
        self.assertIs(equal("0x10", 16.0), True)
        self.assertIs(equal("1e2", 100.0), True)
        # The runner parses hex with a lowercase `0x` and Int32.TryParse(AllowHexSpecifier): 0x80000000..0xFFFFFFFF
        # are negative (two's complement) and anything past eight digits is NaN (ExpressionUtility.ParseNumber).
        self.assertIs(equal("0x80000000", -2147483648.0), True)
        self.assertIs(equal("0xFFFFFFFF", -1.0), True)
        self.assertIs(equal("0x7fffffff", 2147483647.0), True)
        self.assertIs(equal("0x100000000", 4294967296.0), False)
        self.assertIs(equal("0X10", 16.0), False)
        self.assertIs(equal("abc", 1.0), False)
        self.assertIs(equal("+", 0.0), False)
        # ParseNumber has only lowercase 0x and 0o (ExpressionUtility.cs), so uppercase, binary and signed hex are
        # definitely NaN: the comparison is false, not unknown (code review).
        for invalid in ("0X10", "-0x10", "0b11", "0B11", "0O10", "0x", "0xg"):
            with self.subTest(invalid=invalid):
                self.assertIs(equal(invalid, 8.0), False)
        self.assertIs(equal("0o10", 8.0), True)
        self.assertIs(equal("0o17777777777", 2147483647.0), True)
        self.assertIs(equal("0o20000000000", -2147483648.0), True)
        self.assertIs(equal("0o40000000000", 4294967296.0), False)
        # Observed with [double]::TryParse(AllowLeadingSign|AllowDecimalPoint|AllowExponent, InvariantCulture): NaN and
        # Infinity parse in any case with an optional sign, and Inf/inf/-inf/the infinity glyph do not. Every one is
        # determinate, so none is UNKNOWN (code review: a NaN comparison is false, never unknown).
        for nan in ("NaN", "nan", "-NaN", "+nan"):
            with self.subTest(nan=nan):
                self.assertIs(equal(nan, 0.0), False)
                self.assertIs(equal(nan, float("nan")), False)
        self.assertIs(equal("Infinity", float("inf")), True)
        self.assertIs(equal("-infinity", float("-inf")), True)
        self.assertIs(equal("Infinity", 8.0), False)
        # re.IGNORECASE alone also folds U+0130 and U+0131 onto i; the runner compares ordinally (code review).
        for variant in ("İnfinity", "ınfinity", "İNFINITY"):
            with self.subTest(variant=variant):
                self.assertIs(equal(variant, float("inf")), False)
        for invalid in ("Inf", "inf", "-inf", "∞"):
            with self.subTest(invalid=invalid):
                self.assertIs(equal(invalid, float("inf")), False)


if __name__ == "__main__":
    unittest.main()
