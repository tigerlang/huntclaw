#!/usr/bin/env python3
"""Differential fuzzer for huntclaw.

Compares huntclaw against Python's str/re reference implementations for
literal and regex search/replace, and checks the CLI for crashes on
randomized inputs.
"""

import argparse
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BIN = os.path.join(ROOT, "zig-out", "bin", "huntclaw")

ATOMS = list("abcXYZ019_ .-()[]{}*+?\\^$|")
HAY_BYTES = list("abcXYZ019_ .-()[]{}*+?\\^$|/\n\t") + ["\xff"]


class Failure(Exception):
    pass


class ReferenceTimeout(Exception):
    pass


def _alarm(signum, frame):
    raise ReferenceTimeout()


def run(binary, args, cwd):
    proc = subprocess.run(
        [binary] + args,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
    )
    return proc


def stats(binary, args, cwd):
    proc = run(binary, args, cwd)
    if proc.returncode not in (0, 1, 2):
        raise Failure(
            f"unexpected exit {proc.returncode} for {args!r}\n"
            f"stderr: {proc.stderr[:400]!r}"
        )
    if b"panic" in proc.stderr or b"trace" in proc.stderr:
        raise Failure(f"crash for {args!r}: {proc.stderr[:800]!r}")
    out = proc.stdout.strip()
    if not out:
        raise Failure(f"no JSON for {args!r}, stderr={proc.stderr[:400]!r}")
    try:
        return json.loads(out), proc.returncode
    except json.JSONDecodeError:
        raise Failure(f"bad JSON for {args!r}: {out[:400]!r}")


def write_file(path, data):
    with open(path, "wb") as fh:
        fh.write(data)


def read_file(path):
    with open(path, "rb") as fh:
        return fh.read()


def literal_count(data, pattern):
    if not pattern:
        return 0
    return data.count(pattern)


def literal_replace(data, pattern, replacement):
    if not pattern:
        return data
    return data.replace(pattern, replacement)


def regex_spans(data, pattern):
    rx = re.compile(pattern.encode("latin-1"), re.ASCII | re.MULTILINE)
    spans = []
    pos = 0
    while pos <= len(data):
        match = rx.search(data, pos)
        if match is None:
            break
        spans.append((match.start(), match.end()))
        pos = match.end() if match.end() > match.start() else match.start() + 1
    return spans


def regex_count(data, pattern):
    try:
        return len(regex_spans(data, pattern))
    except re.error:
        return None


def regex_replace(data, pattern, replacement):
    rx = re.compile(pattern.encode("latin-1"), re.ASCII | re.MULTILINE)
    repl = replacement.encode("latin-1")
    out = []
    last = 0
    pos = 0
    while pos <= len(data):
        match = rx.search(data, pos)
        if match is None:
            break
        out.append(data[last:match.start()])
        out.append(match.expand(repl))
        last = match.end()
        if match.end() > match.start():
            pos = match.end()
        else:
            if match.end() < len(data):
                out.append(data[match.end():match.end() + 1])
                last = match.end() + 1
            pos = match.end() + 1
    out.append(data[last:])
    return b"".join(out)


def fuzz_literal(binary, rng, workdir):
    data = "".join(rng.choice(HAY_BYTES) for _ in range(rng.randrange(0, 64))).encode(
        "latin-1"
    )
    pattern = "".join(rng.choice(ATOMS) for _ in range(rng.randrange(0, 6)))
    replacement = "".join(rng.choice(ATOMS) for _ in range(rng.randrange(0, 6)))

    write_file(os.path.join(workdir, "hay.txt"), data)
    want = literal_count(data, pattern.encode())
    got, _ = stats(binary, ["-p", "-q", "--stats-only", "--", pattern, "hay.txt"], workdir)
    if got["matches"] != want:
        raise Failure(
            f"literal count mismatch pattern={pattern!r} data={data!r} "
            f"want={want} got={got['matches']}"
        )

    write_file(os.path.join(workdir, "hay.txt"), data)
    proc = run(binary, ["-q", "--", pattern, replacement, "hay.txt"], workdir)
    if proc.returncode not in (0, 1, 2):
        raise Failure(f"literal replace exit {proc.returncode}: {proc.stderr[:400]!r}")
    expected = literal_replace(data, pattern.encode(), replacement.encode())
    actual = read_file(os.path.join(workdir, "hay.txt"))
    if actual != expected:
        raise Failure(
            f"literal replace mismatch pattern={pattern!r} repl={replacement!r}\n"
            f"data={data!r}\nwant={expected!r}\ngot={actual!r}"
        )


def gen_atom(rng, depth):
    choice = rng.randrange(6)
    if choice == 0:
        return re.escape(rng.choice("abcXYZ019_ .-"))
    if choice == 1:
        return "."
    if choice == 2:
        lo = rng.choice("aA0xX")
        hi = rng.choice("zZ9yY")
        if ord(hi) < ord(lo):
            lo, hi = hi, lo
        neg = "^" if rng.random() < 0.2 else ""
        return f"[{neg}{lo}-{hi}]"
    if choice == 3:
        return rng.choice([r"\d", r"\w", r"\s", r"\D", r"\W", r"\S"])
    if choice == 4 and depth < 2:
        inner = gen_regex(rng, depth + 1, allow_empty=False)
        return f"({inner})"
    return re.escape(rng.choice("abcXYZ019_"))


def gen_term(rng, depth):
    atom = gen_atom(rng, depth)
    roll = rng.random()
    if roll < 0.15:
        return atom + "+"
    if roll < 0.25:
        return atom + "*"
    if roll < 0.35:
        return atom + "?"
    return atom


def gen_regex(rng, depth=0, allow_empty=False):
    terms = [gen_term(rng, depth) for _ in range(rng.randrange(1, 4))]
    if rng.random() < 0.15:
        terms[0] = "^" + terms[0]
    if rng.random() < 0.15:
        terms[-1] = terms[-1] + "$"
    left = "".join(terms)
    if rng.random() < 0.25:
        right = "".join(gen_term(rng, depth) for _ in range(rng.randrange(1, 3)))
        return f"{left}|{right}"
    return left


def has_nullable_repeat(pattern):
    stack = [False]
    i = 0
    while i < len(pattern):
        c = pattern[i]
        if c == "\\":
            i += 2
            continue
        if c == "[":
            i += 1
            if i < len(pattern) and pattern[i] == "^":
                i += 1
            while i < len(pattern):
                if pattern[i] == "\\":
                    i += 2
                    continue
                if pattern[i] == "]":
                    i += 1
                    break
                i += 1
            continue
        if c == "(":
            stack.append(False)
        elif c == ")":
            inner = stack.pop()
            if inner and i + 1 < len(pattern) and pattern[i + 1] in "*+":
                return True
            if inner or (i + 1 < len(pattern) and pattern[i + 1] in "*+"):
                stack[-1] = True
        elif c in "?*" and len(stack) > 1:
            stack[-1] = True
        i += 1
    return False


def gen_replacement(rng, groups):
    hc = []
    py = []
    for _ in range(rng.randrange(0, 5)):
        roll = rng.random()
        if groups > 0 and roll < 0.4:
            idx = rng.randrange(0, groups + 1)
            if idx == 0 and rng.random() < 0.5:
                hc.append("&")
            else:
                hc.append(rng.choice([f"${idx}", f"${{{idx}}}", f"\\{idx}", f"\\g<{idx}>"]))
            py.append(f"\\g<{idx}>")
        elif roll < 0.5:
            kind = rng.randrange(3)
            if kind == 0:
                hc.append("\\$")
                py.append("$")
            elif kind == 1:
                hc.append("\\&")
                py.append("&")
            else:
                hc.append("\\\\")
                py.append("\\\\")
        else:
            literal = rng.choice("abXY_")
            hc.append(literal)
            py.append(literal)
    return "".join(hc), "".join(py)


def fuzz_regex(binary, rng, workdir):
    data = "".join(rng.choice(HAY_BYTES) for _ in range(rng.randrange(1, 48))).encode(
        "latin-1"
    )
    pattern = gen_regex(rng)
    if re.search(r"[*+?][*+?]", pattern) or has_nullable_repeat(pattern):
        return
    try:
        signal.signal(signal.SIGALRM, _alarm)
        signal.setitimer(signal.ITIMER_REAL, 0.5)
        groups = re.compile(pattern.encode("latin-1"), re.ASCII | re.MULTILINE).groups
        replacement, py_replacement = gen_replacement(rng, groups)
        want = regex_count(data, pattern)
        expected = regex_replace(data, pattern, py_replacement)
    except (re.error, ReferenceTimeout):
        return
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
    if want is None:
        return

    write_file(os.path.join(workdir, "hay.txt"), data)
    got, _ = stats(binary, ["-p", "-r", "-q", "--stats-only", "--", pattern, "hay.txt"], workdir)
    if got["matches"] != want:
        raise Failure(
            f"regex count mismatch pattern={pattern!r} data={data!r} "
            f"want={want} got={got['matches']}"
        )

    write_file(os.path.join(workdir, "hay.txt"), data)
    proc = run(binary, ["-r", "-q", "--", pattern, replacement, "hay.txt"], workdir)
    if proc.returncode not in (0, 1, 2):
        raise Failure(f"regex replace exit {proc.returncode}: {proc.stderr[:400]!r}")
    actual = read_file(os.path.join(workdir, "hay.txt"))
    if actual != expected:
        raise Failure(
            f"regex replace mismatch pattern={pattern!r} repl={replacement!r} py={py_replacement!r}\n"
            f"data={data!r}\nwant={expected!r}\ngot={actual!r}"
        )


def fuzz_cli(binary, rng, workdir):
    tokens = [
        "-p", "-i", "-r", "-n", "-q", "-b", "-l", "--stats-only",
        "-n-s-l", "--max-depth", "0", "1", "-1", "x", "--", "-e", "-ex",
        "--exclude", "--ext", "--help", "-v", "init", "abc", "", "*", "[",
        "\\", "(", "a|b", "foo", "bar", "hay.txt", ".", "missing",
    ]
    args = [rng.choice(tokens) for _ in range(rng.randrange(0, 8))]
    try:
        proc = run(binary, args, workdir)
    except subprocess.TimeoutExpired:
        raise Failure(f"cli hang args={args!r}")
    if proc.returncode not in (0, 1, 2):
        raise Failure(f"cli crash exit {proc.returncode} args={args!r}: {proc.stderr[:800]!r}")
    if b"panic" in proc.stderr:
        raise Failure(f"cli panic args={args!r}: {proc.stderr[:800]!r}")


def main():
    ap = argparse.ArgumentParser(description="Differential fuzzer for huntclaw")
    ap.add_argument("--bin", default=DEFAULT_BIN)
    ap.add_argument("--iterations", type=int, default=300)
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--only", choices=["literal", "regex", "cli"])
    args = ap.parse_args()

    if not os.path.isfile(args.bin):
        sys.exit(f"binary not found: {args.bin}")

    seed = args.seed if args.seed is not None else random.randrange(1 << 30)
    rng = random.Random(seed)
    print(f"seed {seed}")

    modes = [args.only] if args.only else ["literal", "regex", "cli"]
    handlers = {"literal": fuzz_literal, "regex": fuzz_regex, "cli": fuzz_cli}

    workdir = tempfile.mkdtemp(prefix="huntclaw-fuzz-")
    try:
        for mode in modes:
            for i in range(args.iterations):
                try:
                    handlers[mode](args.bin, rng, workdir)
                except Failure as exc:
                    print(f"[{mode}] iteration {i} FAILED: {exc}", file=sys.stderr)
                    return 1
                if (i + 1) % 100 == 0:
                    print(f"[{mode}] {i + 1} cases")
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
