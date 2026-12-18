#!/bin/bash
# Opt-in only. Run via: bash Scripts/benchmark.sh [trials-per-fixture-and-host]
set -euo pipefail
cd "$(dirname "$0")/.."
trials=${1:-7}
reopen=${BENCHMARK_REOPEN_CYCLES:-0}
first_motion=${BENCHMARK_FIRST_MOTION:-0}
[[ $# -le 1 && "$trials" =~ ^[1-9][0-9]?$ && "$reopen" =~ ^[0-5]$ && "$first_motion" =~ ^[01]$ ]] || {
    echo 'usage: BENCHMARK_FIRST_MOTION=0|1 BENCHMARK_REOPEN_CYCLES=0..5 bash Scripts/benchmark.sh [trials, 1..99]' >&2; exit 64;
}
[[ "$first_motion" = 0 || "$reopen" = 0 ]] || { echo 'Do not combine first motion with reopen cycles.' >&2; exit 64; }
# External watchdog keeps working if the benchmark's main thread cannot poll.
# Allow one 30 s initial deadline, motion/seek/settle, and extra reopen time.
trial_timeout=$((45 + 35 * reopen))
run_trial() {
    python3 - "$trial_timeout" "$@" <<'PY'
import subprocess, sys

seconds = int(sys.argv[1])
try:
    result = subprocess.run(sys.argv[2:], timeout=seconds)
except subprocess.TimeoutExpired:
    # subprocess.run kills and waits for the child before raising this.
    print(f'ReaderBenchmark watchdog: exceeded {seconds} s; killed and reaped child', file=sys.stderr)
    sys.exit(124)
if result.returncode < 0:
    print(f'ReaderBenchmark ended by signal {-result.returncode}', file=sys.stderr)
    sys.exit(1)
sys.exit(result.returncode)
PY
}

small=${BENCHMARK_20_MB:-"$HOME/Desktop/Markdown Reader - 20 MB Field Guide.md"}
large=${BENCHMARK_200_MB:-"$HOME/Desktop/Markdown Reader - 200 MB Field Guide.md"}
inputs=("$small")
if [[ "$first_motion" = 0 ]]; then inputs+=("$large"); fi
for f in "${inputs[@]}"; do
    [[ -f "$f" && -r "$f" ]] || { echo "Missing fixture: $f" >&2; exit 66; }
done
[[ $(stat -f %z "$small") = 20000000 ]] || { echo 'Expected 20,000,000-byte fixture.' >&2; exit 66; }
if [[ "$first_motion" = 0 && $(stat -f %z "$large") != 200000000 ]]; then
    echo 'Expected 200,000,000-byte fixture.' >&2; exit 66
fi

# Standalone artifacts (including resource copies and module cache) never replace an app or fixture.
mkdir -p .artifacts
out=$(mktemp -d .artifacts/reader-benchmark.XXXXXXXX)
echo "Benchmark artifacts: $out" >&2
stat -f '%N: size=%z mtime_unix=%m device=%d inode=%i' "${inputs[@]}" > "$out/fixtures.before.txt"
products="$PWD/.artifacts/DerivedData/Build/Products/Release"
if [[ ${BENCHMARK_REUSE_RELEASE:-0} != 1 ]]; then
    if ! make build >"$out/build.log" 2>&1; then
        tail -100 "$out/build.log" >&2
        exit 1
    fi
fi
math_bundle="$products/SwiftMath_SwiftMath.bundle"
if [[ ! -d "$math_bundle" ]]; then
    math_bundle="$products/Markdown Reader.app/Contents/Resources/SwiftMath_SwiftMath.bundle"
fi
cp -R "$math_bundle" "$out/"
xcrun swiftc -O -parse-as-library -module-cache-path "$out/ModuleCache" -I "$products" \
    Shared/*.swift Preview/*.swift Benchmarks/ReaderBenchmark.swift \
    "$products/MermaidDiagrams.o" "$products/SwiftMath.o" -o "$out/ReaderBenchmark"

{
    sw_vers; uname -m; sysctl -n hw.model hw.memsize machdep.cpu.brand_string
    xcrun swiftc --version
    git rev-parse HEAD
    git status --short
    shasum -a 256 Shared/*.swift Preview/*.swift Benchmarks/ReaderBenchmark.swift "$out/ReaderBenchmark"
    printf 'First-motion mode: %s\nTrials per group: %s\nReopen cycles: %s\nTrial watchdog seconds: %s\nDisk cache: uncontrolled (no purge/forced warmup).\n' "$first_motion" "$trials" "$reopen" "$trial_timeout"
} > "$out/environment.txt"

record_trial() {
    local mode=$1 fixture=$2
    shift 2
    echo "Trial $i/$trials [$mode]: $(basename "$fixture")" >&2
    local log="$out/trial-$i-$mode-$(stat -f %z "$fixture").log"
    if ! run_trial "$out/ReaderBenchmark" "$mode" "$fixture" "$@" >"$log" 2>&1 ||
        ! grep -q '^READER_BENCHMARK_RESULT ' "$log"; then
        cat "$log" >&2; exit 1
    fi
    sed -n 's/^READER_BENCHMARK_RESULT //p' "$log" >> "$out/trials.jsonl"
}
for ((i = 1; i <= trials; i++)); do
    if [[ "$first_motion" = 1 ]]; then
        if (( i % 2 )); then modes=(first-motion-early first-motion-settled); else modes=(first-motion-settled first-motion-early); fi
        for mode in "${modes[@]}"; do record_trial "$mode" "$small"; done
    else
        # Independently alternate which fixture and which host go first.
        if (( i % 2 )); then fixtures=("$small" "$large"); else fixtures=("$large" "$small"); fi
        if (( ((i - 1) / 2) % 2 )); then modes=(preview reader); else modes=(reader preview); fi
        for fixture in "${fixtures[@]}"; do
            for mode in "${modes[@]}"; do record_trial "$mode" "$fixture" "$reopen"; done
        done
    fi
done
# Read/hashes after the timed trials so they don't warm the fixtures first.
shasum -a 256 "${inputs[@]}" > "$out/fixtures.sha256"
stat -f '%N: size=%z mtime_unix=%m device=%d inode=%i' "${inputs[@]}" > "$out/fixtures.after.txt"
if ! cmp -s "$out/fixtures.before.txt" "$out/fixtures.after.txt"; then
    echo 'Fixture identity, size, or mtime changed; timing results are not comparable.' >&2
    exit 1
fi

python3 - "$out/trials.jsonl" <<'PY' | tee "$out/summary.txt"
from collections import Counter, defaultdict
from math import ceil
import json, sys

def pct(values, p):
    ordered = sorted(v for v in values if v is not None)
    return round(ordered[max(0, ceil(p * len(ordered)) - 1)], 3) if ordered else None

def stats(values):
    vals = [v for v in values if v is not None]
    return f'n={len(vals)}/{len(values)} p50={pct(vals, .50)} p95={pct(vals, .95)} p99={pct(vals, .99)} max={pct(vals, 1)}'

groups = defaultdict(list)
with open(sys.argv[1]) as f:
    for line in f:
        row = json.loads(line)
        groups[row.get('bytes'), row['mode']].append(row)

if all(size is None for size, _ in groups):
    for (_, mode), rows in sorted(groups.items()):
        ticks = [tick for r in rows for tick in r['ticks']]
        straddled = sum(bool(r['ticks'] and not r['ticks'][0]['eofBefore'] and r['eofAtWindowEnd']) for r in rows)
        started_eof = sum(bool(r['ticks'] and r['ticks'][0]['eofBefore']) for r in rows)
        print(f'{mode}: n={len(rows)} fresh processes; EOF before first move={started_eof}; straddled={straddled}; '
              f'initial heading={sum(r["initialHeadingInstalled"] for r in rows)}; ticks={len(ticks)}/{18 * len(rows)}')
        print('  first dispatch slip (ms):', stats([r['firstDispatchMS'] - r['intendedFirstDispatchMS'] for r in rows]))
        for key in ('loadReturnMS', 'loadCPUMS', 'firstDispatchMS', 'preMotionCPUMS', 'firstEOFMS', 'windowWallMS', 'windowCPUMS',
                    'tailWallMS', 'tailCPUMS'):
            print(f'  {key}: {stats([r.get(key) for r in rows])}')
        for key in ('gapWallMS', 'gapCPUMS', 'moveWallMS', 'moveCPUMS', 'coverageProbeCPUMS'):
            print(f'  {key}: {stats([t.get(key) for t in ticks])}')
        crossing = [b for r in rows for a, b in zip(r['ticks'], r['ticks'][1:]) if not a['eofAfter'] and b['eofBefore']]
        print('  EOF-observed crossing gaps (wall/CPU):', stats([t.get('gapWallMS') for t in crossing]),
              stats([t.get('gapCPUMS') for t in crossing]))
        for key in ('installed', 'readable', 'nonPlaceholder'):
            values = [t['coverage'][key] for t in ticks]
            print(f'  immediate {key}: zero={sum(v == 0 for v in values)} <99%={sum(v < .99 for v in values)} / {len(values)}')
        for key in ('installed99MS', 'readable99MS', 'graphicsFinalizedMS', 'unresolvedGraphics'):
            print(f'  dwell {key}: {stats([r["dwell"].get(key) for r in rows])}')
    sys.exit(0)

failures = 0
for (size, mode), rows in sorted(groups.items()):
    print(f'\n{size:,} bytes / {mode} / {len(rows)} fresh processes')
    for trial, row in enumerate(rows, 1):
        for failure in row['failures']:
            print(f'  FAILED trial {trial}: {failure}')
            failures += 1
    for key in ('firstHeadingMS', 'firstCoverage99MS', 'loadReturnMS', 'firstLargeGeometryMS',
                'firstLargeGeometryMiB', 'indexCompleteMS', 'indexMiB', 'deepSentinelMS', 'baselineMiB',
                'sampledPeakMiB', 'kernelPeakMiB', 'afterCancelMiB'):
        print(f'  {key}: {stats([r.get(key) for r in rows])}')
    print('  incrementalKernelPeakMiB:', stats([r['kernelPeakMiB'] - r['baselineMiB'] for r in rows]))
    queue = [r for r in rows if 'queuedDeepDispatchMS' in r]
    print(f'  queued deep heading visible after dispatch (ms), attempts={len(queue)}/{len(rows)}:', stats([
        r['queuedDeepVisibleMS'] - r['queuedDeepDispatchMS'] if 'queuedDeepVisibleMS' in r else None for r in queue]))
    for key in ('seekHeadingMS', 'seekCoverage99MS'):
        seeks = [v for r in rows for v in r[key] + [None] * (3 - len(r[key]))]
        print(f'  {key}: {stats(seeks)}')
    if any(r['reopen'] for r in rows):
        print('  initial close at 1.5 s:', stats([r.get('afterCancel1500MiB') for r in rows]))
        for i in range(max(len(r['reopen']) for r in rows)):
            cycles = [r['reopen'][i] if len(r['reopen']) > i else {} for r in rows]
            print(f'  reopen {i + 1} (same process, not included in initial trial peak):')
            for key in ('beforeLoadMiB', 'eofMS', 'eofMiB', 'sampledPeakMiB', 'afterCancel250MiB', 'afterCancel1500MiB'):
                print(f'    {key}: {stats([c.get(key) for c in cycles])}')
    dwells = [r.get('postMotion', {}) for r in rows]
    print(f'  post-motion dwell: settled={sum(d.get("settled", False) for d in dwells)}/{len(dwells)}')
    for key in ('installed99MS', 'readable99MS', 'graphicsFinalizedMS', 'unresolvedGraphics', 'selectedPendingGraphics'):
        print(f'    {key}: {stats([d.get(key) for d in dwells])}')
    for when in ('immediate', 'final'):
        for key in ('installed', 'readable', 'nonPlaceholder'):
            vals = [d[when][key] for d in dwells if when in d]
            print(f'    {when} {key}: {stats(vals)} zero={sum(v == 0 for v in vals)} <99%={sum(v < .99 for v in vals)}')
    for name in ('beforeIndex', 'afterIndex'):
        phases = [r[name] for r in rows]
        print(f'  {name}:')
        def all_values(key):
            return [value for phase in phases for value in phase[key]]
        print(f"    ticks={sum(p['ticks'] for p in phases)} missed={sum(p['missedTicks'] for p in phases)} "
              f"scroller/heading-jumps={sum(p['scrollerJumps'] for p in phases)} moved-pt={sum(p['movedPoints'] for p in phases):.0f}")
        for key in ('tickGapMS', 'busyMS', 'slotBusyMS'):
            vals = all_values(key)
            over50 = f' >50ms={sum(v > 50 for v in vals)}' if key != 'slotBusyMS' else ''
            print(f'    {key}: {stats(vals)}{over50}')
        cpu = [v for phase in phases for v in (phase.get('slotCPUMS') or [None] * len(phase['slotBusyMS']))]
        print(f'    slotCPUMS (estimated main-thread CPU): {stats(cpu)}')
        for key in ('installedCoverage', 'readableCoverage', 'nonPlaceholderCoverage'):
            vals = all_values(key)
            print(f'    {key}: n={len(vals)} p05={pct(vals, .05)} p50={pct(vals, .50)} '
                  f'zero={sum(v == 0 for v in vals)} <99%={sum(v < .99 for v in vals)}')
        events = all_values('recovery')
        for move in ('fling', 'reversal', 'scrub'):
            records = [r for r in events if r['move'] == move]
            if not records:
                continue
            print(f'    {move} recovery after actual position change, n={len(records)}:')
            for coverage, metric in (('installed', 'installed99MS'), ('readable', 'readable99MS'),
                                     ('nonPlaceholder', 'nonPlaceholder99MS')):
                immediate_losses = [r for r in records if r['immediate'][coverage] < .99]
                censored = Counter(r['endReason'] for r in immediate_losses if metric not in r)
                print(f'      {coverage}: immediate <99%={len(immediate_losses)} '
                      f'minimum <99%={sum(r["minimum"][coverage] < .99 for r in records)} '
                      f'blank={sum(r["minimum"][coverage] == 0 for r in records)}; '
                      f'dispatch to recovery for immediate losses (ms): {stats([r.get(metric) for r in immediate_losses])}; '
                      f'censored={dict(censored)}')
if failures:
    print(f'\n{failures} timed measurement failures. See raw trials and logs for details.', file=sys.stderr)
    sys.exit(1)
PY
