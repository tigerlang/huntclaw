# Release Notes

## v1.3.2

- ci: fetch the dev branch only when validating a dev tag
- perf: capture-aware regex fast paths for repeated atoms, literal-prefix runs, and suffix runs
- fix: keep replacement capture storage alive for the full pass so `$n` backreferences never disappear in optimized builds
- test: extend the differential fuzzer to cover replacement backreferences
- chore: bump to 1.3.2


## v1.3.1

- feat: read from stdin when piped or referenced as `-`
- fix: fold Unicode case in case-insensitive matching
- feat: capture groups in the regex engine
- feat: expand regex replacement backreferences (`&`, `$1`, `${1}`, `\1`, `\g<1>`) and reject undefined group references before writing
- docs: document stdin input, Unicode `-i`, and regex replacements; drop the dev label from `-r`
- chore: bump to 1.3.1


## v1.3.0

- ci: validate release tags against the source and flake versions before building
- ci: mark dev tag releases as prerelease and keep stable tags on master
- ci: build workflow_dispatch releases from the requested tag instead of the branch head


## v1.2.2

- fix: nullable alternatives in the Pike VM lost their priority when both branches reached the same state; the VM now claims states in priority order instead of at push time
- fix: exclude patterns ending in `/` also excluded regular files with that name; directory-only patterns now require a directory
- fix: running without a pattern returned exit code 1 instead of the documented 2 for invalid arguments
- build: the Nix flake builds from source with the nixpkgs Zig instead of fetching prebuilt release tarballs
- test: add a differential fuzzer for literal and regex search/replace
- chore: move the benchmark script to third_party/


## v1.2.1

- fix: regex scanning stopped at the first position with no live threads, dropping later matches for nullable, anchored, and word-boundary patterns
- fix: greedy suffix runs like `.+_`, `a*a`, and `a+a` were shortened by the direct matcher; ambiguous runs now use the Pike VM
- fix: the needle prefilter ignored its offset, missing matches or returning shifted spans
- fix: per-file read, size, backup, and write errors now go to stderr so `--stats-only` JSON stays valid
- fix: duplicate files across multiple roots were still processed twice; paths are now deduplicated after canonicalization


## v1.2

- feat: word-boundary assertions `\b` and `\B` in the regex engine
- fix: anchored exclude patterns like `/build/` matched at every depth instead of only the root


## v1.1

- perf: rare-byte SIMD prefilter for literal and regex searches, with a scalar BMH fallback
- perf: direct matcher for suffix runs such as `\w+\(` and `[A-Za-z_][A-Za-z0-9_]*\(`
- perf: memory-map files for read-only searches instead of copying them


## v1.0

- feat: dev regex support behind `-r`/`--regex`, covering `.`, character classes, `*`/`+`/`?`, groups and alternation, `^`/`$` line anchors, and `\d`/`\w`/`\s` escapes
- perf: dedicated fast paths for repeated classes, fixed-length patterns, and literal alternations, with a Thompson NFA + Pike VM fallback that cannot backtrack exponentially
- bench: add regex search scenarios to `huntclaw_bench.py`


## v0.9

- fix: -l printed the same line twice when it had more than one match on it
- feat: exit codes now reflect the outcome — 0 for a match/replace, 1 for zero matches, 2 for an error (bad args or a file/dir that couldn't be processed); per-file errors are also counted in --stats-only


## v0.8

- fix: duplicate input paths were walked and processed independently, causing double-counted stats and unsynchronized concurrent read/write on the same files
- fix: oversized-file error now reports actual size and the limit instead of a bare StreamTooLong


## v0.7

- fix: n_threads-1 underflowed to a huge allocation when getCpuCount() returned 0
- feat: add -b/--backup, writes a .bak copy of each file right before it's replaced


## v0.6

- fix: glob matcher could hang on pathological * patterns, now linear time
- fix: dry-run per-file message said 'replaced' instead of 'would replace'
- feat: add init command to scaffold a .huntclaw-rc template


## v0.5

- feat: read .huntclaw-rc for project skip-dirs, default flags, and excludes


## v0.4

- fix: support -- to allow patterns and replacements that start with a dash
- docs: refresh main benchmark for v0.4, add v0.3 vs v0.4 comparison
- perf: size the replace buffer exactly when output can't grow past one match
- docs: document -l, --max-depth, and --stats-only flags
- feat: add --stats-only flag for JSON summary output
- feat: add --max-depth flag to limit directory recursion
- feat: add -l/--line flag for grep-style line number and match text output


## v0.3

- docs: correct benchmark description to match sparse-search winner
- docs: refresh benchmark numbers after quiet-flag and SIMD-scan fixes
- fix: SIMD scan walks every candidate in a lane instead of restarting on the first false positive
- fix: -q/--quiet no longer suppresses the summary line


## v0.2

- docs: refresh benchmark image with v0.2 numbers
- cli: add -v/--version flag, bump to 0.2, document new flags
- perf: reuse one file handle for read and write instead of reopening
- perf: read files with a single sized allocation instead of growable buffer
- cli: add -n-s-l/--no-skip-list flag to disable default dir skip list
- benchmark for manual testing
- docs: render benchmark table as image instead of markdown table
- docs: new download instruction for Zig


## v0.1

- docs: README with build guide, benchmarks, usage
- perf: SIMD two-byte prefilter for match scanning
- cli: fix argument iteration on Windows (allocator-backed iterator)
- perf: parallelize directory walk across worker threads
- cli: argument parsing and sequential directory walk
- search: Boyer-Moore-Horspool matcher and single-pass replace
- init: project scaffold, zig 0.16 build config

