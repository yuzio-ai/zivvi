#!/usr/bin/env python3
"""Report Swift UI literal candidates in the working tree compared with a Git baseline."""
import argparse
from collections import Counter
from dataclasses import dataclass
from difflib import SequenceMatcher
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
TOKEN = re.compile(r'//|/\*|(?P<hashes>#*)(?P<quote>"""|")|(?P<regex>#+)/')
INTERPOLATION_TOKEN = re.compile(TOKEN.pattern + r"|[()]")
ARGUMENT_TOKEN = re.compile(r"[()\[\]{},]")
DIGITS = r"[0-9][0-9_]*"
HEX_DIGITS = r"[0-9a-fA-F][0-9a-fA-F_]*"
NUMBER = (
    rf"[-+]?(?:0x{HEX_DIGITS}(?:(?:\.{HEX_DIGITS})?[pP][-+]?{DIGITS})?"
    r"|0b[01][01_]*|0o[0-7][0-7_]*"
    rf"|(?:{DIGITS}(?:\.{DIGITS})?|\.{DIGITS})(?:[eE][-+]?{DIGITS})?)"
)
COLOR = re.compile(
    r"\b(?:NSColor|Color)\s*\(\s*(?:\.\w+\s*,\s*)?"
    r"(?:red|srgbRed|calibratedRed|displayP3Red|white|calibratedWhite)\s*:\s*"
    + NUMBER + r"(?=\s*[,\)])"
)
FONT = re.compile(
    r"(?:\.font\s*\(\s*\.system\s*\(\s*size|"
    r"\bFont\s*\.\s*system\s*\(\s*size|"
    r"\bNSFont\s*\.\s*(?:systemFont|monospaced(?:Digit)?SystemFont)\s*\(\s*ofSize)"
    r"\s*:\s*" + NUMBER + r"(?![\d.])(?=\s*[,\)])"
)
ICON = re.compile(r"\b(?P<type>Image|NSImage|Label|Button|Menu)\s*\(")
ICON_ARGUMENT = {
    "Image": "systemName", "NSImage": "systemSymbolName",
    "Label": "systemImage", "Button": "systemImage", "Menu": "systemImage",
}
REASONS = {
    "literal-color": "Check for an existing semantic color or a specialized surface.",
    "fixed-font": "Check whether the role should follow the app typography presets.",
    "system-icon": "Check the Lightning icon catalog and the native-control contract.",
}


def skip_token(source, match):
    start = match.end()
    if match.group() == "//":
        newline = source.find("\n", start)
        return len(source) if newline < 0 else newline
    if match.group() == "/*":
        depth = 1
        for delimiter in re.finditer(r"/\*|\*/", source[start:]):
            depth += 1 if delimiter.group() == "/*" else -1
            if depth == 0:
                return start + delimiter.end()
        return len(source)
    if match["regex"]:
        end = "/" + match["regex"]
        close = source.find(end, start)
        while close >= 0:
            escape_start = close
            while escape_start > start and source[escape_start - 1] == "\\":
                escape_start -= 1
            if (close - escape_start) % 2 == 0:
                return close + len(end)
            close = source.find(end, close + len(end))
        return len(source)

    end = match["quote"] + match["hashes"]
    escape = "\\" + match["hashes"]
    while start < len(source):
        if source.startswith(end, start):
            return start + len(end)
        if source.startswith(escape, start):
            following = start + len(escape)
            if source.startswith("(", following):
                start = skip_interpolation(source, following + 1)
            else:
                start = following + 1
        else:
            start += 1
    return len(source)


def skip_interpolation(source, start):
    depth = 1
    while match := INTERPOLATION_TOKEN.search(source, start):
        if match.group() in ("(", ")"):
            depth += 1 if match.group() == "(" else -1
            if depth == 0:
                return match.end()
            start = match.end()
        else:
            start = skip_token(source, match)
    return len(source)


def mask_literals(source, *, keep_values=False):
    """Blank comments and optionally literals, preserving line numbers and offsets."""
    result = []
    start = 0
    while match := TOKEN.search(source, start):
        result.append(source[start:match.start()])
        start = skip_token(source, match)
        span = source[match.start():start]
        if not keep_values or match.group() in ("//", "/*"):
            span = re.sub(r"[^\n]", " ", span)
        result.append(span)
    result.append(source[start:])
    return "".join(result)


def arguments(code, start):
    """Yield top-level argument spans, preserving nested calls and closure arguments."""
    depth = 0
    for match in ARGUMENT_TOKEN.finditer(code, start):
        char = match.group()
        position = match.start()
        if char in "([{":
            depth += 1
        elif char == ")" and depth == 0:
            yield position
            return
        elif char in ")]}":
            depth -= 1
        elif char == "," and depth == 0:
            yield position


@dataclass(frozen=True)
class Finding:
    path: str
    line: int
    rule: str
    signature: str

    @property
    def key(self):
        return self.path, self.rule, self.signature

    @property
    def assessment(self):
        if self.key == (
            "Zivvi/DesignSystem/LightningIcons.swift", "system-icon", "Image: fallbackSystemName"
        ):
            return "known", "Central fallback for names outside the Lightning catalog."
        if self.path == "Zivvi/DesignSystem/ZivviTheme.swift" and self.rule == "literal-color":
            return "definition", "Color is declared at the semantic theme source."
        return "review", REASONS[self.rule]


def findings(path, source):
    code = mask_literals(source)
    for rule, pattern in (("literal-color", COLOR), ("fixed-font", FONT)):
        for match in pattern.finditer(code):
            start = match.start()
            opening = code.rfind("(", start, match.end())
            ends = list(arguments(code, opening + 1))
            stop = ends[-1] + 1 if ends else match.end()
            signature = "".join(code[start:stop].split())
            yield Finding(path, code.count("\n", 0, start) + 1, rule, signature)

    icons = list(ICON.finditer(code))
    if not icons:
        return
    without_comments = mask_literals(source, keep_values=True)
    for match in icons:
        icon_type = match["type"]
        start = match.end()
        for stop in arguments(code, start):
            arg = re.match(r"\s*(?P<label>" + ICON_ARGUMENT[icon_type] + r")\s*:", code[start:stop])
            if arg:
                value_start = start + arg.end()
                # Retain the actual symbol even though its literal is masked for scanning.
                value = " ".join(without_comments[value_start:stop].split())
                yield Finding(path, code.count("\n", 0, start + arg.start("label")) + 1,
                              "system-icon", f"{icon_type}: {value}")
                break
            start = stop + 1


def compare(path, before, current):
    prior = list(findings(path, before))
    active = list(findings(path, current))
    if not prior or before == current:
        return [(item, bool(prior)) for item in active]

    # Match intact lines first so a new duplicate above an old call is
    # reported at the inserted line, even though the call signatures agree.
    def comparable_lines(source):
        return ["".join(line.split()) for line in mask_literals(source, keep_values=True).splitlines()]

    matcher = SequenceMatcher(None, comparable_lines(before), comparable_lines(current), autojunk=False)
    line_map = {new + offset + 1: old + offset + 1 for old, new, size in matcher.get_matching_blocks()
                for offset in range(size)}
    by_line = Counter((item.line, item.key) for item in prior)
    remaining = Counter(item.key for item in prior)
    on_intact_line = set()
    for index, item in enumerate(active):
        anchor = line_map.get(item.line), item.key
        if by_line[anchor]:
            by_line[anchor] -= 1
            remaining[item.key] -= 1
            on_intact_line.add(index)

    classified = []
    for index, item in enumerate(active):
        existing = index in on_intact_line
        if not existing and remaining[item.key]:
            remaining[item.key] -= 1
            existing = True
        classified.append((item, existing))
    return classified


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True, encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default="HEAD", help="Git revision to compare against (default: HEAD)")
    parser.add_argument("paths", nargs="*", help="Limit to files or directories inside Zivvi/")
    args = parser.parse_args()
    roots = tuple(Path(path).parts for path in (args.paths or ["Zivvi"]))
    if any(not root or root[0] != "Zivvi" or ".." in root for root in roots):
        parser.error("paths must be relative to the repository root and inside Zivvi/")

    def in_scope(path):
        parts = Path(path).parts
        return (path.endswith(".swift") and not path.endswith((".generated.swift", ".g.swift"))
                and any(parts[:len(root)] == root for root in roots))

    try:
        revision = git("rev-parse", "--verify", "--end-of-options", args.baseline + "^{commit}").strip()
        baseline_paths = {path for path in git("ls-tree", "-rz", "--name-only", revision, "--", "Zivvi").split("\0")
                          if in_scope(path)}
        working_paths = {path.relative_to(ROOT).as_posix() for path in (ROOT / "Zivvi").rglob("*.swift")
                         if in_scope(path.relative_to(ROOT).as_posix())}
        if not working_paths and not baseline_paths:
            parser.error("scope contains no production Swift sources")
        active = []
        for path in sorted(working_paths):
            current = (ROOT / path).read_text(encoding="utf-8")
            before = git("show", f"{revision}:{path}") if path in baseline_paths else ""
            active.extend(compare(path, before, current))
    except (OSError, subprocess.CalledProcessError, UnicodeError) as error:
        print(f"audit-design-system: {error}", file=sys.stderr)
        return 2

    print("status\tassessment\trule\tfile\tline\treason")
    for finding, exists in sorted(active, key=lambda record: (
        record[0].path, record[0].line, record[0].rule, record[0].signature
    )):
        assessment, reason = finding.assessment
        print("existing" if exists else "new", assessment, finding.rule,
              finding.path, finding.line, reason, sep="\t")
    return 0


if __name__ == "__main__":
    sys.exit(main())
