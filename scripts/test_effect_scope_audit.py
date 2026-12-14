#!/usr/bin/env python3
"""Check phase guard coverage and Observatory scopes at the hosted boundary."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "src" / "host_native.zig"
ABI = ROOT / "src" / "roc_platform_abi.zig"
PHASE_RULES = ROOT / "src" / "effect_phase.zig"

# Diagnostic annotations are themselves recorder input, rather than hosted
# work to be measured as a hosted effect. These are the only public boundary
# effects intentionally allowed to have a phase guard without EffectScope.
ALLOWLIST = {
    "hostedTraceMark",
    "hostedTraceBegin",
    "hostedTraceEnd",
    "hostedTraceEvent",
    "hostedTraceSampleI64",
    "hostedTraceSampleF64",
}

# The adapter reports a callback failure just before termination. It is not
# an effect the application can call or a callback with its own phase.
ADAPTER_EXPORTS = {"roc_app_report_error"}
SYSTEM_EXPORTS = {"roc_alloc", "roc_dealloc", "roc_realloc", "roc_dbg", "roc_expect_failed", "roc_crashed"}

# A capability boundary that refuses an effect records its scope through
# `refuseEffect`; the call it admits opens its own scope in the hosted body.
SCOPE_CALLS = ("EffectScope.begin(", "EffectScope.beginArgs(", "refuseEffect(")
GUARD = re.compile(r"\benforcePhase\((\.?[a-z]\w*)\)")
FUNCTION = re.compile(r"(?m)^fn\s+(\w+)\s*\(")
CALL = re.compile(r"(?<![\w.])([a-z]\w*)\(")


def code_only(source: str) -> str:
    """Blank Zig comments and strings while keeping source offsets."""
    excluded = r"""(?m)^[ \t]*\\\\[^\n]*|//[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"""
    return re.sub(excluded, lambda part: re.sub(r"[^\n]", " ", part[0]), source)


def closing_delimiter(code: str, opening: int) -> int:
    """Return the end of an already identified braced or parenthesized block."""
    left = code[opening]
    right = {"(": ")", "{": "}"}[left]
    depth = 1
    for offset in range(opening + 1, len(code)):
        if code[offset] == left:
            depth += 1
        elif code[offset] == right:
            depth -= 1
            if depth == 0:
                return offset
    raise ValueError(f"unclosed Zig block at offset {opening}")


def function_blocks(source: str) -> dict[str, str]:
    """Read top-level functions, including multiline hosted signatures."""
    code = code_only(source)
    functions = {}
    for match in FUNCTION.finditer(code):
        signature_end = closing_delimiter(code, match.end() - 1)
        opening = code.index("{", signature_end)
        return_type = code[signature_end + 1 : opening].rstrip()
        if re.search(r"\b(?:struct|union|enum|error)(?:\([^)]*\))?$", return_type):
            opening = code.index("{", closing_delimiter(code, opening) + 1)
        functions[match[1]] = code[opening : closing_delimiter(code, opening) + 1]
    return functions


def exported_functions(source: str) -> dict[str, list[str]]:
    """Map ABI symbols to every native function exported for them."""
    exports: dict[str, list[str]] = {}
    for target, symbol in re.findall(r'@export\(([^\n]+), \.\{ \.name = "(roc_\w+)" \}\);', source):
        exports.setdefault(symbol, []).extend(re.findall(r"&(\w+)", target))
    return exports


def reachable(functions: dict[str, str], start: str) -> set[str]:
    """Follow direct calls from a native export through its wrappers."""
    seen = set()
    pending = [start]
    while pending:
        name = pending.pop()
        if name in seen:
            continue
        seen.add(name)
        pending.extend(callee for callee in CALL.findall(functions[name]) if callee in functions)
    return seen


def guard_rules(body: str, functions: dict[str, str], keys: set[str]) -> set[str]:
    """Resolve direct rules and typed selectors for multiplexed effects."""
    found = set()
    for argument in GUARD.findall(body):
        if argument.startswith("."):
            found.add(argument[1:])
            continue
        assignment = re.search(rf"\bconst {argument}(?:: PhaseOperation)? = ([^;]+);", body)
        if assignment is None:
            raise ValueError(f"phase guard has no local operation binding: {argument}")
        selection = assignment[1]
        for helper in CALL.findall(selection):
            if helper in functions:
                selection += functions[helper]
        options = set(re.findall(r"\.(\w+)", selection)) & keys
        if not options:
            raise ValueError(f"phase guard selects no declared rule: {argument}")
        found.update(options)
    return found


class EffectScopeAudit(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = SOURCE.read_text()
        cls.functions = function_blocks(cls.source)

    def test_every_production_phase_guard_has_effect_scope(self):
        failures = []
        for name, body in self.functions.items():
            if not GUARD.search(body) or name in ALLOWLIST:
                continue
            if not any(call in body for call in SCOPE_CALLS):
                failures.append(name)
        self.assertEqual([], failures, "phase guards missing EffectScope or explicit allowlist")

    def test_allowlist_is_exact_and_still_guarded(self):
        for name in ALLOWLIST:
            self.assertIn(name, self.functions)
            self.assertRegex(self.functions[name], GUARD)
            self.assertNotIn("EffectScope.begin(", self.functions[name])

    def test_hosted_exports_reach_a_phase_rule(self):
        abi = ABI.read_text()
        declarations = abi.split("// Hosted Symbols", 1)[1].split("// Roc exports these symbols", 1)[0]
        exported = exported_functions(self.source)
        hosted = set(re.findall(r"^pub extern fn (roc_\w+)\(", declarations, re.MULTILINE))
        self.assertEqual(set(exported), hosted | SYSTEM_EXPORTS)
        self.assertLessEqual(ADAPTER_EXPORTS, hosted)
        keys = set(re.findall(r"^    \.(\w+) = rule\(", PHASE_RULES.read_text(), re.MULTILINE))
        covered = set()
        for symbol in sorted(hosted - ADAPTER_EXPORTS):
            self.assertTrue(exported[symbol], symbol)
            for entry in exported[symbol]:
                with self.subTest(symbol=symbol, entry=entry):
                    rules = set()
                    for function in reachable(self.functions, entry):
                        rules.update(guard_rules(self.functions[function], self.functions, keys))
                    self.assertTrue(rules, "hosted entry has no phase guard")
                    covered.update(rules)
        self.assertEqual(keys, covered, "every rule must be reached from a hosted entry")


if __name__ == "__main__":
    unittest.main()
