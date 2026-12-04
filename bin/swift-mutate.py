#!/usr/bin/env python3
"""Lightweight, deterministic mutation tester for Shh Swift package targets."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent

DEFAULT_TEST_FILTERS: dict[str, str] = {
    "ShhCore": "ShhCoreTests",
    "ShhSSH": "ShhSSHTests",
    "ShhTerminal": "ShhTerminalTests",
    "ShhVoice": "ShhVoiceTests",
}

FILE_TEST_FILTERS: dict[str, str] = {
    "Sources/ShhCore/ReconnectCoordinator.swift": "ShhCoreTests.ReconnectAndRestorationTests",
    "Sources/ShhCore/EncryptedSync.swift": "ShhCoreTests.EncryptedVaultBackupTests",
    "Sources/ShhCore/FileProviderContracts.swift": "ShhCoreTests.FileProviderContractsTests",
    "Sources/ShhCore/Mosh.swift": "ShhCoreTests.MoshDomainTests",
    "Sources/ShhCore/Herdr.swift": "ShhCoreTests.HerdrTests",
    "Sources/ShhCore/SendImage.swift": "ShhCoreTests.SendImageTests",
    "Sources/ShhCore/Voice.swift": "ShhCoreTests.VoiceTests",
}


@dataclass(frozen=True)
class Token:
    kind: str  # IDENT, NUMBER, OP, STRING, COMMENT, NEWLINE, DIRECTIVE
    text: str
    start: int
    end: int
    line: int
    space_before: bool
    space_after: bool


@dataclass(frozen=True)
class Mutant:
    file: Path
    line: int
    start: int
    end: int
    original: str
    replacement: str
    category: str

    @property
    def label(self) -> str:
        orig_one_line = " ".join(self.original.split())
        repl_one_line = " ".join(self.replacement.split())
        return f"{self.file}:{self.line}: {orig_one_line} -> {repl_one_line}"


MULTI_OPS = (
    "...",
    "..<",
    "<<=",
    ">>=",
    "===",
    "!==",
    "==",
    "!=",
    "<=",
    ">=",
    "&&",
    "||",
    "->",
    "<<",
    ">>",
    "+=",
    "-=",
    "*=",
    "/=",
    "%=",
    "??",
    "?.",
)

SINGLE_CHARS = set("<>+-*/!&|=()[]{},:;.?@#^~")

EXPR_PREV_KEYWORDS = {"self", "super", "true", "false", "nil"}
NON_EXPR_BEFORE_MINUS = {
    "=",
    "(",
    "[",
    "{",
    ",",
    ":",
    ";",
    "?",
    "return",
    "throw",
    "&&",
    "||",
    "==",
    "!=",
    "<",
    ">",
    "<=",
    ">=",
    "+",
    "-",
    "*",
    "/",
    "%",
    "??",
    "->",
    "case",
    "in",
    "where",
}


def _scan_raw_or_normal_string(src: str, idx: int, line: int) -> tuple[int, int]:
    """Scan a Swift string literal starting at `idx`, returning (end_idx, end_line)."""
    n = len(src)
    hashes = 0
    while idx + hashes < n and src[idx + hashes] == "#":
        hashes += 1
    assert src[idx + hashes] == '"'
    quote_start = idx + hashes
    is_multiline = src.startswith('"""', quote_start)
    delim = '"""' if is_multiline else '"'
    cur = quote_start + len(delim)
    close_seq = delim + ("#" * hashes)
    interp_prefix = "\\" + ("#" * hashes) + "("

    while cur < n:
        ch = src[cur]
        if ch == "\n":
            line += 1
            if not is_multiline and hashes == 0:
                return cur, line
            cur += 1
            continue
        if src.startswith(close_seq, cur):
            return cur + len(close_seq), line
        if src.startswith(interp_prefix, cur):
            cur += len(interp_prefix)
            depth = 1
            while cur < n and depth > 0:
                c = src[cur]
                if c == "\n":
                    line += 1
                    cur += 1
                elif c == '"' or (c == "#" and _starts_string(src, cur)):
                    cur, line = _scan_raw_or_normal_string(src, cur, line)
                elif c == "\\" and cur + 1 < n:
                    cur += 2
                elif c == "(":
                    depth += 1
                    cur += 1
                elif c == ")":
                    depth -= 1
                    cur += 1
                else:
                    cur += 1
            continue
        if hashes == 0 and ch == "\\":
            if cur + 1 < n:
                if src[cur + 1] == "\n":
                    line += 1
                cur += 2
                continue
        cur += 1
    return n, line


def _starts_string(src: str, idx: int) -> bool:
    n = len(src)
    j = idx
    while j < n and src[j] == "#":
        j += 1
    return j < n and src[j] == '"'


def _scan_block_comment(src: str, idx: int, line: int) -> tuple[int, int]:
    """Scan a potentially nested Swift `/* ... */` block comment."""
    n = len(src)
    cur = idx + 2
    depth = 1
    while cur < n and depth > 0:
        if src.startswith("/*", cur):
            depth += 1
            cur += 2
        elif src.startswith("*/", cur):
            depth -= 1
            cur += 2
        else:
            if src[cur] == "\n":
                line += 1
            cur += 1
    return cur, line


def tokenize_swift(src: str) -> list[Token]:
    """Tokenize Swift source while tracking whitespace, comments, strings, and directives."""
    tokens: list[Token] = []
    n = len(src)
    i = 0
    line = 1
    at_line_start = True

    def is_hspace(ch: str) -> bool:
        return ch in (" ", "\t", "\r")

    while i < n:
        ch = src[i]

        if ch == "\n":
            tokens.append(Token("NEWLINE", "\n", i, i + 1, line, False, False))
            i += 1
            line += 1
            at_line_start = True
            continue

        if is_hspace(ch):
            i += 1
            continue

        space_before = i > 0 and src[i - 1] in (" ", "\t", "\r", "\n")

        # Line comment
        if src.startswith("//", i):
            j = src.find("\n", i)
            if j == -1:
                j = n
            tokens.append(
                Token("COMMENT", src[i:j], i, j, line, space_before, j < n and src[j] in (" ", "\t", "\n"))
            )
            i = j
            at_line_start = False
            continue

        # Nested block comment
        if src.startswith("/*", i):
            start_line = line
            j, line = _scan_block_comment(src, i, line)
            space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
            tokens.append(Token("COMMENT", src[i:j], i, j, start_line, space_before, space_after))
            i = j
            at_line_start = False
            continue

        # Compiler directives (#if, #elseif, #else, #endif, #warning, #error, #sourceLocation)
        if at_line_start and ch == "#":
            m = re.match(r"#(?:if|elseif|else|endif|warning|error|sourceLocation)\b", src[i:])
            if m:
                j = src.find("\n", i)
                if j == -1:
                    j = n
                tokens.append(Token("DIRECTIVE", src[i:j], i, j, line, space_before, True))
                i = j
                at_line_start = False
                continue

        at_line_start = False

        # String literals (including multiline and #""# raw strings)
        if ch == '"' or (ch == "#" and _starts_string(src, i)):
            start_line = line
            j, line = _scan_raw_or_normal_string(src, i, line)
            space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
            tokens.append(Token("STRING", src[i:j], i, j, start_line, space_before, space_after))
            i = j
            continue

        # Backticked identifier (never mutate as keyword)
        if ch == "`":
            j = i + 1
            while j < n and src[j] not in ("`", "\n"):
                j += 1
            if j < n and src[j] == "`":
                j += 1
            space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
            tokens.append(Token("BACKTICK_IDENT", src[i:j], i, j, line, space_before, space_after))
            i = j
            continue

        # Identifiers / keywords
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] == "_"):
                j += 1
            space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
            tokens.append(Token("IDENT", src[i:j], i, j, line, space_before, space_after))
            i = j
            continue

        # Numbers
        if ch.isdigit():
            m = re.match(
                r"(?:0x[0-9a-fA-F_]+|0b[01_]+|0o[0-7_]+|[0-9][0-9_]*(?:\.[0-9_]+)?(?:[eE][+-]?[0-9_]+)?)",
                src[i:],
            )
            assert m is not None
            j = i + m.end()
            space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
            tokens.append(Token("NUMBER", src[i:j], i, j, line, space_before, space_after))
            i = j
            continue

        # Multi-char operators
        matched_op = None
        for op in MULTI_OPS:
            if src.startswith(op, i):
                matched_op = op
                break
        if matched_op is not None:
            j = i + len(matched_op)
            space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
            tokens.append(Token("OP", matched_op, i, j, line, space_before, space_after))
            i = j
            continue

        # Single-char operators / punctuation
        j = i + 1
        space_after = j < n and src[j] in (" ", "\t", "\r", "\n")
        kind = "OP" if ch in SINGLE_CHARS else "OTHER"
        tokens.append(Token(kind, ch, i, j, line, space_before, space_after))
        i = j

    return tokens


def _code_tokens(tokens: list[Token]) -> list[Token]:
    return [t for t in tokens if t.kind not in ("COMMENT", "NEWLINE", "DIRECTIVE")]


def _find_matching_brace(code: list[Token], open_idx: int) -> int | None:
    depth = 0
    for k in range(open_idx, len(code)):
        t = code[k].text
        if t == "{":
            depth += 1
        elif t == "}":
            depth -= 1
            if depth == 0:
                return k
    return None


def _extract_condition_end(code: list[Token], start_idx: int, is_guard: bool) -> int | None:
    """Return index of body `{` (for `if`) or `else` (for `guard`), or None if unsupported."""
    paren = 0
    bracket = 0
    k = start_idx
    n = len(code)
    while k < n:
        tok = code[k]
        if tok.text == "(":
            paren += 1
        elif tok.text == ")":
            paren = max(0, paren - 1)
        elif tok.text == "[":
            bracket += 1
        elif tok.text == "]":
            bracket = max(0, bracket - 1)
        elif paren == 0 and bracket == 0:
            if is_guard and tok.kind == "IDENT" and tok.text == "else":
                if k + 1 < n and code[k + 1].text == "{":
                    return k
                return None
            if tok.text == "{":
                close_idx = _find_matching_brace(code, k)
                if close_idx is not None and close_idx + 1 < n:
                    next_text = code[close_idx + 1].text
                    # Trailing closure inside condition: `if items.contains { ... } {`
                    if next_text in ("{", ",", "&&", "||", "==", "!=", "else") and next_text != "else":
                        k = close_idx + 1
                        continue
                if not is_guard:
                    return k
                return None
        k += 1
    return None


def _conditional_negation_mutant(
    file_path: Path, src: str, code: list[Token], kw_idx: int
) -> Mutant | None:
    kw = code[kw_idx]
    is_guard = kw.text == "guard"

    # Skip `case ... if <cond>:`? Look back for `case` on same statement without `{` or `;`.
    if not is_guard:
        for b in range(kw_idx - 1, max(-1, kw_idx - 12), -1):
            prev_t = code[b].text
            if prev_t in ("{", "}", ";", "else"):
                break
            if prev_t == "case":
                return None

    cond_start = kw_idx + 1
    cond_end = _extract_condition_end(code, cond_start, is_guard=is_guard)
    if cond_end is None or cond_end <= cond_start:
        return None

    cond_tokens = code[cond_start:cond_end]

    # Walk condition at depth 0 to reject bindings, patterns, multi-clause commas, and await/try.
    paren = bracket = brace = 0
    has_await_or_try = False
    for idx, tok in enumerate(cond_tokens):
        if tok.text == "(":
            paren += 1
        elif tok.text == ")":
            paren = max(0, paren - 1)
        elif tok.text == "[":
            bracket += 1
        elif tok.text == "]":
            bracket = max(0, bracket - 1)
        elif tok.text == "{":
            brace += 1
        elif tok.text == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0:
            if tok.text in (",", "let", "var", "case") or tok.text.startswith("#"):
                return None
            if tok.kind == "IDENT" and tok.text in ("await", "try"):
                has_await_or_try = True
            # Guard against ternary `a ? b : c` or `as?`? `as?` is fine, `?` alone is ternary.
            if tok.text == "?":
                return None
            # Reject single-token `if isEnabled` inside `#available` etc. already handled.

    # Handle leading `await` / `try` cleanly: `try await expr` -> `try await !(expr)`
    prefix_count = 0
    while prefix_count < len(cond_tokens) and cond_tokens[prefix_count].text in ("try", "await"):
        prefix_count += 1
    if has_await_or_try:
        # Only safe if all try/await tokens are at the very start of the condition
        for tok in cond_tokens[prefix_count:]:
            if tok.kind == "IDENT" and tok.text in ("await", "try"):
                return None
    if prefix_count >= len(cond_tokens):
        return None

    expr_start = cond_tokens[prefix_count].start
    expr_end = cond_tokens[-1].end
    orig_expr = src[expr_start:expr_end]
    if not orig_expr:
        return None

    # Skip `!(a == b)` / `!(a != b)` when the condition is a single bare comparison,
    # because the relational mutator already emits `== -> !=` / `!= -> ==`.
    if prefix_count == 0 and _is_single_equality_comparison(cond_tokens):
        return None

    # Avoid mutating `!(expr)` to `!(!(expr))` if we can cleanly unwrap `!expr`?
    # Keeping `!(<expr>)` is uniform and works for any boolean expression.
    replacement = f"!({orig_expr})"
    return Mutant(
        file=file_path,
        line=cond_tokens[prefix_count].line,
        start=expr_start,
        end=expr_end,
        original=orig_expr,
        replacement=replacement,
        category="conditional",
    )


def _is_single_equality_comparison(cond_tokens: list[Token]) -> bool:
    paren = bracket = brace = 0
    top_ops: list[str] = []
    for tok in cond_tokens:
        if tok.text == "(":
            paren += 1
        elif tok.text == ")":
            paren = max(0, paren - 1)
        elif tok.text == "[":
            bracket += 1
        elif tok.text == "]":
            bracket = max(0, bracket - 1)
        elif tok.text == "{":
            brace += 1
        elif tok.text == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0:
            if tok.kind == "OP" and tok.text in ("&&", "||", "==", "!=", "<", ">", "<=", ">="):
                top_ops.append(tok.text)
    return len(top_ops) == 1 and top_ops[0] in ("==", "!=")


def generate_mutants(file_path: Path, src: str) -> list[Mutant]:
    """Generate targeted, token-safe Swift mutants for `src`."""
    tokens = tokenize_swift(src)
    code = _code_tokens(tokens)
    mutants: list[Mutant] = []
    seen_spans: set[tuple[int, int, str]] = set()

    def add_mutant(mutant: Mutant | None) -> None:
        if mutant is None:
            return
        key = (mutant.start, mutant.end, mutant.replacement)
        if key not in seen_spans:
            seen_spans.add(key)
            mutants.append(mutant)

    for idx, tok in enumerate(code):
        prev_tok = code[idx - 1] if idx > 0 else None
        next_tok = code[idx + 1] if idx + 1 < len(code) else None

        # Skip operator function declarations like `static func == (`
        if prev_tok is not None and prev_tok.text == "func":
            continue

        # 1. Relational operators
        if tok.kind == "OP" and tok.text == "==":
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, "==", "!=", "relational"))
        elif tok.kind == "OP" and tok.text == "!=":
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, "!=", "==", "relational"))
        elif tok.kind == "OP" and tok.text == "<=" and tok.space_before and tok.space_after:
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, "<=", "<", "relational"))
        elif tok.kind == "OP" and tok.text == ">=" and tok.space_before and tok.space_after:
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, ">=", ">", "relational"))
        elif tok.kind == "OP" and tok.text == "<" and tok.space_before and tok.space_after:
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, "<", "<=", "relational"))
        elif tok.kind == "OP" and tok.text == ">" and tok.space_before and tok.space_after:
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, ">", ">=", "relational"))

        # 2. Boolean logic
        elif tok.kind == "OP" and tok.text == "&&":
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, "&&", "||", "boolean"))
        elif tok.kind == "OP" and tok.text == "||":
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, "||", "&&", "boolean"))
        elif tok.kind == "IDENT" and tok.text in ("true", "false"):
            if prev_tok is not None and prev_tok.text in (".", "case"):
                continue
            if next_tok is not None and next_tok.text == ":":
                continue
            repl = "false" if tok.text == "true" else "true"
            add_mutant(Mutant(file_path, tok.line, tok.start, tok.end, tok.text, repl, "boolean"))

        # 3. Arithmetic boundary (`+ 1` <-> `- 1`)
        elif (
            tok.kind == "OP"
            and tok.text in ("+", "-")
            and tok.space_before
            and tok.space_after
            and next_tok is not None
            and next_tok.kind == "NUMBER"
            and next_tok.text == "1"
            and prev_tok is not None
            and prev_tok.text not in NON_EXPR_BEFORE_MINUS
        ):
            # Ensure prev_tok is an expression-ending token (identifier, number, `)`, `]`, or `self`)
            if prev_tok.kind in ("IDENT", "BACKTICK_IDENT", "NUMBER") or prev_tok.text in (
                ")",
                "]",
            ):
                if prev_tok.kind == "IDENT" and prev_tok.text in NON_EXPR_BEFORE_MINUS:
                    continue
                repl_op = "-" if tok.text == "+" else "+"
                orig = src[tok.start : next_tok.end]
                repl = f"{repl_op} 1"
                add_mutant(
                    Mutant(
                        file_path,
                        tok.line,
                        tok.start,
                        next_tok.end,
                        orig,
                        repl,
                        "arithmetic",
                    )
                )

        # 4. Guard / conditional negation
        elif tok.kind == "IDENT" and tok.text in ("if", "guard"):
            # Skip `#if` (already filtered as DIRECTIVE) and member `.if` if ever present
            if prev_tok is not None and prev_tok.text == ".":
                continue
            add_mutant(_conditional_negation_mutant(file_path, src, code, idx))

    return mutants


def apply_mutant(src: str, mutant: Mutant) -> str:
    return src[: mutant.start] + mutant.replacement + src[mutant.end :]


def resolve_files(target: str, file_args: list[str]) -> list[Path]:
    if file_args:
        resolved: list[Path] = []
        for raw in file_args:
            p = Path(raw)
            if not p.is_absolute():
                p = REPO_ROOT / p
            if not p.exists():
                raise FileNotFoundError(f"Source file not found: {raw}")
            resolved.append(p.resolve())
        return resolved

    target_dir = REPO_ROOT / "Sources" / target
    if not target_dir.is_dir():
        raise FileNotFoundError(f"Target directory not found: {target_dir}")
    return sorted(target_dir.glob("*.swift"))


def resolve_filter(target: str, files: list[Path], explicit_filter: str | None) -> str:
    if explicit_filter:
        return explicit_filter
    if len(files) == 1:
        try:
            rel = files[0].relative_to(REPO_ROOT).as_posix()
        except ValueError:
            rel = ""
        if rel in FILE_TEST_FILTERS:
            return FILE_TEST_FILTERS[rel]
    return DEFAULT_TEST_FILTERS.get(target, f"{target}Tests")


def _supports_native_build_system() -> bool:
    try:
        proc = subprocess.run(
            ["swift", "test", "--help"],
            cwd=REPO_ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=10.0,
        )
        return "--build-system" in (proc.stdout or "")
    except Exception:
        return False


def _collect_descendants_and_tagged(root_pid: int, run_tag: str) -> tuple[set[int], set[int]]:
    """Collect descendant PIDs/PGIDs of `root_pid` and processes tagged with `run_tag`."""
    children_by_ppid: dict[int, list[tuple[int, int]]] = {}
    pgid_by_pid: dict[int, int] = {}
    try:
        ps_tree = subprocess.check_output(
            ["ps", "-eo", "pid=,ppid=,pgid="],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=5.0,
        )
        for line in ps_tree.splitlines():
            parts = line.split()
            if len(parts) != 3:
                continue
            try:
                pid, ppid, pgid = int(parts[0]), int(parts[1]), int(parts[2])
            except ValueError:
                continue
            pgid_by_pid[pid] = pgid
            children_by_ppid.setdefault(ppid, []).append((pid, pgid))
    except Exception:
        pass

    pids: set[int] = {root_pid}
    pgids: set[int] = {root_pid}
    if root_pid in pgid_by_pid:
        pgids.add(pgid_by_pid[root_pid])

    queue = [root_pid]
    while queue:
        parent = queue.pop()
        for child_pid, child_pgid in children_by_ppid.get(parent, []):
            if child_pid not in pids:
                pids.add(child_pid)
                pgids.add(child_pgid)
                queue.append(child_pid)

    # Also match processes carrying SHH_MUTATE_RUN_ID=<run_tag> (catches reparented/new-session children like xctest).
    marker = f"SHH_MUTATE_RUN_ID={run_tag}"
    try:
        ps_env = subprocess.check_output(
            ["ps", "-eEww", "-o", "pid=,pgid=,command="],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=5.0,
        )
        self_pid = os.getpid()
        for line in ps_env.splitlines():
            if marker not in line:
                continue
            parts = line.split(None, 2)
            if len(parts) < 2:
                continue
            try:
                pid, pgid = int(parts[0]), int(parts[1])
            except ValueError:
                continue
            if pid == self_pid:
                continue
            pids.add(pid)
            pgids.add(pgid)
    except Exception:
        pass

    return pids, pgids


def _kill_process_tree(root_pid: int, run_tag: str) -> None:
    """Kill `root_pid`, its process group, and any detached/new-session descendants (e.g. xctest)."""
    pids, pgids = _collect_descendants_and_tagged(root_pid, run_tag)
    for pgid in pgids:
        if pgid <= 0:
            continue
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    for pid in pids:
        if pid <= 0:
            continue
        try:
            os.kill(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def _run_subprocess_with_timeout(
    cmd: list[str],
    timeout_seconds: float,
    restorer: "_FileRestorer | None" = None,
) -> tuple[bool, int | None, str]:
    """Run `cmd` in its own session, killing the full process tree on timeout or interruption."""
    run_tag = f"{os.getpid()}-{time.monotonic_ns()}"
    env = os.environ.copy()
    env["SHH_MUTATE_RUN_ID"] = run_tag

    proc = subprocess.Popen(
        cmd,
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=env,
        start_new_session=True,
    )
    if restorer is not None:
        restorer.set_active_process(proc.pid, run_tag)
    try:
        output, _ = proc.communicate(timeout=timeout_seconds)
        return False, proc.returncode, output or ""
    except subprocess.TimeoutExpired:
        _kill_process_tree(proc.pid, run_tag)
        try:
            proc.communicate(timeout=5.0)
        except Exception:
            pass
        return True, None, ""
    except BaseException:
        _kill_process_tree(proc.pid, run_tag)
        try:
            proc.communicate(timeout=2.0)
        except Exception:
            pass
        raise
    finally:
        if restorer is not None:
            restorer.clear_active_process()


def run_swift_test(
    test_filter: str,
    timeout_seconds: float,
    use_native_build_system: bool,
    restorer: "_FileRestorer | None" = None,
) -> tuple[str, str]:
    """Run `swift test --filter <test_filter>` and classify outcome.

    Returns (status, output_tail) where status is one of:
    PASSED, FAILED, BUILD_ERROR, TIMEOUT
    """
    cmd = ["swift", "test"]
    if use_native_build_system:
        cmd.extend(["--build-system", "native"])
    cmd.extend(["--filter", test_filter])

    timed_out, returncode, output = _run_subprocess_with_timeout(
        cmd,
        timeout_seconds=timeout_seconds,
        restorer=restorer,
    )
    if timed_out:
        return "TIMEOUT", ""

    if returncode == 0:
        return "PASSED", output

    # Distinguish Swift compilation failures from test failures.
    if "error: emit-module command failed" in output or ": error:" in output:
        # Confirm it failed before running tests (Swift compilation errors include `: error:`).
        if "Test Suite '" not in output and "Executed " not in output:
            return "BUILD_ERROR", output

    return "FAILED", output


class _FileRestorer:
    """Guarantees original file bytes are restored on exit or fatal signal."""

    def __init__(self) -> None:
        self._backups: dict[Path, bytes] = {}
        self._old_handlers: dict[int, object] = {}
        self._active_process: tuple[int, str] | None = None

    def set_active_process(self, pid: int, run_tag: str) -> None:
        self._active_process = (pid, run_tag)

    def clear_active_process(self) -> None:
        self._active_process = None

    def kill_active_process(self) -> None:
        if self._active_process is not None:
            pid, run_tag = self._active_process
            self._active_process = None
            _kill_process_tree(pid, run_tag)

    def install_signal_handlers(self) -> None:
        def _handler(signum: int, _frame: object) -> None:
            self.kill_active_process()
            self.restore_all()
            sig_name = signal.Signals(signum).name
            sys.stderr.write(f"\nInterrupted by {sig_name}; restored original source files.\n")
            sys.exit(128 + signum)

        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            self._old_handlers[sig] = signal.getsignal(sig)
            signal.signal(sig, _handler)

    def uninstall_signal_handlers(self) -> None:
        for sig, handler in self._old_handlers.items():
            signal.signal(sig, handler)  # type: ignore[arg-type]
        self._old_handlers.clear()

    def track(self, path: Path) -> bytes:
        data = path.read_bytes()
        self._backups[path] = data
        return data

    def restore(self, path: Path) -> None:
        if path in self._backups:
            path.write_bytes(self._backups.pop(path))

    def restore_all(self) -> None:
        for path, data in list(self._backups.items()):
            path.write_bytes(data)
            self._backups.pop(path, None)


def run_mutation_suite(
    target: str,
    files: list[Path],
    test_filter: str,
    limit: int,
    timeout_seconds: float,
    dry_run: bool,
    verbose: bool,
) -> int:
    all_mutants: list[Mutant] = []
    file_sources: dict[Path, str] = {}

    for path in files:
        src = path.read_text(encoding="utf-8")
        file_sources[path] = src
        all_mutants.extend(generate_mutants(path, src))

    if limit > 0:
        all_mutants = all_mutants[:limit]

    rel_files = [
        str(p.relative_to(REPO_ROOT)) if p.is_relative_to(REPO_ROOT) else str(p)
        for p in files
    ]
    print(f"Target: {target} | Files: {', '.join(rel_files)}")
    print(f"Test filter: {test_filter} | Mutants generated: {len(all_mutants)}")

    if dry_run:
        for m in all_mutants:
            rel = m.file.relative_to(REPO_ROOT) if m.file.is_relative_to(REPO_ROOT) else m.file
            print(f"  [{m.category}] {rel}:{m.line}: {' '.join(m.original.split())} -> {' '.join(m.replacement.split())}")
        return 0

    if not all_mutants:
        print("No mutants generated.")
        return 0

    restorer = _FileRestorer()
    restorer.install_signal_handlers()

    use_native = _supports_native_build_system()
    print("Running baseline tests...")
    t0 = time.monotonic()
    try:
        baseline_status, baseline_out = run_swift_test(
            test_filter,
            timeout_seconds=max(timeout_seconds, 300.0),
            use_native_build_system=use_native,
            restorer=restorer,
        )
        baseline_elapsed = time.monotonic() - t0
        if baseline_status != "PASSED":
            sys.stderr.write(f"Baseline tests failed ({baseline_status}); aborting mutation run.\n")
            if baseline_out:
                sys.stderr.write(baseline_out[-2000:] + "\n")
            return 2
        print(f"Baseline passed in {baseline_elapsed:.2f}s.")

        killed = 0
        survived: list[Mutant] = []
        build_errors = 0
        timeouts = 0

        for idx, mutant in enumerate(all_mutants, start=1):
            orig_bytes = restorer.track(mutant.file)
            mutated_src = apply_mutant(file_sources[mutant.file], mutant)
            try:
                mutant.file.write_text(mutated_src, encoding="utf-8")
                status, _ = run_swift_test(
                    test_filter,
                    timeout_seconds=timeout_seconds,
                    use_native_build_system=use_native,
                    restorer=restorer,
                )
            finally:
                mutant.file.write_bytes(orig_bytes)
                restorer._backups.pop(mutant.file, None)

            if status == "FAILED":
                killed += 1
                outcome = "KILLED"
            elif status == "TIMEOUT":
                timeouts += 1
                outcome = "TIMEOUT"
            elif status == "BUILD_ERROR":
                build_errors += 1
                outcome = "BUILD_ERROR"
            else:
                survived.append(mutant)
                outcome = "SURVIVED"

            rel = mutant.file.relative_to(REPO_ROOT) if mutant.file.is_relative_to(REPO_ROOT) else mutant.file
            if verbose or outcome == "SURVIVED":
                print(
                    f"[{idx}/{len(all_mutants)}] {outcome:11s} {rel}:{mutant.line}: "
                    f"{' '.join(mutant.original.split())} -> {' '.join(mutant.replacement.split())}"
                )
            elif idx % 10 == 0 or idx == len(all_mutants):
                print(f"Progress: {idx}/{len(all_mutants)} mutants tested...")
    finally:
        restorer.kill_active_process()
        restorer.restore_all()
        restorer.uninstall_signal_handlers()

    effective_total = killed + timeouts + len(survived)
    killed_total = killed + timeouts
    score = (100.0 * killed_total / effective_total) if effective_total > 0 else 100.0

    print("\n=== Mutation Testing Summary ===")
    print(f"Total mutants : {len(all_mutants)}")
    print(f"KILLED        : {killed}")
    print(f"TIMEOUT       : {timeouts} (counted as killed)")
    print(f"SURVIVED      : {len(survived)}")
    print(f"BUILD_ERROR   : {build_errors} (excluded from score)")
    print(f"Mutation score: {killed_total}/{effective_total} ({score:.1f}%)")

    if survived:
        print("\nSurviving mutants:")
        for m in survived:
            rel = m.file.relative_to(REPO_ROOT) if m.file.is_relative_to(REPO_ROOT) else m.file
            print(f"  {rel}:{m.line}: {' '.join(m.original.split())} -> {' '.join(m.replacement.split())}")

    return 0


class _SelfTests(unittest.TestCase):
    def test_ignores_comments_and_strings(self) -> None:
        src = '''
        // a == b && true
        /* nested /* x != y */ z + 1 */
        let s = "hello == world && true \\("nested != ok") + 1"
        let raw = #"if a == b { true }"#
        let real = a == b
        '''
        mutants = generate_mutants(Path("Demo.swift"), src)
        self.assertEqual(len(mutants), 1)
        self.assertEqual(mutants[0].original, "==")
        self.assertEqual(mutants[0].replacement, "!=")

    def test_skips_generics_and_mutates_comparisons(self) -> None:
        src = """
        func foo<T: Comparable>(_ items: Array<T>, limit: Int) -> Bool {
            if items.count < limit && limit > 0 {
                return true
            }
            return false
        }
        """
        mutants = generate_mutants(Path("Generics.swift"), src)
        originals = [(m.category, m.original, m.replacement) for m in mutants]
        self.assertIn(("relational", "<", "<="), originals)
        self.assertIn(("relational", ">", ">="), originals)
        self.assertIn(("boolean", "&&", "||"), originals)
        self.assertIn(("boolean", "true", "false"), originals)
        self.assertIn(("boolean", "false", "true"), originals)
        self.assertIn(("conditional", "items.count < limit && limit > 0", "!(items.count < limit && limit > 0)"), originals)
        # Ensure `<T: Comparable>` and `Array<T>` were not mutated
        self.assertEqual(sum(1 for m in mutants if m.original == "<"), 1)
        self.assertEqual(sum(1 for m in mutants if m.original == ">"), 1)

    def test_arithmetic_and_unary_minus(self) -> None:
        src = """
        let neg = -1
        let next = index + 1
        let prev = index - 1
        """
        mutants = generate_mutants(Path("Arith.swift"), src)
        pairs = [(m.original, m.replacement) for m in mutants]
        self.assertEqual(pairs, [("+ 1", "- 1"), ("- 1", "+ 1")])

    def test_skips_if_let_and_handles_guard_and_await(self) -> None:
        src = """
        func check(x: Int?) async -> Bool {
            guard let x else { return false }
            guard await isReady() else { return false }
            if x == 1, x > 0 { return true }
            if x >= 2 { return true }
            return false
        }
        """
        mutants = generate_mutants(Path("Cond.swift"), src)
        conds = [(m.original, m.replacement) for m in mutants if m.category == "conditional"]
        self.assertEqual(
            conds,
            [
                ("isReady()", "!(isReady())"),
                ("x >= 2", "!(x >= 2)"),
            ],
        )

    def test_skips_operator_func_and_directives(self) -> None:
        src = """
        #if os(macOS) && arch(arm64)
        static func == (lhs: Foo, rhs: Foo) -> Bool {
            return lhs.id == rhs.id
        }
        #endif
        """
        mutants = generate_mutants(Path("Ops.swift"), src)
        self.assertEqual(len(mutants), 1)
        self.assertEqual(mutants[0].line, 4)

    def test_restorer_restores_file_on_exception(self) -> None:
        tmp_dir = REPO_ROOT / "tmp"
        tmp_dir.mkdir(exist_ok=True)
        probe = tmp_dir / "swift-mutate-selftest.swift"
        original = "let ok = true\n"
        probe.write_text(original, encoding="utf-8")
        restorer = _FileRestorer()
        try:
            saved = restorer.track(probe)
            try:
                probe.write_text("let ok = false\n", encoding="utf-8")
                raise RuntimeError("boom")
            except RuntimeError:
                pass
            finally:
                probe.write_bytes(saved)
            self.assertEqual(probe.read_text(encoding="utf-8"), original)
        finally:
            probe.unlink(missing_ok=True)

    def test_timeout_kills_detached_grandchild_process_group(self) -> None:
        tmp_dir = REPO_ROOT / "tmp"
        tmp_dir.mkdir(exist_ok=True)
        pid_file = tmp_dir / "swift-mutate-grandchild.pid"
        pid_file.unlink(missing_ok=True)
        child_script = (
            "import os, subprocess, sys, time; "
            f"p = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'], start_new_session=True); "
            f"open({str(pid_file)!r}, 'w').write(str(p.pid)); "
            "time.sleep(30)"
        )
        try:
            timed_out, _, _ = _run_subprocess_with_timeout(
                [sys.executable, "-c", child_script],
                timeout_seconds=0.5,
            )
            self.assertTrue(timed_out)
            self.assertTrue(pid_file.exists())
            grandchild_pid = int(pid_file.read_text(encoding="utf-8").strip())
            # Give the kernel a brief moment to reap the killed process.
            deadline = time.monotonic() + 1.0
            alive = True
            while time.monotonic() < deadline:
                try:
                    os.kill(grandchild_pid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    alive = False
                    break
            if alive:
                try:
                    os.kill(grandchild_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            self.assertFalse(alive, f"Detached grandchild {grandchild_pid} leaked after timeout")
        finally:
            pid_file.unlink(missing_ok=True)


def run_self_tests() -> int:
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(_SelfTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Swift package mutation testing runner.")
    parser.add_argument("--target", default="ShhCore", help="Swift package target under Sources/")
    parser.add_argument(
        "--file",
        action="append",
        default=[],
        help="Specific Swift file path to mutate (repeatable).",
    )
    parser.add_argument("--filter", default=None, help="Explicit `swift test --filter` value.")
    parser.add_argument("--limit", type=int, default=0, help="Maximum number of mutants to run (0 = all).")
    parser.add_argument("--timeout", type=float, default=30.0, help="Per-mutant test timeout in seconds.")
    parser.add_argument("--dry-run", action="store_true", help="List generated mutants without running tests.")
    parser.add_argument("--verbose", action="store_true", help="Print every mutant outcome.")
    parser.add_argument("--self-test", action="store_true", help="Run built-in mutation runner self-tests.")

    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_tests()

    files = resolve_files(args.target, args.file)
    test_filter = resolve_filter(args.target, files, args.filter)
    return run_mutation_suite(
        target=args.target,
        files=files,
        test_filter=test_filter,
        limit=args.limit,
        timeout_seconds=args.timeout,
        dry_run=args.dry_run,
        verbose=args.verbose,
    )


if __name__ == "__main__":
    raise SystemExit(main())
