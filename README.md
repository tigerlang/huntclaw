![huntclaw demo](third_party/demo.gif)

# huntclaw

A find-and-replace utility with one goal: be the fastest thing you can run for
this job. Not the most features, not the prettiest output — speed. Everything
else is secondary.

Written in Zig, no runtime, no dependencies, ~300KB binary.

## Build

Requires Zig 0.16.0.

```
pip install ziglang --break-system-packages
python3 -m ziglang build --release=fast
```

The binary lands at `zig-out/bin/huntclaw`. For a Windows build from Linux/macOS:

```
python3 -m ziglang build --release=fast -Dtarget=x86_64-windows
```
or:
Download from `https://ziglang.org/download/`

If you have `zig` on PATH already, drop the `python3 -m ziglang` prefix and
just run `zig build --release=fast`.

### Nix

A flake is available for Linux and macOS:

```
nix run github:tigerlang/huntclaw -- -p TODO src/
nix profile install github:tigerlang/huntclaw
```

## Benchmark

![huntclaw benchmark](third_party/benchmark.gif)

Measured on this machine (Linux x86_64) with ripgrep 15.2.0, GNU grep 3.12,
GNU sed 4.10, and sd 0.7.6 — warmed up (5 runs discarded), best-of-25 timing
for search and best-of-10/15 for replace (replace runs are fewer because
each one re-copies the dataset first). Search numbers count total
occurrences, not matching lines, and every tool is asked to produce the
same, minimal amount of output: `rg --count-matches --null-data` and `grep
-c` instead of `-o | wc -l`, which used to force ripgrep to print every
match through a second process — that was comparing output volume, not
search speed. All numbers below came straight out of `third_party/huntclaw_bench.py`,
unedited.

**Search** (ms, min of 25 runs):

| Scenario | huntclaw | ripgrep | GNU grep |
|---|---|---|---|
| large (42MB, 413076 occurrences) | 18.18 | 38.71 | 43.63 |
| manyfiles (4200 files) | 26.07 | 75.53 | 39.90 |
| sparse (23MB, 50 occurrences) | 5.15 | 13.31 | 7.31 |
| dense (12MB, 1150000 occurrences) | 19.33 | 40.59 | 16.67 |

**Replace** (ms, min of 10–15 runs):

| Scenario | huntclaw | sd | GNU sed |
|---|---|---|---|
| large (42MB, 413076 occurrences) | 144.80 | 347.92 | 540.19 |
| manyfiles (4200 files, find\|xargs for sd/sed) | 553.73 | 1479.38 | 1969.93 |
| dense (12MB, 1150000 occurrences) | 58.10 | 79.29 | 275.20 |

No single tool wins everywhere. huntclaw leads on large files, many-file
trees, and sparse matches; GNU grep is still fastest on dense matches, where
its literal scan has little overhead. huntclaw's edge is most consistent on
replace: no other tool here reads and rewrites a file in one pass the way
huntclaw does, and the manyfiles replace numbers show it (sd and xargs/sed
both pay per-process startup cost 4200 times over).

Full methodology and raw numbers are reproducible: generate the datasets
described in the table, run each tool with warmup, take the minimum of
several runs. Run `third_party/huntclaw_bench.py` yourself to check these numbers on
your own machine — pass `RIPGREP_BIN`/`GREP_BIN`/`HUNTCLAW_BIN` env vars if
those binaries aren't on your PATH under their usual names. Add
`--only-captures` to run just the capture regex scenarios.

## Fuzzing

`third_party/huntclaw_fuzz.py` compares literal and regex search/replace
against Python reference implementations and checks the CLI for crashes.
Regex replacement cases include `&`, `$n`, `${n}`, `\n`, `\g<n>`, and escaped
literals; patterns that depend on Python-specific nullable-repeat semantics
are skipped because regex engines differ on those edge cases:

```
python3 third_party/huntclaw_fuzz.py --iterations 300
```

## Usage

```
huntclaw <pattern> <replacement> [path...] [options]
huntclaw -p <pattern> [path...]            (search only, no replace)
```

Paths may include `-` to read from standard input. With no paths, piped
standard input is searched instead of the current directory. In replace mode
the rewritten stream is written to stdout without status lines.

Examples:

```
huntclaw TODO FIXME src/                  # replace TODO with FIXME under src/
huntclaw -p "unwrap()" src/               # just count/list matches
huntclaw -i hello Hello .                 # case-insensitive replace
huntclaw -i привет Привет .               # Unicode case-insensitive replace
printf 'hello\n' | huntclaw -p hello      # search standard input
huntclaw -n oldname newname .             # dry run, no writes
huntclaw -e rs -e toml old new .          # only .rs and .toml files
huntclaw -q foo bar .                     # suppress per-file output
huntclaw -p -l "unwrap()" src/            # show line number and match text
huntclaw -p --max-depth 1 TODO .          # only scan the top-level directory
huntclaw -p --stats-only TODO . | jq      # JSON summary for scripting
huntclaw -b foo bar .                     # back up each file to .bak before replacing
huntclaw init                             # scaffold a .huntclaw-rc template
huntclaw -r -p '\d+' src/                 # regex search for numbers
huntclaw -r '^old' 'new' .                # regex replace at line starts
huntclaw -r -p '(TODO|FIXME)' .           # regex alternation
huntclaw -r '\bfoo\b' bar .               # replace whole-word regex matches
huntclaw -r '(\w+) (\w+)' '$2 $1' .       # regex replace with capture references
```

Options:

| Flag | Meaning |
|---|---|
| `-p, --pattern-only` | search only, don't replace |
| `-i, --ignore-case` | case-insensitive match (Unicode-aware literals) |
| `-r, --regex` | treat the pattern as a regex |
| `-n, --dry-run` | report what would change, write nothing |
| `-e, --ext <ext>` | restrict to files with this extension (repeatable) |
| `-q, --quiet` | suppress per-file lines, keep the summary |
| `-b, --backup` | write a `.bak` copy of each file before replacing |
| `-n-s-l, --no-skip-list` | do not skip `.git`, `node_modules`, and other default dirs |
| `-l, --line` | show line number and matching line text (search mode) |
| `--max-depth <N>` | limit directory recursion depth (0 = given dirs only) |
| `--stats-only` | print only a JSON summary, no per-file output |
| `-ex, --exclude <glob>` | exclude files/dirs matching this glob (repeatable) |
| `-v, --version` | print version and exit |
| `-h, --help` | show usage |
| `init` | create a `.huntclaw-rc` template in the current directory |

huntclaw skips binary files automatically and ignores `.git`, `node_modules`,
`.zig-cache`, `zig-out`, `target`, `.svn`, `.hg` when walking directories
unless `-n-s-l`/`--no-skip-list` is set. Matching is literal substring
matching by default — that's part of why it's fast. `-r`/`--regex` opts into
the regex engine described below.

## Regex

`-r`/`--regex` switches the pattern from literal substring matching to a
small engine covering the seven constructs used by nearly all one-line search
patterns:

- `.` — any byte except newline
- `[...]` — character classes, ranges, and negation (`[a-z]`, `[^0-9]`)
- `*`, `+`, `?` — greedy zero-or-more, one-or-more, and optional
- `( )`, `|` — groups and alternation
- `^`, `$` — start-of-line and end-of-line anchors
- `\b`, `\B` — word boundaries (`\bfoo\b` matches whole words)
- `\d`, `\w`, `\s` (plus `\D`, `\W`, `\S`) — ASCII digit, word, and
  whitespace classes; a backslash also escapes any metacharacter

Regex replacements expand capture references: `&` and `$0`/`\0` insert the
whole match, while `$1`, `${1}`, `\1`, and `\g<1>` insert the corresponding
group. `$$` inserts a literal `$`; a backslash escapes `$`, `\`, and `&`.
Referencing a group that the pattern does not define is rejected before any
file is written.

Pattern syntax and character classes are byte-oriented (ASCII). `-i` folds
Unicode letters when matching literal patterns and regex literals. Patterns
compile to a Thompson NFA and run on a Pike VM, so there is no backtracking and
no pathological blow-up. Common shapes take
dedicated fast paths: single-class repetition (`\w+`, `[A-Z]+`), adjacent
runs with a required minimum (`[A-Z][A-Z]+`), fixed-length patterns (`T.RGET`,
`^TARGET`), prefix runs (`const (\w+)`), suffix runs (`\w+\(`, `(\w+)\(`),
and literal alternations. These paths also extract capture groups when they
cover every group in the pattern; patterns with additional groups fall back to
the Pike VM so replacement backreferences stay correct. Everything else is
narrowed with a first-byte set before the VM runs.

Regex search, same datasets and methodology as the table above, best of 25:

| Scenario | huntclaw -r | ripgrep |
|---|---|---|
| large, `\w+` | 87.19 | 858.33 |
| large, `[A-Z]+` | 85.89 | 141.55 |
| large, `T.RGET` | 24.30 | 71.42 |
| large, `zebra\|orange\|TARGET` | 158.37 | 113.82 |
| sparse, `^TARGET` | 5.25 | 13.63 |

huntclaw is faster on word-token, uppercase-run, wildcard, and sparse anchored
searches; ripgrep is faster on literal alternation. The literal path remains
the fastest option.

**Capture-aware regex fast paths** on the script's generated `captures`
dataset (350,000 code-like lines, 16.16 MB, 350,000 matches per pattern; best
of 25 search runs and best of 15 replace runs; ripgrep 16.0.0 and GNU sed
4.10):

| Operation | huntclaw | ripgrep | GNU sed |
|---|---|---|---|
| search `const (\w+)` | 40.64 | 79.54 | — |
| replace `const (\w+)` → `let $1` | 121.11 | — | 1816.51 |
| search `(\w+)\(` | 34.62 | 67.83 | — |
| replace `(\w+)\(` → `$1 (` | 131.88 | — | 3504.62 |

Both replace scenarios extract and reuse a capture group across every line.
The prefix-run and suffix-run fast paths keep those rewrites in one pass
instead of falling back to the Pike VM, and run `python3
third_party/huntclaw_bench.py --only-captures` to reproduce the table.

## How it's fast

- Boyer-Moore-Horspool skip table for the scalar fallback, so mismatches
  skip multiple bytes instead of one.
- A rare-byte SIMD prefilter: the least frequent byte in the pattern is
  compared across a full vector width, then candidates are verified. This
  works for both literal searches and mandatory regex literals. Every
  candidate found inside one vector is checked before moving to the next,
  so a run of false positives doesn't force a rescan.
- Read-only searches map larger files instead of copying them into a heap buffer.
- Capture-aware fast paths extract groups for repeated atoms, literal-prefix
  runs, and suffix runs without dropping into the Pike VM; patterns with
  additional groups still use the VM.
- Single-pass replace: output is built directly with a growable buffer
  instead of scanning once to count matches and again to build the result.
- Files are read with one stat and one sized allocation instead of a
  growable buffer that reallocates as it fills.
- Read and write share the same open file handle when a file is modified,
  instead of closing and reopening the path to write the result back.
- Directory walks over many files are split across worker threads once the
  file count crosses a small threshold, so multi-core machines scale
  close to linearly on large trees.
- Atomic counters for stats instead of a lock, since increments happen far
  more often than the summary is read.


# About AI
  Artificial intelligence is used in the development of the project (AI-assisted). AI does not write all the code.
