#!/bin/bash
# Opt-in local-image workload. The unchanged no-image comparison uses benchmark.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
trials=${1:-3}
count=${BENCHMARK_C_IMAGES:-144}
[[ $# -le 1 && "$trials" =~ ^([1-9]|10)$ && "$count" =~ ^([89]|[1-9][0-9]|1[0-4][0-9]|150)$ ]] || {
    echo 'usage: BENCHMARK_C_IMAGES=8..150 bash Scripts/benchmark-c.sh [trials, 1..10]' >&2; exit 64;
}
products="$PWD/.artifacts/DerivedData/Build/Products/Release"
[[ -f "$products/MermaidDiagrams.o" && -f "$products/SwiftMath.o" ]] || {
    echo 'Release dependency products are missing. Run the normal Release build first.' >&2; exit 66;
}
mkdir -p .artifacts
out=$(mktemp -d .artifacts/reader-benchmark-c.XXXXXXXX)
echo "Phase C benchmark artifacts: $out" >&2
math_bundle="$products/SwiftMath_SwiftMath.bundle"
if [[ ! -d "$math_bundle" ]]; then
    math_bundle="$products/Markdown Reader.app/Contents/Resources/SwiftMath_SwiftMath.bundle"
fi
cp -R "$math_bundle" "$out/"
xcrun swiftc -O -parse-as-library -module-cache-path "$out/ModuleCache" -I "$products" \
    Shared/*.swift Benchmarks/CPhaseBenchmark.swift \
    "$products/MermaidDiagrams.o" "$products/SwiftMath.o" -o "$out/CPhaseBenchmark"

# Generate small encoded PNGs with distinct pixels and paths. Large decoded
# rasters put pressure on the app's cache, not on the system as a whole. No
# third-party generator, network source, external fixture or settings change.
python3 - "$out" "$count" <<'PY'
import pathlib, struct, sys, zlib

root = pathlib.Path(sys.argv[1]) / 'fixture'
(root / 'images').mkdir(parents=True)
width, height = 1536, 1024

def chunk(kind, payload):
    return (struct.pack('!I', len(payload)) + kind + payload
            + struct.pack('!I', zlib.crc32(kind + payload)))

with (root / 'image-pressure.md').open('w', encoding='utf-8', newline='\n') as guide:
    guide.write('# Local image pressure guide\n\nEach target is a different local PNG.\n\n')
    for i in range(1, int(sys.argv[2]) + 1):
        n = f'{i:03d}'
        payload = bytearray()
        for band in range(16):
            a = bytes(((i * 13 + band * 7) % 256, (i * 31 + band * 11) % 256, (i * 67 + band * 13) % 256))
            b = bytes((255 - a[0], 255 - a[1], 255 - a[2]))
            line = b'\x00' + (a * 48 + b * 48) * 16
            payload += line * (height // 16)
        png = (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('!2I5B', width, height, 8, 2, 0, 0, 0))
               + chunk(b'IDAT', zlib.compress(payload, 3)) + chunk(b'IEND', b''))
        (root / 'images' / f'tile-{n}.png').write_bytes(png)
        guide.write(f'## Image station {n}\n\n![Pressure image {n}](images/tile-{n}.png)\n\n')
        for j in range(1, 21):
            guide.write(f'Station {n} · spacing paragraph {j:02d}. This text separates the local image targets.\n\n')
PY

{
    sw_vers; uname -m; sysctl -n hw.model hw.memsize machdep.cpu.brand_string
    xcrun swiftc --version
    git rev-parse HEAD; git status --short
    shasum -a 256 Shared/*.swift Benchmarks/CPhaseBenchmark.swift Scripts/benchmark-c.sh \
        "$products/MermaidDiagrams.o" "$products/SwiftMath.o" "$out/CPhaseBenchmark"
    printf '\nTrials: %s\nImages: %s\nTwo windowless 900x720 pt app-reader views (1x fallback); no OS memory pressure.\n' "$trials" "$count"
    printf 'Each trial starts a fresh process; generation warmed the fixture files before decode.\n'
} > "$out/environment.txt"

for ((i = 1; i <= trials; i++)); do
    echo "Local image trial $i/$trials" >&2
    log="$out/trial-$i.log"
    if ! python3 - "$out/CPhaseBenchmark" "$out/fixture/image-pressure.md" "$count" > "$log" 2>&1 <<'PY'
import subprocess, sys
try:
    result = subprocess.run(sys.argv[1:], timeout=60)
except subprocess.TimeoutExpired:
    print('Local image trial exceeded 60 s; child killed and reaped.', file=sys.stderr)
    sys.exit(124)
sys.exit(result.returncode if result.returncode >= 0 else 1)
PY
    then
        cat "$log" >&2; exit 1
    fi
    grep -q '^C_PHASE_RESULT ' "$log" || { cat "$log" >&2; exit 1; }
    sed -n 's/^C_PHASE_RESULT //p' "$log" >> "$out/trials.jsonl"
done
shasum -a 256 "$out/fixture/image-pressure.md" "$out/fixture/images/"*.png > "$out/fixtures.sha256"

python3 - "$out/trials.jsonl" <<'PY' | tee "$out/summary.txt"
import collections, json, math, sys

def stats(values):
    values = list(values)
    data = sorted(v for v in values if v is not None)
    def p(q):
        return round(data[max(0, math.ceil(len(data) * q) - 1)], 3) if data else None
    return f'n={len(data)}/{len(values)} p50={p(.5)} p95={p(.95)} max={p(1)}'

rows = [json.loads(line) for line in open(sys.argv[1])]
failures = [failure for row in rows for failure in row['failures']]
print(f'Local image pressure: {len(rows)} fresh offscreen processes; no frame/presentation proof')
print('  unique successfully mounted stations:', stats(len({v['target'] for v in row['visits'] if 'imageVisibleMS' in v}) for row in rows))
for key in ('loadReturnMS', 'indexMS', 'coldImageMS', 'secondHostLoadReturnMS', 'secondHostImageMS',
            'baselineMiB', 'sampledPeakMiB', 'kernelPeakMiB', 'incrementalKernelPeakMiB',
            'pressureWallMS', 'pressureBeforeMiB', 'pressureAfterMiB', 'afterClose250MiB', 'afterClose1500MiB'):
    print(f'  {key}: {stats(row.get(key) for row in rows)}')
for key in ('crossHostFirstImageRetained', 'bothVisibleImagesSurvivedPressure', 'secondHostSurvivedFirstClose'):
    print(f'  {key}: {sum(row.get(key) is True for row in rows)}/{len(rows)}')
for key, start, end in (('natural capacity evictions before injection', 'baselineCache', 'beforePressure'),
                        ('cache epoch change on injection', 'beforePressure', 'afterPressure'),
                        ('local hits during second host open', 'beforeSecondHostOpen', 'afterSecondHostOpen')):
    field = {'baselineCache': 'evictions', 'beforePressure': 'pressureEpoch', 'beforeSecondHostOpen': 'localHits'}[start]
    values = [row[end][field] - row[start][field] if end in row and start in row else None for row in rows]
    print(f'  {key}: {stats(values)}')
for when in ('baselineCache', 'beforeSecondHostOpen', 'afterSecondHostOpen', 'beforePressure',
             'afterPressure', 'afterFirstClose', 'afterBothClose'):
    print(f'  {when}:')
    for key in ('entries', 'nativeBytes', 'localBytes', 'liveLocalBytes', 'evictions', 'localHits', 'pressureEpoch'):
        print(f'    {key}: {stats(row.get(when, {}).get(key) for row in rows)}')
visits = collections.defaultdict(list)
for row in rows:
    for visit in row['visits']:
        visits[visit['stage']].append(visit)
for stage, items in visits.items():
    print(f'  {stage}: attempts={len(items)} ready={sum("imageVisibleMS" in i for i in items)} '
          f'unmounted before dispatch={sum(not i["wasMounted"] for i in items)}')
    for key in ('headingVisibleMS', 'imageVisibleMS', 'maxPollGapMS', 'jumpWallMS', 'jumpCPUMS',
                'imageWidthPt', 'imageHeightPt', 'footprintMiB'):
        print(f'    {key}: {stats(i.get(key) for i in items)}')
    for key in ('localBytes', 'liveLocalBytes', 'localHits', 'evictions'):
        print(f'    cache {key} after visit: {stats(i.get("cacheAfter", {}).get(key) for i in items)}')
for failure in failures:
    print(f'  FAILED: {failure}')
if failures:
    sys.exit(1)
PY
