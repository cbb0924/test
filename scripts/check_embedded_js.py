#!/usr/bin/env python3
"""Syntax-check JavaScript embedded in Swift string literals with Node.

Swift multiline strings decode escapes before JavaScriptCore sees them, so a
single unescaped `\\n` inside a non-raw string turns a JS literal into a real
newline and breaks the whole bootstrap script ("Unexpected EOF"). This guard
decodes every literal script the same way Swift does and parses it with Node.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS = [
    "Sources/LegadoCore/RuleEngine/JavaScriptRuleEvaluator.swift",
    "Sources/LegadoCore/Networking/WebKitSourceExecutor.swift",
]
JS_NAME = r"[A-Za-z_][A-Za-z0-9_]*(?:Script|Bootstrap)"
ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", "\\": "\\", '"': '"', "'": "'"}


def decode_swift(text: str, raw: bool) -> str:
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        if raw:
            if text.startswith("\\#(", i):
                out.append("0")
                i, depth = i + 3, 1
                while i < n and depth > 0:
                    depth += (text[i] == "(") - (text[i] == ")")
                    i += 1
                continue
            out.append(ch)
            i += 1
            continue
        nxt = text[i + 1] if i + 1 < n else ""
        if nxt == "(":
            out.append("0")
            i, depth = i + 2, 1
            while i < n and depth > 0:
                depth += (text[i] == "(") - (text[i] == ")")
                i += 1
            continue
        if nxt in ESCAPES:
            out.append(ESCAPES[nxt])
            i += 2
            continue
        if nxt == "u" and i + 2 < n and text[i + 2] == "{":
            end = text.find("}", i + 3)
            if end > 0:
                out.append(chr(int(text[i + 3 : end], 16)))
                i = end + 1
                continue
        out.append(nxt)
        i += 2
    return "".join(out)


def looks_like_javascript(prefix: str, body: str) -> bool:
    if "evaluateScript(" in prefix or "evaluateJavaScript(" in prefix:
        return True
    tail = prefix[-200:]
    if any(word in tail for word in ("Script =", "Script=", "Bootstrap =", "Bootstrap=", "Script: String")):
        return True
    markers = ("function", "=>", "var ", "const ", "let ", "return ", "new ", "typeof ", "JSON.", ".join(")
    return any(marker in body for marker in markers)


def extract_js_literals(source: str):
    i, n = 0, len(source)
    while i < n:
        if source.startswith('#"""', i):
            raw, start, closer = True, i + 4, '"""#'
        elif source.startswith('"""', i):
            raw, start, closer = False, i + 3, '"""'
        else:
            i += 1
            continue
        if start < n and source[start] == "\n":
            start += 1
        end = source.find(closer, start)
        if end < 0:
            return
        line_start = source.rfind("\n", 0, end) + 1
        indent = source[line_start:end]
        content = source[start:line_start]
        if content.endswith("\n"):
            content = content[:-1]
        lines = []
        for line in content.split("\n"):
            if line.startswith(indent):
                lines.append(line[len(indent) :])
            elif not line.strip():
                lines.append("")
            else:
                lines.append(line)
        body = decode_swift("\n".join(lines), raw)
        prefix = source[max(0, i - 200) : i]
        line_number = source.count("\n", 0, i) + 1
        if looks_like_javascript(prefix, body):
            yield line_number, body
        i = end + len(closer)


def main() -> int:
    node = shutil.which("node")
    if node is None:
        print("check_embedded_js: node not found, skipping")
        return 0
    failures: list[str] = []
    checked = 0
    with tempfile.TemporaryDirectory() as directory:
        for relative in TARGETS:
            path = ROOT / relative
            if not path.is_file():
                continue
            source = path.read_text(encoding="utf-8")
            for line_number, body in extract_js_literals(source):
                checked += 1
                scratch = Path(directory) / "embedded.js"
                scratch.write_text(body, encoding="utf-8")
                result = subprocess.run([node, "--check", str(scratch)], capture_output=True, text=True)
                if result.returncode != 0:
                    detail = next((line for line in result.stderr.splitlines() if "Error" in line), result.stderr.strip())
                    failures.append(f"{relative}:{line_number}: {detail}")
    if failures:
        print(f"check_embedded_js: {len(failures)} of {checked} literal scripts failed to parse")
        for failure in failures:
            print("  " + failure)
        return 1
    print(f"check_embedded_js: {checked} literal scripts parsed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
