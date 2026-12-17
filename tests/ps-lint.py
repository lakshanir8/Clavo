#!/usr/bin/env python3
"""Find PowerShell's "string next to a variable inside parentheses" parse error.

Inside parentheses PowerShell is in expression mode, so ("text " $var) is a syntax error:
two expressions with no operator between them. It is legal only in argument mode, which is
why -Value ("text " $var) looks fine and dies at parse time.

This flags a parenthesised group whose first token is a double-quoted string literal and
whose next token starts a new expression ($name, another quoted string, a number, or a
call) with no operator between them.
"""
import re
import sys

OPCHARS = set("+-*/%.,|&<>?:=")
NAME = re.compile(r"^[A-Za-z_][\w:.-]*")


def scan(path):
    problems = []
    for lineno, line in enumerate(open(path, encoding="utf-8"), 1):
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        for m in re.finditer(r"\(\s*(\"[^\"]*\"|'[^']*')", line):
            rest = line[m.end():]
            # skip operators and whitespace
            j = 0
            while j < len(rest) and rest[j] in " \t":
                j += 1
            if j >= len(rest):
                continue
            nxt = rest[j]
            if nxt in OPCHARS or nxt == ")":
                continue
            # a following expression with no operator: variable, string, number, or call
            if nxt in "$'\"" or nxt.isdigit():
                problems.append((lineno, stripped))
                break
            call = NAME.match(rest[j:])
            if call and rest[j + call.end():j + call.end() + 1] in ("(", ""):
                problems.append((lineno, stripped))
                break
    return problems


total = 0
for path in sys.argv[1:]:
    for lineno, text in scan(path):
        total += 1
        print("%s:%d: %s" % (path, lineno, text[:140]))
print("flagged %d line(s)" % total)
sys.exit(1 if total else 0)
