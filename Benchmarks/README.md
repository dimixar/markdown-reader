# Reader benchmarks

[Open the Field Guides](#large-file-fixtures) · [Run the benchmark](#run-the-large-file-benchmark) · [Metrics](#what-the-metrics-mean) · [Image cache](#local-image-cache-diagnostic-opt-in)

## Large-file fixtures

The repository includes both original Field Guides, compressed losslessly with gzip. To read them without building or running a benchmark, run this from the repository root:

```sh
bash Scripts/benchmark.sh --extract
```

Copy a printed `.md` path. In Markdown Reader press **⌘O**, then **⇧⌘G**, paste the path and press **Return**. Open the extracted Markdown file, not the `.gz` archive. To extract only the smaller guide, use `BENCHMARK_FIRST_MOTION=1 bash Scripts/benchmark.sh --extract`.

| Included archive | Extracted bytes | Optional path override |
| --- | ---: | --- |
| [20 MB Field Guide](Fixtures/Markdown%20Reader%20-%2020%20MB%20Field%20Guide.md.gz) | 20,000,000 | `BENCHMARK_20_MB` |
| [200 MB Field Guide](Fixtures/Markdown%20Reader%20-%20200%20MB%20Field%20Guide.md.gz) | 200,000,000 | `BENCHMARK_200_MB` |

[The script](../Scripts/benchmark.sh) verifies each newly extracted guide against its SHA-256 digest and keeps the file under `.artifacts/benchmark-fixtures/<digest>/`. Allow 220 MB for both. These copies are ignored by Git and aren't packaged in the app. The original bytes are preserved for comparable measurements, so some relative links in the guides may not resolve in the extraction folder.

## Run the large-file benchmark

Both benchmarks are opt-in, separate from `make check`. Use a Git checkout, Python 3 and the [normal macOS build environment](../docs/development.md#build-from-source). Run commands from the repository root.

```sh
bash Scripts/benchmark.sh 7
```

This prepares the guides automatically and runs seven trials per size and host. The script builds Release unless `BENCHMARK_REUSE_RELEASE=1` selects existing dependency products under `.artifacts/DerivedData`. It always compiles the [probe](ReaderBenchmark.swift) from the current `Shared` and `Preview` sources with `swiftc -O`.

**Custom paths:** Set either override in the table to an absolute path to an uncompressed `.md` file. That size skips extraction, including with `--extract`. Overrides must match the byte lengths above. The probe expects the initial heading `Markdown Reader field guide` and a distant `Finish` heading reachable at `#finish`. Compare the hashes in `fixtures.sha256` across runs; matching byte counts alone don't establish the same workload.

**File cache:** Extracting and verifying a new guide warms the file cache. Reusing an unchanged copy needs only metadata checks before timing. The script records fixture hashes after timing and checks for metadata changes. It doesn't purge the cache. A fresh process doesn't imply cold disk I/O.

Each trial starts a fresh process. The script interleaves the two sizes and the direct `ReaderView` and `PreviewViewController` modes, alternating their order independently. A watchdog stops a stuck trial after 45 seconds plus 35 seconds per requested reopen cycle, preserving its log.

Look in the printed `.artifacts/reader-benchmark.*` directory for `summary.txt`, `trials.jsonl`, per-trial logs, hashes and the executable. Keep the executable and sibling SwiftMath resource bundle together to rerun a build without recompiling. For a single trial, use `path/to/ReaderBenchmark reader /absolute/path/to/guide.md` or replace `reader` with `preview`.

## What the metrics mean

- **First heading / first coverage ≥99%:** elapsed from the load request in an initialized, offscreen host to the known heading's installation within the viewport, or to the heading plus near-complete vertical block-frame coverage. Graphic placeholders can count toward installed coverage. `readableCoverage` excludes only displayed graphic placeholders with an empty image frame; it retains inline-math prose and rendered source fallbacks. `nonPlaceholderCoverage` remains the stricter legacy flag-based series excluding blocks awaiting graphics, including inline-math blocks that already have readable prose. These are geometry metrics, not pixel or graphic-completion measurements. The direct host uses 900×720 pt; the preview controller has its usual 800×720 pt view.
- **Load return:** that host's async load operation returned. It is not presentation or cold process startup.
- **Index completion:** `indexCompleteMS` is elapsed load time until the probe observes `ReaderView.isIndexComplete`, indicating EOF layout publication. `firstLargeGeometryMS` preserves the old first page-height-over-100,000-pt measurement for baseline comparison only. The reader installs an opening prefix, then publishes any remaining index once, at EOF or the block limit. Page height alone proves neither EOF nor a complete index. `deepSentinelMS` independently records the known late `Finish` heading installed in the viewport at or after EOF. The probe verifies both EOF and the sentinel before the timed post-index seeks.
- **Deep seek:** `ReaderView.jump(to:)` dispatch to the installed `Finish` text, and then to ≥99% installed coverage. A target outside the opening prefix waits for final publication. The probe's programmatic clip moves don't cancel that queued jump; live user scrolling can. If EOF arrives before the script can dispatch, the queued attempt is skipped and reported as such. Post-index seeks begin from the installed top heading; three seeks per process are reported separately. Missing timed results are shown as failures and excluded from percentiles, not counted as fast seeks.
- **Physical footprint:** Mach `TASK_VM_INFO` current and kernel lifetime peak. Increment is kernel peak minus initialized no-document current footprint, not RSS. Polls target a 4 ms interval but can be delayed by work. `afterCancelMiB` is sampled at ~250 ms after cancel. The current probe samples peak through that settle interval, including the post-motion dwell described below; the original baseline sampled peak only through the motion loop. To probe persistence, opt in with `BENCHMARK_REOPEN_CYCLES=3 bash Scripts/benchmark.sh 1`: this also samples at ~1.5 s, then repeats the load/EOF/cancel sequence on the same host and document within each process. Per-cycle sampled peaks and current before/after amounts do not affect the initial trial peak. Reopening in this way probes stabilization in the same allocator; it is not an app window lifecycle test or proof of a leak.
- **Synthetic motion:** direct clip-view scrolling at a target 60 Hz, with flings, reversals, and scroller jumps. The short pre-EOF phase includes the queued deep-heading attempt; the post-EOF phase runs the baseline 2.5-second trajectory. `tickGapMS` is actual delivered timer cadence (work plus scheduling). `busyMS` preserves baseline wake-to-wait run-loop intervals. `slotBusyMS` sums their wall overlap per complete synthetic 16.67 ms slot, including missed deliveries and idle slots. `slotCPUMS` samples the main-thread CPU clock at the same boundaries and prorates each span's CPU delta across its overlapping slots. It is an estimate: CPU work can cluster unevenly within a span. Both measures include probe overhead and other measured host work and omit time outside the observed intervals. Read CPU alongside wall cadence, stalls, and coverage; neither estimate is a presented frame or proof of the 8/16 ms main-work gate.
- **Coverage through motion:** the legacy per-tick sample observes the viewport just before each move. The new recovery sample checks the changed viewport immediately and then polls approximately every 4 ms. It reports observed loss, blank geometry, and dispatch-to-first-≥99% recovery after immediate loss, separately for flings, reversals, and scroller jumps. If another move (including a heading jump that immediately repositions), EOF, or a deadline interrupts tracking, the result is censored rather than treated as a fast recovery. With continuously changing targets the sample can miss transient gaps, cannot tell whether an observed state was presented, and does not include timing of the separate queued-heading operation. The 20 MB prefix was indexed quickly enough that only two motion ticks per trial were sampled in the baseline.
- **Post-motion dwell:** the probe holds the last scroll position and polls for up to 1 s from the final tick, outside the fixed motion work slots. `immediate` is the final tick's post-dispatch geometry, not its pre-move coverage sample. `final` is the last observed geometry. Reported latencies are first observations of ≥99% installed coverage, ≥99% readable coverage, and ≥99% installed with no unresolved visible graphics. The last condition counts both inline and display work; a source fallback counts as finished, and graphics held by a text selection are counted separately rather than blocking completion. A missing latency is censored at the dwell deadline, and `settled` describes whether all three conditions hold at the final sample.

The probe does not open a window or invoke the application or Finder's Quick Look service. It cannot verify cold app launch, Finder latency, composited frames, or the document-hitch gate. Use actual host and presentation instrumentation to verify those gates. Percentiles use nearest rank; at seven trials the per-host/per-size p95 is that group's maximum. Seek and motion samples are pooled within a group, not independent process runs.

## First-motion diagnostic (opt-in)

`BENCHMARK_FIRST_MOTION=1 bash Scripts/benchmark.sh 10` runs two interleaved sets of fresh processes against only the 20 MB guide in the offscreen direct 900×720 pt reader. Don't combine this mode with reopen cycles. The early case schedules motion 40 ms after `reader.load` returns. The settled control schedules it 100 ms after EOF is observed. Raw samples record intended and actual dispatch time, initial heading geometry, EOF observations, and target and actual position. Use the actual EOF-before-first-move and EOF-straddled counts, not the condition labels alone. EOF can arrive before an early dispatch; the offscreen probe does not query the exact internal publication instant.

The 300 ms motion window issues ten +160 pt then eight −155 pt targets at 60 Hz and continues across EOF. Missed slots skip targets rather than emitting bursts. Each dispatch records wall and main-thread CPU deltas since the last dispatch, the synchronous clip move cost, and immediate coverage with separately measured probe CPU. Deltas also include other main-thread work, including observation overhead; crossing gaps do not isolate publication CPU. The final dispatch has a capped stationary graphics dwell. This mode does not present frames, force a cold cache, or change the default workload. Compare builds with the same fixture hash, probe version, target trajectory and matched phase counts; interpret reduced work alongside coverage and recovery.

## Local image cache diagnostic (opt-in)

After a Release build (`make build` or `make check`), run `bash Scripts/benchmark-c.sh 3`. For a short smoke run use `BENCHMARK_C_IMAGES=8 bash Scripts/benchmark-c.sh 1`. [The image script](../Scripts/benchmark-c.sh) generates `fixture/image-pressure.md` and its PNGs under a new `.artifacts/reader-benchmark-c.*` directory. Generating the images warms the files; this isn't cold disk I/O. The Field Guides aren't needed.

By default, the [probe](CPhaseBenchmark.swift) exercises 144 distinct PNGs across two windowless, 1× app readers, starting a fresh process per trial. It observes tagged image views with nonempty geometry, not painted pixels or displayed frames.

Compare cross-reader hits, natural evictions and mounted-image survival before and after directly invoking the memory-pressure handler. This does not induce system memory pressure. The reported cache bytes, live bitmap bytes and process footprint overlap; do not sum them. The generated images are highly compressible, so this run tests logical capacity, not worst-case resident memory. After closing both readers, compare current footprint at 250 ms and 1.5 s with the kernel lifetime peak and the initial baseline.

## Historical Phase A baseline

These measurements describe the **original Release before the streaming and resilience changes**, not the current reader or its packaged app. To assess a current build, run the probe above and report its source and fixture hashes, host, sample counts and failures. Compare EOF using `indexCompleteMS` between current probes, not the old geometry threshold.

The baseline used 28 processes, seven trials per mode and size, on an Apple M2 Max / 32 GB / macOS 27.2.1 / Xcode 27.3. Values below are p95. The timing columns are offscreen proxies.

| Guide | Probe mode | First ≥99% installed | Index geometry | Peak increment | Post-index seek ≥99% installed |
| --- | --- | ---: | ---: | ---: | ---: |
| 20 MB | Direct reader | 30.3 ms | 59.3 ms | 89.09 MiB | 9.47 ms |
| 20 MB | Preview controller | 31.6 ms | 57.7 ms | 89.39 MiB | 10.89 ms |
| 200 MB | Direct reader | 56.0 ms | 560.8 ms | 351.94 MiB | 9.40 ms |
| 200 MB | Preview controller | 53.7 ms | 555.5 ms | 350.78 MiB | 6.03 ms |

In that baseline, the 200 MB run exceeded its 140 MiB footprint budget by about 211 MiB; the 20 MB run was within 1 MiB of its 90 MiB budget. No sampled run-loop interval or delivered-tick gap exceeded 50 ms; their largest values across both modes and sizes were 8.40 ms and 23.15 ms. Among 4,200 post-index tick samples, one was below 99% installed geometry (none zero), and 253 fell below 99% excluding placeholder blocks. These observations cannot rule out actual document hitches or blank frames.

Only the historical summary is included here, not the original logs or executable. That run predates `indexCompleteMS`, slot work, post-dispatch recovery and reopen metrics. Comparable measures include first-heading and first ≥99% geometry, first-large geometry (`indexGeometryMS` in the original JSON), seek and tick metrics, and footprint. Sampling and fixture/host order differ slightly.
