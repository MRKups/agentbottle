#!/usr/bin/env python3
"""Static architectural boundary and AGENTS.md hygiene guard for agentBottle.

Checks:
1. SwiftPM Package.swift DAG edges and required Swift 6 / MemberImportVisibility settings.
2. Layer import and forbidden-API rules across Kit targets, connect-helper, Features, and Components.
3. Single Process() boundary across all production Swift sources.
4. AGENTS.md banned concurrency, safety, and hygiene tokens across Swift and Markdown files.
5. Resource symlink and retired catalog path sanity.
6. Tracked files that match the repository's local-data and build-output ignore rules.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path


EXCLUDED_DIRS = frozenset({".git", ".build", "DerivedData", ".swiftpm", ".kups"})

EXPECTED_DAG: dict[str, set[str]] = {
    "AgentBottleContracts": set(),
    "AgentBottleRecipes": {"AgentBottleContracts"},
    "AgentBottleRuntime": {"AgentBottleContracts"},
    "AgentBottleStorage": {"AgentBottleContracts"},
    "AgentBottleCore": {"AgentBottleContracts"},
    "agentbottleKit": {
        "AgentBottleContracts",
        "AgentBottleRecipes",
        "AgentBottleRuntime",
        "AgentBottleStorage",
        "AgentBottleCore",
    },
    "agentbottleKitLockTestHelper": {"AgentBottleContracts", "AgentBottleStorage"},
    "agentbottleKitTests": {
        "AgentBottleContracts",
        "AgentBottleRecipes",
        "AgentBottleRuntime",
        "AgentBottleStorage",
        "AgentBottleCore",
        "agentbottleKit",
        "agentbottleKitLockTestHelper",
    },
}

PROCESS_SEAM_ALLOWED = frozenset({
    "agentbottleKit/Sources/AgentBottleRuntime/ProcessRunner.swift",
    "Helpers/connect-helper/ConnectWorkflow.swift",
})

VIEW_ONLY_SUFFIXES = (
    "Notice.swift",
    "Presentation.swift",
    "ViewController.swift",
    "View.swift",
    "SheetController.swift",
    "WorkspaceState+AppKit.swift",
    "MenuBuilder.swift",
)

IMPORT_PREFIX = r"\bimport\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"


@dataclass(frozen=True)
class Violation:
    rule: str
    path: str
    line: int
    message: str


def _find_extended_regex_end(text: str, hash_start: int) -> int:
    """Return end index after `#/.../#` (or `##/.../##`) regex literal, or -1 if not a valid extended regex."""
    n = len(text)
    j = hash_start
    while j < n and text[j] == "#":
        j += 1
    hashes = j - hash_start
    if hashes == 0 or j >= n or text[j] != "/":
        return -1

    close_delim = "/" + ("#" * hashes)
    is_multiline = j + 1 < n and text[j + 1] == "\n"
    k = j + 1
    while k < n:
        if text.startswith(close_delim, k):
            return k + len(close_delim)
        if not is_multiline and text[k] == "\n":
            return -1
        if text[k] == "\\":
            if k + 1 < n and text[k + 1] != "\n":
                k += 2
                continue
        k += 1
    return -1


def _find_bare_regex_end(text: str, slash_idx: int) -> int:
    """Conservatively detect single-line Swift bare `/.../` regex literals without false-triggering division."""
    n = len(text)
    if slash_idx + 1 >= n:
        return -1

    prev_idx = slash_idx - 1
    while prev_idx >= 0 and text[prev_idx] in (" ", "\t"):
        prev_idx -= 1
    if prev_idx >= 0 and text[prev_idx] != "\n":
        prev = text[prev_idx]
        if prev.isalnum() or prev in "_)]}\"'":
            return -1

    first = text[slash_idx + 1]
    if first in (" ", "\t", "\n", "/", "*"):
        return -1

    k = slash_idx + 1
    while k < n:
        ch = text[k]
        if ch == "\n":
            return -1
        if ch == "\\":
            if k + 1 < n and text[k + 1] != "\n":
                k += 2
                continue
            return -1
        if ch == "/":
            if k == slash_idx + 1 or text[k - 1] in (" ", "\t"):
                return -1
            return k + 1
        k += 1
    return -1


def scan_swift_source(text: str, *, blank_strings: bool) -> str:
    """Strip comments (supporting nesting) and optionally blank string and regex contents while keeping line numbers."""
    out: list[str] = []
    n = len(text)
    i = 0

    def emit_space(ch: str) -> None:
        out.append("\n" if ch == "\n" else " ")

    def skip_line_comment() -> None:
        nonlocal i
        while i < n and text[i] != "\n":
            out.append(" ")
            i += 1

    def skip_block_comment() -> None:
        nonlocal i
        out.append("  ")
        i += 2
        depth = 1
        while i < n and depth > 0:
            if text.startswith("/*", i):
                depth += 1
                out.append("  ")
                i += 2
            elif text.startswith("*/", i):
                depth -= 1
                out.append("  ")
                i += 2
            else:
                emit_space(text[i])
                i += 1

    def emit_string_chunk(chunk: str) -> None:
        if blank_strings:
            for ch in chunk:
                emit_space(ch)
        else:
            out.append(chunk)

    def scan_string(hashes: int, multiline: bool) -> None:
        nonlocal i
        quote_len = 3 if multiline else 1
        open_delim = ("#" * hashes) + ('"' * quote_len)
        close_delim = ('"' * quote_len) + ("#" * hashes)
        out.append('"' * quote_len if blank_strings else open_delim)
        i += len(open_delim)
        escape_prefix = "\\" + ("#" * hashes)
        interp_prefix = escape_prefix + "("

        while i < n:
            if not multiline and text[i] == "\n":
                out.append("\n")
                i += 1
                break
            if text.startswith(close_delim, i):
                out.append('"' * quote_len if blank_strings else close_delim)
                i += len(close_delim)
                return
            if text.startswith(escape_prefix, i):
                if text.startswith(interp_prefix, i):
                    out.append(" " if blank_strings else interp_prefix)
                    i += len(interp_prefix)
                    scan_interpolation()
                else:
                    escaped = escape_prefix + (text[i + len(escape_prefix)] if i + len(escape_prefix) < n else "")
                    emit_string_chunk(escaped)
                    i += len(escaped)
                continue
            emit_string_chunk(text[i])
            i += 1

    def scan_interpolation() -> None:
        nonlocal i
        depth = 1
        while i < n and depth > 0:
            if text.startswith("//", i):
                skip_line_comment()
            elif text.startswith("/*", i):
                skip_block_comment()
            elif scan_possible_literal_start():
                continue
            elif text[i] == "(":
                depth += 1
                out.append("(")
                i += 1
            elif text[i] == ")":
                depth -= 1
                out.append((" " if blank_strings else ")") if depth == 0 else ")")
                i += 1
            else:
                out.append(text[i])
                i += 1

    def scan_possible_literal_start() -> bool:
        nonlocal i
        if text[i] == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            if j < n and text[j] == '"':
                hashes = j - i
                multiline = text.startswith('"""', j)
                scan_string(hashes, multiline)
                return True
            if j < n and text[j] == "/":
                regex_end = _find_extended_regex_end(text, i)
                if regex_end != -1:
                    chunk = text[i:regex_end]
                    if blank_strings:
                        for ch in chunk:
                            emit_space(ch)
                    else:
                        out.append(chunk)
                    i = regex_end
                    return True
            return False
        if text[i] == '"':
            multiline = text.startswith('"""', i)
            scan_string(0, multiline)
            return True
        if text[i] == "/" and not text.startswith("//", i) and not text.startswith("/*", i):
            regex_end = _find_bare_regex_end(text, i)
            if regex_end != -1:
                chunk = text[i:regex_end]
                if blank_strings:
                    for ch in chunk:
                        emit_space(ch)
                else:
                    out.append(chunk)
                i = regex_end
                return True
        return False

    while i < n:
        if text.startswith("//", i):
            skip_line_comment()
        elif text.startswith("/*", i):
            skip_block_comment()
        elif scan_possible_literal_start():
            continue
        else:
            out.append(text[i])
            i += 1

    return "".join(out)


def strip_swift_comments_and_strings(text: str) -> str:
    """Replace Swift comments, string contents, and regex literals with spaces, preserving newlines."""
    return scan_swift_source(text, blank_strings=True)


def _skip_string_literal(text: str, idx: int) -> int:
    """Advance past a Swift quoted string starting at idx, respecting escapes and interpolations."""
    n = len(text)
    j = idx
    while j < n and text[j] == "#":
        j += 1
    hashes = j - idx
    if j >= n or text[j] != '"':
        return idx

    multiline = text.startswith('"""', j)
    quote_len = 3 if multiline else 1
    close_delim = ('"' * quote_len) + ("#" * hashes)
    escape_prefix = "\\" + ("#" * hashes)
    interp_prefix = escape_prefix + "("
    k = j + quote_len

    while k < n:
        if not multiline and text[k] == "\n":
            return k + 1
        if text.startswith(close_delim, k):
            return k + len(close_delim)
        if text.startswith(interp_prefix, k):
            k += len(interp_prefix)
            paren_depth = 1
            while k < n and paren_depth > 0:
                if text[k] in ('"', "#") and (text[k] == '"' or _starts_quoted_after_hashes(text, k)):
                    k = _skip_string_literal(text, k)
                    continue
                if text[k] == "(":
                    paren_depth += 1
                elif text[k] == ")":
                    paren_depth -= 1
                k += 1
            continue
        if text.startswith(escape_prefix, k):
            k += len(escape_prefix) + 1
            continue
        k += 1
    return n


def _starts_quoted_after_hashes(text: str, idx: int) -> bool:
    j = idx
    n = len(text)
    while j < n and text[j] == "#":
        j += 1
    return j > idx and j < n and text[j] == '"'


def find_matching_delim(text: str, start: int, open_ch: str, close_ch: str) -> int:
    """Find the index matching `text[start] == open_ch`, skipping quoted Swift strings."""
    n = len(text)
    depth = 0
    idx = start
    while idx < n:
        ch = text[idx]
        if ch == '"' or (ch == "#" and _starts_quoted_after_hashes(text, idx)):
            idx = _skip_string_literal(text, idx)
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return idx
        idx += 1
    return -1


def _split_top_level(text: str, sep: str = ",") -> list[str]:
    """Split text on single-character `sep` at bracket/paren/brace depth 0, skipping quoted strings."""
    parts: list[str] = []
    n = len(text)
    depth = 0
    start = 0
    idx = 0
    while idx < n:
        ch = text[idx]
        if ch == '"' or (ch == "#" and _starts_quoted_after_hashes(text, idx)):
            idx = _skip_string_literal(text, idx)
            continue
        if ch in "([{":
            depth += 1
        elif ch in ")]}" and depth > 0:
            depth -= 1
        elif ch == sep and depth == 0:
            parts.append(text[start:idx])
            start = idx + 1
        idx += 1
    parts.append(text[start:])
    return parts


def _parse_top_level_named_args(body: str) -> dict[str, str]:
    """Extract `key: value` expressions at top level inside a target(...) call body."""
    args: dict[str, str] = {}
    for raw_part in _split_top_level(body, ","):
        part = raw_part.strip()
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$", part, flags=re.S)
        if m:
            args[m.group(1)] = m.group(2).strip()
    return args


def _collect_top_level_array_vars(no_comments: str) -> dict[str, str]:
    """Collect top-level `let name(: Type)? = <expr>` bindings outside package/target calls."""
    bindings: dict[str, str] = {}
    n = len(no_comments)
    depth = 0
    idx = 0

    while idx < n:
        ch = no_comments[idx]
        if ch == '"' or (ch == "#" and _starts_quoted_after_hashes(no_comments, idx)):
            idx = _skip_string_literal(no_comments, idx)
            continue
        if ch in "([{":
            depth += 1
            idx += 1
            continue
        if ch in ")]}" and depth > 0:
            depth -= 1
            idx += 1
            continue

        if depth == 0 and no_comments.startswith("let", idx):
            before_ok = idx == 0 or not (no_comments[idx - 1].isalnum() or no_comments[idx - 1] == "_")
            after_ok = idx + 3 < n and no_comments[idx + 3].isspace()
            if before_ok and after_ok:
                header = re.match(
                    r"let\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*[^=\n{]+)?\s*=\s*",
                    no_comments[idx:],
                )
                if header:
                    var_name = header.group(1)
                    rhs_start = idx + header.end()
                    rhs_end, expr = _read_array_concat_expr(no_comments, rhs_start)
                    if expr:
                        bindings[var_name] = expr
                        idx = rhs_end
                        continue
        idx += 1

    return bindings


def _read_array_concat_expr(text: str, start: int) -> tuple[int, str]:
    """Read an array expression composed of `[...]` literals and identifiers joined by `+`."""
    n = len(text)
    pos = start
    chunks: list[str] = []

    while pos < n:
        while pos < n and text[pos].isspace():
            pos += 1
        if pos >= n:
            break

        if text[pos] == "[":
            close_idx = find_matching_delim(text, pos, "[", "]")
            if close_idx == -1:
                break
            chunks.append(text[pos:close_idx + 1])
            pos = close_idx + 1
        else:
            ident = re.match(r"[A-Za-z_][A-Za-z0-9_]*", text[pos:])
            if not ident:
                break
            chunks.append(ident.group(0))
            pos += ident.end()

        lookahead = pos
        while lookahead < n and text[lookahead].isspace():
            lookahead += 1
        if lookahead < n and text[lookahead] == "+":
            chunks.append("+")
            pos = lookahead + 1
            continue
        break

    if not chunks:
        return start, ""
    return pos, " ".join(chunks)


def _resolve_array_items(
    expr: str,
    array_vars: dict[str, str],
    seen: frozenset[str] = frozenset(),
) -> list[str]:
    """Resolve an array expression (supporting variables and `+` concatenation) into top-level item strings."""
    items: list[str] = []
    if not expr:
        return items

    n = len(expr)
    pos = 0
    while pos < n:
        ch = expr[pos]
        if ch.isspace() or ch == "+":
            pos += 1
            continue
        if ch == "[":
            close_idx = find_matching_delim(expr, pos, "[", "]")
            if close_idx == -1:
                break
            inner = expr[pos + 1:close_idx]
            for raw_item in _split_top_level(inner, ","):
                stripped = raw_item.strip()
                if stripped:
                    items.append(stripped)
            pos = close_idx + 1
            continue
        ident = re.match(r"[A-Za-z_][A-Za-z0-9_]*", expr[pos:])
        if ident:
            name = ident.group(0)
            pos += ident.end()
            if name in array_vars and name not in seen:
                items.extend(_resolve_array_items(array_vars[name], array_vars, seen | {name}))
            continue
        break
    return items


def _extract_dependency_names(items: list[str]) -> set[str]:
    deps: set[str] = set()
    for item in items:
        plain = re.fullmatch(r'"([^"]+)"', item)
        if plain:
            deps.add(plain.group(1))
            continue
        named = re.match(r"^\.(target|byName)\s*\((.*)\)$", item, flags=re.S)
        if named:
            call_args = _parse_top_level_named_args(named.group(2))
            if "name" in call_args:
                m = re.fullmatch(r'"([^"]+)"', call_args["name"])
                if m:
                    deps.add(m.group(1))
                    continue
        product = re.match(r"^\.product\s*\((.*)\)$", item, flags=re.S)
        if product:
            call_args = _parse_top_level_named_args(product.group(1))
            pkg_m = re.fullmatch(r'"([^"]+)"', call_args.get("package", ""))
            prod_m = re.fullmatch(r'"([^"]+)"', call_args.get("name", ""))
            if prod_m:
                pkg = pkg_m.group(1) if pkg_m else "unknown"
                deps.add(f"{pkg}/{prod_m.group(1)}")
                continue
        deps.add(f"<unresolved:{item}>")
    return deps


def check_package_swift(root: Path) -> list[Violation]:
    violations: list[Violation] = []
    package_path = root / "agentbottleKit/Package.swift"
    rel = "agentbottleKit/Package.swift"
    if not package_path.is_file():
        return [Violation("DAG-MISSING", rel, 1, "agentbottleKit/Package.swift not found")]

    raw = package_path.read_text(encoding="utf-8")
    no_comments = scan_swift_source(raw, blank_strings=False)
    array_vars = _collect_top_level_array_vars(no_comments)

    targets: dict[str, tuple[int, set[str], list[str]]] = {}
    target_pattern = re.compile(r"\.(target|executableTarget|testTarget)\s*\(")
    for m in target_pattern.finditer(no_comments):
        open_paren = m.end() - 1
        close_paren = find_matching_delim(no_comments, open_paren, "(", ")")
        if close_paren == -1:
            line = no_comments[:m.start()].count("\n") + 1
            violations.append(Violation("DAG-PARSE", rel, line, "Unterminated target declaration"))
            continue

        line = no_comments[:m.start()].count("\n") + 1
        body = no_comments[open_paren + 1:close_paren]
        args = _parse_top_level_named_args(body)

        name_match = re.fullmatch(r'"([^"]+)"', args.get("name", ""))
        if not name_match:
            violations.append(Violation("DAG-PARSE", rel, line, "Target missing string name"))
            continue
        name = name_match.group(1)

        dep_items = _resolve_array_items(args.get("dependencies", ""), array_vars)
        deps = _extract_dependency_names(dep_items)

        settings_items = _resolve_array_items(args.get("swiftSettings", ""), array_vars)
        targets[name] = (line, deps, settings_items)

    if set(targets.keys()) != set(EXPECTED_DAG.keys()):
        missing = sorted(set(EXPECTED_DAG.keys()) - set(targets.keys()))
        extra = sorted(set(targets.keys()) - set(EXPECTED_DAG.keys()))
        violations.append(
            Violation(
                "DAG-TARGETS",
                rel,
                1,
                f"Target mismatch (missing={missing}, unexpected={extra})",
            )
        )

    swift6_re = re.compile(r"^\s*\.swiftLanguageMode\s*\(\s*\.v6\s*\)\s*$")
    visibility_re = re.compile(r'^\s*\.enableUpcomingFeature\s*\(\s*"MemberImportVisibility"\s*\)\s*$')

    for target_name, (line, actual_deps, settings_items) in targets.items():
        if target_name in EXPECTED_DAG:
            expected_deps = EXPECTED_DAG[target_name]
            if actual_deps != expected_deps:
                violations.append(
                    Violation(
                        "DAG-EDGE",
                        rel,
                        line,
                        f"Target '{target_name}' dependencies {sorted(actual_deps)} must equal {sorted(expected_deps)}",
                    )
                )
        if not any(swift6_re.match(item) for item in settings_items):
            violations.append(
                Violation(
                    "BUILD-SWIFT6",
                    rel,
                    line,
                    f"Target '{target_name}' must enable .swiftLanguageMode(.v6)",
                )
            )
        if not any(visibility_re.match(item) for item in settings_items):
            violations.append(
                Violation(
                    "BUILD-VISIBILITY",
                    rel,
                    line,
                    f'Target \'{target_name}\' must enable .enableUpcomingFeature("MemberImportVisibility")',
                )
            )

    return violations


def text_matches(stripped: str, pattern: re.Pattern[str]) -> list[tuple[int, str]]:
    hits: list[tuple[int, str]] = []
    for m in pattern.finditer(stripped):
        line_no = stripped[:m.start()].count("\n") + 1
        matched = " ".join(m.group(0).split())
        hits.append((line_no, matched))
    return hits


def find_empty_catches(stripped: str) -> list[int]:
    """Detect `catch [pattern] [where ...] { }` blocks with empty or comment-only bodies."""
    lines: list[int] = []
    n = len(stripped)
    for m in re.finditer(r"\bcatch\b", stripped):
        pos = m.end()
        paren_depth = 0
        bracket_depth = 0
        open_brace = -1
        while pos < n:
            ch = stripped[pos]
            if ch in ("(", "["):
                if ch == "(":
                    paren_depth += 1
                else:
                    bracket_depth += 1
            elif ch in (")", "]"):
                if ch == ")" and paren_depth > 0:
                    paren_depth -= 1
                elif ch == "]" and bracket_depth > 0:
                    bracket_depth -= 1
            elif ch == "{" and paren_depth == 0 and bracket_depth == 0:
                open_brace = pos
                break
            elif ch == ";" and paren_depth == 0 and bracket_depth == 0:
                break
            pos += 1
        if open_brace == -1:
            continue
        close_brace = find_matching_delim(stripped, open_brace, "{", "}")
        if close_brace == -1:
            continue
        if stripped[open_brace + 1:close_brace].strip() == "":
            lines.append(stripped[:m.start()].count("\n") + 1)
    return lines


def iter_files(root: Path, extensions: tuple[str, ...]) -> list[Path]:
    result: list[Path] = []
    for folder, directories, files in os.walk(root):
        directories[:] = [name for name in directories if name not in EXCLUDED_DIRS]
        result.extend(Path(folder) / name for name in files if name.endswith(extensions))
    return sorted(result)


def check_sources(root: Path) -> list[Violation]:
    violations: list[Violation] = []

    contracts_forbidden = re.compile(
        rf"{IMPORT_PREFIX}(?:SQLite3|libxml2|Darwin|SwiftUI|AppKit)\b"
        r"|\bProcess(?:\s*\.\s*init)?\s*\("
        r"|\bProcessInfo\b"
        r"|\bFileManager\b"
        r"|\bURLSession\b"
        r"|\bsqlite3_"
        r"|\bxmlReadMemory\b"
        r"|\bxmlCtxtReadMemory\b"
    )
    core_forbidden = re.compile(
        rf"{IMPORT_PREFIX}(?:SQLite3|libxml2|SwiftUI|AppKit|AgentBottleRecipes|AgentBottleRuntime|AgentBottleStorage|agentbottleKit)\b"
        r"|\bProcess(?:\s*\.\s*init)?\s*\("
        r"|\bsqlite3_"
    )
    kit_ui_forbidden = re.compile(rf"{IMPORT_PREFIX}(?:SwiftUI|AppKit)\b")
    helper_forbidden = re.compile(
        rf"{IMPORT_PREFIX}(?:SwiftUI|AppKit|AgentBottleRecipes|AgentBottleRuntime|AgentBottleStorage|AgentBottleCore|agentbottleKit)\b"
    )
    features_components_forbidden = re.compile(
        rf"{IMPORT_PREFIX}(?:AgentBottleStorage|AgentBottleRuntime|agentbottleKit)\b"
        r"|\bNSWorkspace\b"
        r"|\bNSPasteboard\b"
        r"|\bNSAlert\b"
        r"|\bNSOpenPanel\b"
        r"|\bProcessInfo\b"
    )
    views_forbidden = re.compile(rf"{IMPORT_PREFIX}(?:AgentBottleCore|AgentBottleRecipes)\b")
    swiftui_forbidden = re.compile(rf"{IMPORT_PREFIX}SwiftUI\b")
    process_ctor = re.compile(r"\bProcess(?:\s*\.\s*init)?\s*\(")

    banned_prod = re.compile(
        r"@unchecked\s+Sendable\b"
        r"|nonisolated\s*\(\s*unsafe\s*\)"
        r"|@preconcurrency\b"
        r"|@retroactive\b"
        r"|\bassumeIsolated\b"
        r"|\bTask\s*\.\s*detached\b"
        r"|\bDispatchSemaphore\b"
        r"|\bThread\s*\.\s*sleep\b"
        r"|\btry!"
        r"|\bas!"
        r"|\bfatalError\s*\("
        r"|\bpreconditionFailure\s*\("
        r"|\bunsafeBitCast\b"
        r"|\bunsafeDowncast\b"
        r"|\bunsafeFlags\b"
        r"|\benableExperimentalFeature\b"
        r"|@_[A-Za-z0-9_]+"
        r"|(?<![A-Za-z0-9_])print\s*\("
        r"|\btry\?"
    )
    banned_tests = re.compile(r"\bXCTSkip\b|\.disabled\s*\(")

    for path in iter_files(root, (".swift", ".md")):
        rel = path.relative_to(root).as_posix()
        raw = path.read_text(encoding="utf-8")

        for line_no, line in enumerate(raw.splitlines(), start=1):
            if "\u2014" in line:
                violations.append(Violation("EM-DASH", rel, line_no, "Unicode em-dash U+2014 is forbidden"))

        if path.suffix != ".swift":
            continue

        is_kit_source = rel.startswith("agentbottleKit/Sources/")
        is_app_source = rel.startswith("agentbottle/")
        is_helper_source = rel.startswith("Helpers/connect-helper/")
        is_package_manifest = rel == "agentbottleKit/Package.swift"
        is_prod = is_kit_source or is_app_source or is_helper_source or is_package_manifest
        is_test = (
            rel.startswith("agentbottleKit/Tests/")
            or rel.startswith("agentbottleTests/")
            or rel.startswith("Helpers/connect-helperTests/")
        )

        if is_prod and "swiftlint:disable" in raw:
            for line_no, line in enumerate(raw.splitlines(), start=1):
                if "swiftlint:disable" in line:
                    violations.append(Violation("AGENTS-BAN", rel, line_no, "Forbidden directive swiftlint:disable"))

        stripped = strip_swift_comments_and_strings(raw)

        if rel.startswith("agentbottleKit/Sources/AgentBottleContracts/"):
            for line_no, token in text_matches(stripped, contracts_forbidden):
                violations.append(Violation("LAYER-CONTRACTS", rel, line_no, f"Forbidden in AgentBottleContracts: {token}"))

        if rel.startswith("agentbottleKit/Sources/AgentBottleCore/"):
            for line_no, token in text_matches(stripped, core_forbidden):
                violations.append(Violation("LAYER-CORE", rel, line_no, f"Forbidden in AgentBottleCore: {token}"))

        if is_kit_source:
            for line_no, token in text_matches(stripped, kit_ui_forbidden):
                violations.append(Violation("LAYER-KIT-UI", rel, line_no, f"UI framework forbidden in agentbottleKit: {token}"))

        if is_helper_source:
            for line_no, token in text_matches(stripped, helper_forbidden):
                violations.append(Violation("LAYER-HELPER", rel, line_no, f"Forbidden in connect-helper: {token}"))

        if rel.startswith("agentbottle/Features/") or rel.startswith("agentbottle/Components/"):
            for line_no, token in text_matches(stripped, features_components_forbidden):
                violations.append(Violation("LAYER-FEATURE-UI", rel, line_no, f"Forbidden in Features/Components: {token}"))
            if rel.startswith("agentbottle/Components/") or any(rel.endswith(suffix) for suffix in VIEW_ONLY_SUFFIXES):
                for line_no, token in text_matches(stripped, views_forbidden):
                    violations.append(Violation("LAYER-VIEW", rel, line_no, f"Views must only import Contracts: {token}"))

        if is_prod and rel not in PROCESS_SEAM_ALLOWED:
            for line_no, token in text_matches(stripped, process_ctor):
                violations.append(Violation("PROCESS-SEAM", rel, line_no, f"Process() outside ProcessRunner/ConnectWorkflow: {token}"))

        if is_prod or is_test:
            for line_no, token in text_matches(stripped, swiftui_forbidden):
                violations.append(Violation("LAYER-NO-SWIFTUI", rel, line_no, f"SwiftUI import is forbidden; the GUI is pure AppKit: {token}"))

        if is_prod:
            for line_no, token in text_matches(stripped, banned_prod):
                violations.append(Violation("AGENTS-BAN", rel, line_no, f"Banned AGENTS.md token: {token}"))
            for line_no in find_empty_catches(stripped):
                violations.append(Violation("AGENTS-BAN", rel, line_no, "Empty catch block is forbidden"))

        if is_test:
            for line_no, token in text_matches(stripped, banned_tests):
                violations.append(Violation("TEST-BAN", rel, line_no, f"Forbidden test skip/disable: {token}"))

    return violations


def check_resources(root: Path) -> list[Violation]:
    violations: list[Violation] = []
    recipe_dir = root / "agentbottleKit/Sources/AgentBottleRecipes/BuildRecipes"
    scripts = tuple(recipe_dir.glob("*.sh"))
    if not scripts:
        violations.append(Violation("RESOURCE-RECIPE", recipe_dir.relative_to(root).as_posix(), 1, "Missing bundled scripts"))
    for script in scripts:
        if script.is_symlink() or not script.is_file() or not script.read_bytes().startswith(b"#!/bin/bash\n"):
            violations.append(Violation(
                "RESOURCE-RECIPE", script.relative_to(root).as_posix(), 1, "Expected a regular Bash script"
            ))
    return violations


def check_ignored_tracked_files(root: Path) -> list[Violation]:
    if not (root / ".git").exists():
        return []
    try:
        result = subprocess.run(
            ["git", "ls-files", "--cached", "--ignored", "--exclude-per-directory=.gitignore", "-z"],
            cwd=root, capture_output=True, check=True, timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return [Violation("GIT-INDEX", ".gitignore", 1, "Could not check tracked files against the ignore rules")]
    return [
        Violation("GIT-IGNORE", os.fsdecode(path), 1, "Tracked file matches a repository ignore rule")
        for path in result.stdout.split(b"\0")
        if path
    ]


def run_checks(root: Path) -> list[Violation]:
    violations: list[Violation] = []
    violations.extend(check_package_swift(root))
    violations.extend(check_sources(root))
    violations.extend(check_resources(root))
    violations.extend(check_ignored_tracked_files(root))
    return sorted(violations, key=lambda v: (v.path, v.line, v.rule))


def main() -> int:
    parser = argparse.ArgumentParser(description="Enforce agentBottle modular monolith and AGENTS.md rules.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root to inspect",
    )
    args = parser.parse_args()
    root = args.root.resolve()

    violations = run_checks(root)
    if violations:
        for v in violations:
            print(f"{v.path}:{v.line}: [{v.rule}] {v.message}", file=sys.stderr)
        print(f"guard: {len(violations)} violation(s) found", file=sys.stderr)
        return 1

    print("guard: ok (DAG, layer boundaries, Process seam, AGENTS.md hygiene, resources, and Git ignores verified)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
