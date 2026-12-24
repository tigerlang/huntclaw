import argparse, subprocess, time, statistics, shutil, os, sys, random
from collections import defaultdict

HC = os.environ.get(
    "HUNTCLAW_BIN",
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zig-out", "bin", "huntclaw"),
)
RG = os.environ.get("RIPGREP_BIN", "rg")
GREP = os.environ.get("GREP_BIN", "grep")
BASE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "huntclaw_bench")

def timed_run(cmd, shell=False):
    t0 = time.perf_counter()
    r = subprocess.run(cmd, capture_output=True, text=True, shell=shell)
    t1 = time.perf_counter()
    return (t1 - t0) * 1000, r

def bench(name, cmd, n=25, warmup=5, shell=False, verify=None):
    for _ in range(warmup):
        timed_run(cmd, shell)
    times = []
    last = None
    for _ in range(n):
        t, r = timed_run(cmd, shell)
        times.append(t)
        last = r
    times.sort()
    result = {
        "name": name,
        "min": times[0],
        "p50": statistics.median(times),
        "p90": times[int(len(times) * 0.9)],
        "max": times[-1],
        "mean": statistics.mean(times),
        "stdev": statistics.stdev(times) if len(times) > 1 else 0.0,
        "n": n,
    }
    ok = True
    if verify is not None:
        ok = verify(last)
    flag = "" if ok else "  [VERIFY FAILED]"
    print(f"{name:36s} min={result['min']:8.2f}  p50={result['p50']:8.2f}  p90={result['p90']:8.2f}  "
          f"max={result['max']:8.2f}  mean={result['mean']:8.2f}  sd={result['stdev']:6.2f}  (n={n}){flag}")
    return result

def bench_replace(name, setup, cmd, n=15, warmup=3, shell=False, verify=None):
    for _ in range(warmup):
        setup()
        timed_run(cmd, shell)
    times = []
    for _ in range(n):
        setup()
        t, _ = timed_run(cmd, shell)
        times.append(t)
    times.sort()
    result = {
        "name": name,
        "min": times[0],
        "p50": statistics.median(times),
        "p90": times[int(len(times) * 0.9)],
        "max": times[-1],
        "mean": statistics.mean(times),
        "stdev": statistics.stdev(times) if len(times) > 1 else 0.0,
        "n": n,
    }
    ok = True
    if verify is not None:
        ok = verify()
    flag = "" if ok else "  [VERIFY FAILED]"
    print(f"{name:36s} min={result['min']:8.2f}  p50={result['p50']:8.2f}  p90={result['p90']:8.2f}  "
          f"max={result['max']:8.2f}  mean={result['mean']:8.2f}  sd={result['stdev']:6.2f}  (n={n}){flag}")
    return result

def build_captures_dataset():
    os.makedirs(f"{BASE}/captures", exist_ok=True)
    rng = random.Random(2027)
    names = ["alpha", "bravo", "count", "delta", "engine", "falcon", "gamma", "harbor", "indigo", "joker", "kilo", "lima"]
    with open(f"{BASE}/captures/data.txt", "w") as f:
        for i in range(350000):
            a = rng.choice(names)
            b = rng.choice(names)
            c = rng.choice(names)
            f.write(f"const {a}_{i % 128:03d} = {b}_fn({c}_{i % 64:02d}, {i});\n")


def build_datasets():
    for sub in ["large", "manyfiles", "sparse", "dense"]:
        os.makedirs(f"{BASE}/{sub}", exist_ok=True)

    random.seed(2026)
    words = ["zebra", "orange", "crystal", "harbor", "velvet", "marble", "signal", "copper", "TARGET", "engine", "vapor", "ribbon", "current", "static", "hollow"]
    with open(f"{BASE}/large/data.txt", "w") as f:
        for _ in range(620000):
            f.write(" ".join(random.choice(words) for _ in range(10)) + "\n")

    random.seed(77)
    words = ["struct", "enum", "trait", "impl", "match", "TARGET", "yield", "async", "await", "crate", "module", "borrow", "lifetime", "generic"]
    for i in range(4200):
        with open(f"{BASE}/manyfiles/mod_{i}.rs", "w") as f:
            nlines = random.randint(15, 100)
            for _ in range(nlines):
                f.write(" ".join(random.choice(words) for _ in range(9)) + "\n")

    random.seed(555)
    words = ["north", "south", "east", "west", "ridge", "delta", "summit", "canyon", "plateau", "basin"]
    with open(f"{BASE}/sparse/data.txt", "w") as f:
        for i in range(340000):
            if i % 6800 == 0:
                f.write("TARGET " + " ".join(random.choice(words) for _ in range(9)) + "\n")
            else:
                f.write(" ".join(random.choice(words) for _ in range(11)) + "\n")

    with open(f"{BASE}/dense/data.txt", "w") as f:
        for _ in range(230000):
            f.write("TARGET one TARGET two TARGET three TARGET four TARGET\n")

    build_captures_dataset()

def occurrence_count(path, pattern="TARGET"):
    with open(path) as f:
        return f.read().count(pattern)

def run_search(rows):
    print("=" * 100)
    print("SEARCH")
    print("=" * 100)

    large_n = occurrence_count(f"{BASE}/large/data.txt")
    print(f"\n-- large: {large_n} occurrences --")
    r = bench("huntclaw -p -q", [HC, "-p", "-q", "TARGET", f"{BASE}/large/data.txt"])
    rows.append(("search-large", "huntclaw", r["min"]))
    r = bench("ripgrep --null-data --count-matches", [RG, "--null-data", "--count-matches", "TARGET", f"{BASE}/large/data.txt"])
    rows.append(("search-large", "ripgrep", r["min"]))
    r = bench("GNU grep -c", [GREP, "-c", "TARGET", f"{BASE}/large/data.txt"])
    rows.append(("search-large", "GNU grep", r["min"]))

    print(f"\n-- manyfiles: 4200 files --")
    r = bench("huntclaw -p -q", [HC, "-p", "-q", "TARGET", f"{BASE}/manyfiles"])
    rows.append(("search-many", "huntclaw", r["min"]))
    r = bench("ripgrep -c", [RG, "-c", "TARGET", f"{BASE}/manyfiles"])
    rows.append(("search-many", "ripgrep", r["min"]))
    r = bench("GNU grep -r -c", [GREP, "-r", "-c", "TARGET", f"{BASE}/manyfiles"])
    rows.append(("search-many", "GNU grep", r["min"]))

    sparse_n = occurrence_count(f"{BASE}/sparse/data.txt")
    print(f"\n-- sparse: {sparse_n} occurrences --")
    r = bench("huntclaw -p -q", [HC, "-p", "-q", "TARGET", f"{BASE}/sparse/data.txt"])
    rows.append(("search-sparse", "huntclaw", r["min"]))
    r = bench("ripgrep --null-data --count-matches", [RG, "--null-data", "--count-matches", "TARGET", f"{BASE}/sparse/data.txt"])
    rows.append(("search-sparse", "ripgrep", r["min"]))
    r = bench("GNU grep -c", [GREP, "-c", "TARGET", f"{BASE}/sparse/data.txt"])
    rows.append(("search-sparse", "GNU grep", r["min"]))

    dense_n = occurrence_count(f"{BASE}/dense/data.txt")
    print(f"\n-- dense: {dense_n} occurrences --")
    r = bench("huntclaw -p -q", [HC, "-p", "-q", "TARGET", f"{BASE}/dense/data.txt"])
    rows.append(("search-dense", "huntclaw", r["min"]))
    r = bench("ripgrep --null-data --count-matches", [RG, "--null-data", "--count-matches", "TARGET", f"{BASE}/dense/data.txt"])
    rows.append(("search-dense", "ripgrep", r["min"]))
    r = bench("GNU grep -c", [GREP, "-c", "TARGET", f"{BASE}/dense/data.txt"])
    rows.append(("search-dense", "GNU grep", r["min"]))

def run_regex(rows):
    print("=" * 100)
    print("REGEX SEARCH (huntclaw -r vs ripgrep)")
    print("=" * 100)

    print("\n-- large: word tokens (\\w+) --")
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", r"\w+", f"{BASE}/large/data.txt"])
    rows.append(("regex-word", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--no-unicode", "--count-matches", r"\w+", f"{BASE}/large/data.txt"])
    rows.append(("regex-word", "ripgrep", r["min"]))

    print("\n-- large: uppercase runs ([A-Z]+) --")
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", "[A-Z]+", f"{BASE}/large/data.txt"])
    rows.append(("regex-upper", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--count-matches", "[A-Z]+", f"{BASE}/large/data.txt"])
    rows.append(("regex-upper", "ripgrep", r["min"]))

    print("\n-- large: single-char wildcard (T.RGET) --")
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", r"T.RGET", f"{BASE}/large/data.txt"])
    rows.append(("regex-dot", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--count-matches", r"T.RGET", f"{BASE}/large/data.txt"])
    rows.append(("regex-dot", "ripgrep", r["min"]))

    print("\n-- large: alternation (zebra|orange|TARGET) --")
    pattern = "zebra|orange|TARGET"
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", pattern, f"{BASE}/large/data.txt"])
    rows.append(("regex-alt", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--count-matches", pattern, f"{BASE}/large/data.txt"])
    rows.append(("regex-alt", "ripgrep", r["min"]))

    print("\n-- sparse: line anchor (^TARGET) --")
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", "^TARGET", f"{BASE}/sparse/data.txt"])
    rows.append(("regex-anchor", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--count-matches", "^TARGET", f"{BASE}/sparse/data.txt"])
    rows.append(("regex-anchor", "ripgrep", r["min"]))


def run_replace(rows):
    print("=" * 100)
    print("REPLACE")
    print("=" * 100)

    large_n = occurrence_count(f"{BASE}/large/data.txt")

    def setup_large():
        shutil.copyfile(f"{BASE}/large/data.txt", f"{BASE}/large/data_r.txt")

    def verify_large():
        c = open(f"{BASE}/large/data_r.txt").read()
        return c.count("TARGET") == 0 and c.count("REPLACED") == large_n

    print(f"\n-- large: {large_n} occurrences --")
    r = bench_replace("huntclaw", setup_large, [HC, "-q", "TARGET", "REPLACED", f"{BASE}/large/data_r.txt"], verify=verify_large)
    rows.append(("replace-large", "huntclaw", r["min"]))
    r = bench_replace("sd", setup_large, ["sd", "TARGET", "REPLACED", f"{BASE}/large/data_r.txt"], verify=verify_large)
    rows.append(("replace-large", "sd", r["min"]))
    r = bench_replace("sed -i", setup_large, ["sed", "-i", "s/TARGET/REPLACED/g", f"{BASE}/large/data_r.txt"], verify=verify_large)
    rows.append(("replace-large", "GNU sed", r["min"]))

    def setup_many():
        if os.path.exists(f"{BASE}/manyfiles_r"):
            shutil.rmtree(f"{BASE}/manyfiles_r")
        shutil.copytree(f"{BASE}/manyfiles", f"{BASE}/manyfiles_r")

    def verify_many():
        r1 = subprocess.run(["grep", "-r", "-l", "TARGET", f"{BASE}/manyfiles_r"], capture_output=True, text=True)
        r2 = subprocess.run(["grep", "-r", "-l", "REPLACED", f"{BASE}/manyfiles_r"], capture_output=True, text=True)
        remaining = len(r1.stdout.strip().splitlines()) if r1.stdout.strip() else 0
        replaced = len(r2.stdout.strip().splitlines()) if r2.stdout.strip() else 0
        return remaining == 0 and replaced > 4000

    print(f"\n-- manyfiles: 4200 files --")
    r = bench_replace("huntclaw", setup_many, [HC, "-q", "TARGET", "REPLACED", f"{BASE}/manyfiles_r"], n=10, verify=verify_many)
    rows.append(("replace-many", "huntclaw", r["min"]))
    r = bench_replace("sd (find|xargs)", setup_many, f"find {BASE}/manyfiles_r -type f | xargs sd TARGET REPLACED", shell=True, n=10, verify=verify_many)
    rows.append(("replace-many", "sd", r["min"]))
    r = bench_replace("sed -i (find|xargs)", setup_many, f"find {BASE}/manyfiles_r -type f | xargs sed -i s/TARGET/REPLACED/g", shell=True, n=10, verify=verify_many)
    rows.append(("replace-many", "GNU sed", r["min"]))

    dense_n = occurrence_count(f"{BASE}/dense/data.txt")

    def setup_dense():
        shutil.copyfile(f"{BASE}/dense/data.txt", f"{BASE}/dense/data_r.txt")

    def verify_dense():
        c = open(f"{BASE}/dense/data_r.txt").read()
        return c.count("TARGET") == 0 and c.count("REPLACED") == dense_n

    print(f"\n-- dense: {dense_n} occurrences --")
    r = bench_replace("huntclaw", setup_dense, [HC, "-q", "TARGET", "REPLACED", f"{BASE}/dense/data_r.txt"], verify=verify_dense)
    rows.append(("replace-dense", "huntclaw", r["min"]))
    r = bench_replace("sd", setup_dense, ["sd", "TARGET", "REPLACED", f"{BASE}/dense/data_r.txt"], verify=verify_dense)
    rows.append(("replace-dense", "sd", r["min"]))
    r = bench_replace("sed -i", setup_dense, ["sed", "-i", "s/TARGET/REPLACED/g", f"{BASE}/dense/data_r.txt"], verify=verify_dense)
    rows.append(("replace-dense", "GNU sed", r["min"]))

def run_captures(rows):
    print("=" * 100)
    print("CAPTURE REGEX FAST PATHS")
    print("=" * 100)

    data = f"{BASE}/captures/data.txt"
    dst = f"{BASE}/captures/data_r.txt"
    lines = 350000

    def setup():
        shutil.copyfile(data, dst)

    def verify_prefix():
        out = open(dst).read()
        return out.count("let ") == lines and "const " not in out

    def verify_suffix():
        out = open(dst).read()
        return out.count("_fn (") == lines and "_fn(" not in out

    print("\n-- captures: search const (\\w+) --")
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", r"const (\w+)", data])
    rows.append(("capture-search-prefix", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--no-unicode", "--count-matches", r"const (\w+)", data])
    rows.append(("capture-search-prefix", "ripgrep", r["min"]))

    print("\n-- captures: replace const (\\w+) -> let $1 --")
    r = bench_replace("huntclaw", setup, [HC, "-r", "-q", r"const (\w+)", "let $1", dst], verify=verify_prefix)
    rows.append(("capture-replace-prefix", "huntclaw", r["min"]))
    r = bench_replace("GNU sed", setup, ["sed", "-i", "-E", r"s/const (\w+)/let \1/g", dst], verify=verify_prefix)
    rows.append(("capture-replace-prefix", "GNU sed", r["min"]))

    print("\n-- captures: search (\\w+)\\( --")
    r = bench("huntclaw -r -p -q", [HC, "-r", "-p", "-q", r"(\w+)\(", data])
    rows.append(("capture-search-suffix", "huntclaw", r["min"]))
    r = bench("ripgrep --count-matches", [RG, "--null-data", "--no-unicode", "--count-matches", r"(\w+)\(", data])
    rows.append(("capture-search-suffix", "ripgrep", r["min"]))

    print("\n-- captures: replace (\\w+)\\( -> $1 ( --")
    r = bench_replace("huntclaw", setup, [HC, "-r", "-q", r"(\w+)\(", "$1 (", dst], verify=verify_suffix)
    rows.append(("capture-replace-suffix", "huntclaw", r["min"]))
    r = bench_replace("GNU sed", setup, ["sed", "-i", "-E", r"s/(\w+)\(/\1 (/g", dst], verify=verify_suffix)
    rows.append(("capture-replace-suffix", "GNU sed", r["min"]))


def print_leaderboard(rows):
    print("=" * 100)
    print("LEADERBOARD")
    print("=" * 100)

    labels = {
        "search-large": "search large file",
        "search-many": "search many files",
        "search-sparse": "search sparse matches",
        "search-dense": "search dense matches",
        "replace-large": "replace large file",
        "replace-many": "replace many files",
        "replace-dense": "replace dense matches",
        "regex-word": "regex word tokens",
        "regex-upper": "regex uppercase runs",
        "regex-dot": "regex wildcard",
        "regex-alt": "regex alternation",
        "regex-anchor": "regex line anchor",
        "capture-search-prefix": "capture search const (\\w+)",
        "capture-replace-prefix": "capture replace const (\\w+)",
        "capture-search-suffix": "capture search (\\w+)\\(",
        "capture-replace-suffix": "capture replace (\\w+)\\(",
    }
    order = list(labels.keys())

    cats = defaultdict(list)
    for cat, tool, ms in rows:
        cats[cat].append((tool, ms))

    wins = defaultdict(int)
    for cat in order:
        if cat not in cats:
            continue
        items = sorted(cats[cat], key=lambda x: x[1])
        winner = items[0]
        wins[winner[0]] += 1
        others = ", ".join(f"{t}={m:.2f}ms" for t, m in items[1:])
        print(f"{labels[cat]:26s} -> {winner[0]:10s} {winner[1]:8.2f}ms   [{others}]")

    print()
    print("wins by tool:")
    for tool, c in sorted(wins.items(), key=lambda x: -x[1]):
        print(f"  {tool:12s} {c}")

def main():
    ap = argparse.ArgumentParser(description="Benchmark huntclaw")
    ap.add_argument("--only-captures", action="store_true", help="run only the capture regex scenarios")
    args = ap.parse_args()

    if os.path.exists(BASE):
        shutil.rmtree(BASE)
    os.makedirs(BASE)
    rows = []

    if args.only_captures:
        build_captures_dataset()
        run_captures(rows)
    else:
        build_datasets()
        run_search(rows)
        run_regex(rows)
        run_replace(rows)
        run_captures(rows)
    print_leaderboard(rows)

    shutil.rmtree(BASE)

if __name__ == "__main__":
    main()
