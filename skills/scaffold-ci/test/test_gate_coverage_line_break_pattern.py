"""Contract for the foreign-line-break detector: the matched set AND the source form.

The set is behavioural: exactly the C0 controls other than tab, LF and CR, plus DEL,
NEL and U+2028/U+2029 -- the characters a shell or str.splitlines() may treat as line
breaks that a "\n"-only reading misses. The form matters too: the character class must
be written with regex escapes (a raw pattern string), never embedded literal control
characters. Literal control characters in source are invisible in review, and CodeQL's
py/overly-large-range query flags literal-control character ranges as suspicious while
explicitly accepting escape-form ranges -- the shape this test pins (GH-C, 2026-11-28).
"""
import pathlib
import sys
import unittest

ASSET = pathlib.Path(__file__).resolve().parent.parent / "assets" / "assert_gate_coverage.py"
sys.path.insert(0, str(ASSET.parent))
import assert_gate_coverage as checker  # noqa: E402


DOCUMENTED_SET = (
    set(range(0x00, 0x09))  # C0 controls below TAB
    | {0x0B, 0x0C}  # vertical tab, form feed
    | set(range(0x0E, 0x20))  # C0 controls above CR
    | {0x7F, 0x85, 0x2028, 0x2029}  # DEL, NEL, line separator, paragraph separator
)

SURVEY_LIMIT = 0x3000  # every documented member is below U+2029; sweep the whole neighbourhood


class ForeignLineBreakPattern(unittest.TestCase):
    def test_pattern_is_written_with_escapes_not_literal_control_characters(self):
        pattern = checker._FOREIGN_LINE_BREAK.pattern
        offenders = [hex(ord(ch)) for ch in pattern if ord(ch) < 0x20 or ord(ch) == 0x7F]
        self.assertEqual(
            offenders,
            [],
            "the character class embeds literal control characters; write it with regex "
            "escapes in a raw string so the bounds are visible and CodeQL's escape-form "
            "exemption applies: " + ", ".join(offenders),
        )

    def test_matches_exactly_the_documented_foreign_line_break_set(self):
        matched = {cp for cp in range(SURVEY_LIMIT) if checker.has_foreign_line_break(chr(cp))}
        self.assertEqual(matched, DOCUMENTED_SET)

    def test_tab_lf_cr_and_printable_text_are_not_foreign(self):
        for cp in (0x09, 0x0A, 0x0D, 0x20, 0x41, 0x7E):
            self.assertFalse(checker.has_foreign_line_break(chr(cp)), hex(cp))


if __name__ == "__main__":
    unittest.main()
