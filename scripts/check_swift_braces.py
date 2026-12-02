#!/usr/bin/env python3
"""Brace/string-aware sanity check for Swift files when no compiler is available.

Not a parser: it strips comments and string literals with a small state machine, then checks
that (), [] and {} balance. It also flags the string-literal mistakes that a machine-written
edit produces and Xcode rejects:

  * a raw newline inside a single-line literal (usually `"\n"` written as an actual line break
    because the edit came from a script where `\n` was not escaped);
  * a literal that is never closed before EOF;
  * an escape Swift does not know (`\s`, `\d`, `\w` — a regex pasted from another language),
    which Xcode reports as `invalid escape sequence in literal`.

The first two swallow the rest of the file into one string, so the brace check alone stays quiet
and the mistake only shows up in a CI round-trip.

Usage: python check_swift_braces.py <dir-with-swift-files>
"""
import pathlib
import sys

PAIRS = {"{": "}", "(": ")", "[": "]"}
CLOSE = {v: k for k, v in PAIRS.items()}
# Escapes Swift actually accepts in a normal literal. Anything else (`\s`, `\d`, `\w` from a regex
# copied out of another language) is a compile error: `invalid escape sequence in literal`.
ESCAPES = set('0\\tnr"\'u(')


def strip_code(src: str, problems: list) -> str:
    out = []
    i, n = 0, len(src)
    while i < n:
        if src.startswith("//", i):
            i = src.find("\n", i)
            if i == -1:
                break
            continue
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            i = n if j == -1 else j + 2
            continue
        if src.startswith('"""', i):
            j = src.find('"""', i + 3)
            if j == -1:
                problems.append((src.count("\n", 0, i) + 1, "unclosed multi-line literal"))
            out.append('""')
            i = n if j == -1 else j + 3
            continue
        if src.startswith('#"', i):
            j = src.find('"#', i + 2)
            out.append('""')
            i = n if j == -1 else j + 2
            continue
        c = src[i]
        if c == '"':
            start_line = src.count("\n", 0, i) + 1
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    nxt = src[j + 1] if j + 1 < n else ""
                    if nxt and nxt not in ESCAPES:
                        problems.append(
                            (src.count("\n", 0, j) + 1, f"invalid escape sequence '\\{nxt}'")
                        )
                    j += 2
                    continue
                if src[j] == "\n":
                    problems.append((start_line, "newline inside string literal"))
                    break
                if src[j] == '"':
                    break
                j += 1
            if j >= n:
                problems.append((start_line, "unclosed string literal"))
            out.append('""')
            i = j + 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def check(path: pathlib.Path) -> bool:
    problems: list = []
    code = strip_code(path.read_text(encoding="utf-8"), problems)
    stack = []
    for pos, ch in enumerate(code):
        if ch in PAIRS:
            stack.append((ch, pos))
        elif ch in CLOSE:
            if not stack or stack[-1][0] != CLOSE[ch]:
                problems.append((code.count("\n", 0, pos) + 1, f"unexpected '{ch}'"))
                break
            stack.pop()
    else:
        if stack:
            ch, pos = stack[-1]
            problems.append((code.count("\n", 0, pos) + 1, f"unclosed '{ch}'"))

    if problems:
        for line, message in problems:
            print(f"FAIL {path}:{line}: {message}")
        return False
    return True


def main() -> int:
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "ios")
    files = sorted(root.rglob("*.swift"))
    bad = sum(0 if check(p) else 1 for p in files)
    print(f"checked {len(files)} swift files, with errors: {bad}")
    return 1 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())
