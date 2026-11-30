# Viaq v1 container-log benchmark suite — design

Date: 2026-11-27 (revised through 2026-12-02)
Status: implemented on `benchmark-viaq-v1` (openshift/cluster-logging-operator#3605, draft)

## Intent

Establish a repeatable, in-repo baseline for viaq **v1** (the default data model —
no `EnvFeatureViaqVersion` set) container-log collection: how many records per
second a single collector sustains from one container, what CPU and memory that
costs, and whether any records are lost. Then reuse the measured ceiling to
characterize the same collector when a slightly lower aggregate load is spread
across many log sources, and gate code changes against a committed baseline.

The suite lives in a top-level `test/benchmark` package (not under
`test/functional`) so benchmark runs are segregated from functional CI at the
package level as well. It uses the functional framework so it exercises the
real generated vector config (not a hand-written one) and can be run against
any cluster with `oc` credentials.

## Goals

- **Single-container ceiling:** one loader writing to stdout, stepped up from
  1000 records/s until it loses more than 1% of its records, separately on
  every worker node. The highest rate below the first lossy rate is that
  node's ceiling; the suite ceiling is the lowest node ceiling.
- **Measure, per rung:** delivered rate, loss, total collector CPU (in
  gigacycles, and as cores), the node's clock speed, collector memory, and
  time to consume.
- **Realistic payload:** records of about 512 bytes whose message starts
  randomly exercise the viaq v1 level-detection transform (mix below).
- **Horizontal sweep:** N loaders that divide a total rate 20% below the
  ceiling, for N in {10, 20, …, 80}: does the collector cost more to track more
  sources at constant total load?
- **Regression gate:** compare a run against a committed baseline and fail on
  regressions in per-record cost, per-source cost, stability, or loss.
- **Explain the limit:** a per-node ladder table and graphs (loss, delivered
  rate and CPU against offered rate) show why the ladder backs off where it
  does.
- Results as machine-readable JSON, a markdown ladder table, PNG graphs, and a
  human summary in the ginkgo output.

## Non-goals

- No viaq v2 measurements in this suite (a later suite can mirror this one with
  the v2 env set; the helpers do not bake in v1 assumptions beyond not setting
  the env).
- No CI scheduling. The suites are gated and run on demand.
- No pass/fail on absolute throughput: ceilings vary by platform. The
  single-container and horizontal suites assert only that measurement worked
  and that the lowest rungs are lossless; only the regression suite gates, and
  only relative to its baseline.

## Constraints

- Tests run against a real OpenShift cluster via the functional framework
  (`test/framework/functional`); they need `oc` with cluster-admin.
- Load must be **real container logs**: loaders write to stdout and the kubelet
  owns file creation and rotation under `/var/log/pods`; the collector reads
  them via hostPath mounts, as the internal `functional-benchmarker`'s
  `ClusterRunner` does.
- The framework's `WriteMessagesToApplicationLog` sleeps 1s per line, so all
  load comes from loader containers.
- The suites must not run in normal functional CI (runs take minutes to
  hours): gated behind `RUN_BENCHMARK_TESTS=true` and the ginkgo label
  `benchmark`.
- The test host may lose connectivity to thanos-querier for minutes at a time
  (observed on every run); measurements must survive that.

## Approaches considered

1. **Custom loader sidecars running a shell generator.** Implemented first:
   UBI containers batching N lines/s with per-message level formats. Replaced
   on 2026-11-27: the script's burst pacing delivered ~10% under nominal at
   16k lps, so the top rungs measured the loader, not the collector.
2. **`cluster-logging-load-client` image (chosen).** Battle-tested pacing.
   It originally fixed one level per invocation; it gained config-driven
   weighted payloads with sequence accounting
   (ViaQ/cluster-logging-load-client#47) and a way to disable its metrics
   listener so several loaders can share a pod (#48). Both are merged and in
   `quay.io/openshift-logging/cluster-logging-load-client:latest`.
3. **Generator inside the collector container.** Rejected: it shares the
   collector's cgroup and pollutes its CPU and memory measurements.

Horizontal semantics (decided in discussion): the aggregate load stays fixed
and the N loaders divide it — measuring source-count cost at constant load —
rather than each loader running at the full rate.

## Design

### Package layout

```
test/benchmark/
  support/            # plain helper package (no suite)
    config.go         # env configuration and validation
    payload.go        # level-mix templates, padding to BENCHMARK_MESSAGE_BYTES
    loader.go         # load-client container visitor, seq counting command
    deploy.go         # framework deployment, node pinning, namespace labels
    nodes.go          # node discovery, nodeSelector, per-node worker pool
    order.go          # seeded sweep-order shuffle
    metrics.go        # window sampling (thanos, oc adm top fallback)
    cpucounter.go     # total CPU from Prometheus history, clock speed, gigacycles
    results.go        # rung/suite results, ceilings, sweep rate, summaries
    ladder.go         # ladder markdown table and graphs
    regression.go     # Theil–Sen fits, baseline, gate comparisons
    plot.go           # curve plots in display units
  singlecontainer/    # per-node ceiling ladders
  horizontal/         # N loaders dividing the sweep rate
  regression/         # gate and regenerate modes
  baseline/
    viaq-v1.json      # committed baseline
    viaq-v1-report/   # review artifacts: readme, tables, graphs, raw results
```

Each leaf package is a ginkgo suite; `support` is imported by all three.

### Loader and payload

Each rung's framework pod gets `loader-<i>` containers running the load client
(`BENCHMARK_LOAD_CLIENT_IMAGE`, default
`quay.io/openshift-logging/cluster-logging-load-client:latest`) with:

```
--command=generate --destination=stdout --log-format=raw --log-type=config
--payload-config=/tmp/loader/payload.json --logs-per-second=<rate>
--loader-id=<i> --start-signal-file=/tmp/loader-start/start
--duration=<window>s --sent-count-file=/tmp/sent-<i> --web-listen-address=
```

- **Payload:** a JSON document `{seed, templates:[{weight, message}]}` in the
  `loader-payload` ConfigMap. Twelve weighted templates cover the level-mix:
  klog 40% (split across `I`/`W`/`E`/`F`), logfmt `level=` 20% (warn, info,
  debug, error), JSON with a `"level"` key 15%, timestamp style 10%,
  syslog-style keyword 10%, plain with no level cue 5%. Every message ends with
  ` loader={{LOADER_ID}} seq={{SEQ}}`.
- **Record size:** templates are padded so each rendered line is about
  `BENCHMARK_MESSAGE_BYTES` (default 512). The padding is a neutral
  ` pad=<alphanumeric filler>` field inserted before the loader/seq suffix. It
  contains no level keywords, so level detection reads the same message start,
  and the receiver's count is unchanged. With the kubelet's ~40-byte CRI-O
  prefix the collector reads about 552 bytes per line from disk.
- **Loss accounting:** loss is computed from unique `loader=<i> seq=<n>` pairs
  in the receiver's output, never from line counts, so rotation cannot fake
  loss. Each loader writes its actually emitted count to a file when its window
  ends; `sent` comes from those counts (falling back to rate × duration,
  flagged as estimated), so a loader that falls short is not counted as
  collector loss.
- **Start signal:** loaders emit only after a `start` file appears on an
  `emptyDir` shared by all of them. The test touches it once, after collector
  metrics are confirmed available, so every loader starts together.
- **Metrics listener off:** `--web-listen-address=` disables the load client's
  metrics server. Pod containers share a network namespace, and the default
  `:8081` made every loader after the first crash-loop.

### Collector deployment

`functional.NewCollectorFunctionalFramework()` (viaq v1), configured like
`ClusterRunner`:

- CLF: application input for the rung's namespace only, excluding the
  `collector` and `http` containers; output via the framework's standard
  `ToHttpOutput()` receiver, **not** `AddBenchmarkForwardOutput` (its template
  hard-parses the legacy goloader format).
- hostPath mounts for `/var/log/containers` and `/var/log/pods`, privileged
  collector, `NAMESPACE` field ref.
- **Node pinning:** a `nodeSelector` on the node's `kubernetes.io/hostname`
  label.
- Namespace labels: `test-benchmark=true`, so leftovers can be removed with
  `oc delete ns -l test-benchmark=true` without touching other functional
  tests' namespaces (all of which carry `test-client=true`); and
  `openshift.io/cluster-monitoring=true` (verified unnecessary for the cAdvisor
  metrics used here; kept as harmless).

### Nodes and parallel rungs

- `BENCHMARK_NODES` names the nodes to use; by default every Ready,
  schedulable, untainted worker.
- Each node runs one rung at a time, so rungs never share a node. A rung's
  collector, loaders and receiver live in one pod and write to that node's
  disk, so rungs on different nodes share only Prometheus and the API server.
- Horizontal and regression rungs are queued (regression: fixed-rung
  repetitions, then the sweep) and each node takes the next rung when free; a
  node whose rung fails stops, and the others finish the queue.
- The single-container suite runs one full ladder per node (below).

### Measurements

- **Total CPU (`cpuSeconds`):** growth of the cAdvisor
  `container_cpu_usage_seconds_total` counter from the last scrape before loader
  release to the first scrape after the receiver had every record (or settled,
  after loss). It is read from Prometheus **history** with the PromQL `@`
  modifier at the rung's recorded timestamps, retried for up to 5 minutes, and
  again at the end of the suite. Prometheus keeps scraping when thanos is
  unreachable from the test host, so a timeout delays the reading instead of
  losing it. Rungs record namespace, pod and timestamps for this.
- **Clock speed (`cpuMHz`):** the node's mean clock over the emission window,
  read from `/proc/cpuinfo` in the rung's pod every 15 s.
- **CPU work (`cpuGigacycles`):** `cpuSeconds × GHz`. This is the gated CPU
  metric. Reported for reading as cores (CPU-seconds ÷ the 120 s load window).
- **Window samples:** mean and peak cores and memory sampled every 5 s over the
  emission window only, from thanos (per-sample fallback to `oc adm top`).
  Memory is gated from these; the window mean CPU is recorded but not gated.
- **Time to consume:** wall-clock from loader release until the receiver's
  unique count reaches the sent count (1 s polls, bounded by the drain
  timeout).

Why total CPU and gigacycles, from measured evidence:

- The window mean undercounts whenever the collector lags: work after the
  loaders stop is never sampled. Across a 14k lps sweep the window mean fell
  from 1.25 to 0.81 cores while total CPU per rung stayed at 179–182
  CPU-seconds (±0.7%).
- Nodes of one instance type ran at different turbo clocks (two m7i.xlarge
  workers at ~3.65 and ~3.20 GHz), and the same work cost 13% more
  CPU-seconds on the slower node. Across three clusters, gigacycles brought
  the nodes within about 0.5–4% of each other, where CPU-seconds differed by
  up to 15%.

### Single-container ceiling (`singlecontainer/`)

- Every node climbs its own ladder, all nodes in parallel. Rates:
  `BENCHMARK_RATES` (default `1000,2000,…,8000` by 1000, then
  `10000,12000,14000,16000`), then `BENCHMARK_RATE_STEP` (default 2000) more per
  rung until a rung loses more than `BENCHMARK_MAX_LOSS_RATIO` (default 0.01),
  capped at `BENCHMARK_MAX_RATE` (default 40000).
- A node's ceiling is the highest rate below its first lossy rate (a lucky
  lossless rung above a failure does not count). `nodeCeilingBounded` records
  whether loss was actually observed; a node that reached the cap reports a
  lower bound.
- The suite ceiling, which the sweeps use, is the lowest node ceiling. Mixing
  nodes in one ladder would partly measure node speed.
- The first rung on every node must be lossless and show at least three
  detected levels (hard assertions).
- Outputs: `singlecontainer-results.json`, the markdown ladder table
  `singlecontainer-ladder.md` (node, offered and delivered rate, loss, cores,
  clock, gigacycles, memory, time to consume; ceiling, first lossy rung and
  loader shortfall marked), and graphs `singlecontainer-ladder-loss.png`
  (with the loss threshold), `-throughput.png` (with delivered = offered) and
  `-cpu.png`.

### Horizontal sweep (`horizontal/`)

- Ceiling from `BENCHMARK_CEILING` or the single-container artifact.
- Sweep rate = ceiling × (1 − `BENCHMARK_SWEEP_SAFETY`), rounded down to a
  whole 100 lps (default safety 0.2: 80% of the ceiling). The ceiling is the
  highest lossless rate, so sweeping at it leaves no margin for a slower or
  busier node.
- Loader counts `BENCHMARK_LOADERS` (default 10–80 in steps of 10), run in a
  seeded random order (`BENCHMARK_ORDER_SEED`; a fresh seed is drawn, logged
  and recorded when unset). An ordered sweep ties loader count to elapsed time,
  so drift during the run would fit as slope; shuffled, it shows up as
  scatter.
- Fresh framework per N, rungs parallel across nodes; asserts loss stays within
  `BENCHMARK_MAX_LOSS_RATIO`.

### Regression gating (`regression/`)

Baseline `test/benchmark/baseline/viaq-v1.json`, committed and reviewed like
code:

- What was measured: `ceiling`, `sweepRate`, `messageBytes`, `seed`,
  `runDuration`, `loaderCounts`, `sweepOrderSeed`/`sweepOrder`.
- `fixedRung`: medians over `BENCHMARK_REGRESSION_REPS` (default 3) rungs at
  `BENCHMARK_REGRESSION_RATE` (default 1000): `cpuGigacycles`, `cpuSeconds`,
  `cpuMHz`, `meanBytes`, `timeToConsumeMs`, worst loss.
- `curves`: Theil–Sen fits against loader count for `cpuGigacycles`,
  `memMean` and `timeToConsumeMs` (`slope`, `intercept`, `residualStd`,
  points), plus the raw sweep rungs.
- Provenance: nodes, cluster version, `producedByCommit` (with `-dirty` when
  the worktree had uncommitted changes).

The gate re-measures exactly what the baseline measured — its fixed rate,
sweep rate, loader counts, seed, run duration and line size (environment
settings that disagree are ignored with a warning) — with a fresh shuffled
order. It fails when:

1. the median fixed-rung `cpuGigacycles` or `meanBytes` exceeds the baseline by
   more than `BENCHMARK_REGRESSION_TOLERANCE` (default 0.15);
2. a curve's slope exceeds the larger of
   `slope_base + |slope_base| × BENCHMARK_REGRESSION_SLOPE_TOLERANCE` (default
   0.25) and a noise floor `slope_base + σ / (loader span)`, where σ is the
   larger of the baseline's residual spread and the metric's resolution
   (3.5 gigacycles, 1 MiB, 1000 ms);
3. a curve's residual variance exceeds the larger of the baseline's ×
   `BENCHMARK_REGRESSION_VAR_TOLERANCE` (default 3) and resolution²;
4. any rung loses a record, or a curve cannot be fitted.

Intercept shifts warn but never fail: they cannot distinguish environmental
drift from per-record cost, which the fixed rung owns. Theil–Sen is used
because one bad rung on a shared cluster must not drag the fit.

`BENCHMARK_REGENERATE_BASELINE=true` runs the same measurements and rewrites
the baseline as a reviewable diff, refusing to write one with loss or an
unfittable curve.

### Plots and units

Curve plots are drawn in readable units without changing what is fitted or
gated: CPU as cores at a fixed 3.5 GHz reference clock (gigacycles ÷ the
emission window ÷ 3.5, a linear rescale, so the fitted line still matches the
points), memory in MiB, time to consume in seconds. Tick labels print to the
precision of the tick step.

### Configuration (env vars, all optional)

| Var | Default | Meaning |
| --- | --- | --- |
| `RUN_BENCHMARK_TESTS` | unset (skip) | gate for all suites |
| `BENCHMARK_RATES` | `1000,…,8000` by 1000, `10000,12000,14000,16000` | ladder rates (lps) |
| `BENCHMARK_RATE_STEP` | `2000` | step past `BENCHMARK_RATES` until loss; 0 stops at the list end |
| `BENCHMARK_MAX_RATE` | `40000` | cap on that climb |
| `BENCHMARK_MESSAGE_BYTES` | `512` | approximate rendered line size; 0 is unpadded (~108 B) |
| `BENCHMARK_RUN_DURATION` | `2m` | emission window per rung |
| `BENCHMARK_SETTLE_DURATION` | `15s` | receiver count must be stable this long |
| `BENCHMARK_SAMPLE_INTERVAL` | `5s` | window metrics sampling cadence |
| `BENCHMARK_MAX_LOSS_RATIO` | `0.01` | ladder loss threshold |
| `BENCHMARK_NODES` | all ready workers | nodes rungs run on |
| `BENCHMARK_LOADERS` | `10,20,…,80` | horizontal loader counts |
| `BENCHMARK_ORDER_SEED` | fresh per run | sweep order seed, to replay a run |
| `BENCHMARK_SWEEP_SAFETY` | `0.2` | sweeps run this far below the ceiling |
| `BENCHMARK_CEILING` | from artifact | explicit ceiling |
| `BENCHMARK_SEED` | `1` | payload seed |
| `BENCHMARK_LOAD_CLIENT_IMAGE` | quay `…:latest` | loader image |
| `BENCHMARK_REGRESSION_RATE` | `1000` | fixed rung rate |
| `BENCHMARK_REGRESSION_REPS` | `3` | fixed rung repetitions |
| `BENCHMARK_REGRESSION_TOLERANCE` | `0.15` | fixed rung tolerance |
| `BENCHMARK_REGRESSION_SLOPE_TOLERANCE` | `0.25` | curve slope tolerance |
| `BENCHMARK_REGRESSION_VAR_TOLERANCE` | `3` | residual variance ratio limit |
| `BENCHMARK_REGENERATE_BASELINE` | unset | rewrite the baseline |
| `ARTIFACT_DIR` | `<repo-root>/test-output` | results root |
| `BENCHMARK_ENV_FILE` | `test/benchmark/benchmark.env` | settings file to read (see below) |

`ARTIFACT_DIR` defaults to a repository-root-anchored path because each suite
runs with its own working directory; a relative default would break the
ceiling handoff between suites.

### Settings file

Prow does not pass PR comment arguments to jobs, so a PR that needs a
benchmark run with different settings sets them in a committed settings file
instead: `test/benchmark/benchmark.env`, or the file `BENCHMARK_ENV_FILE`
names (which must exist). The change is reviewed with the code and the run
logs the settings it took from the file.

- Precedence: environment variable, then the file, then the built-in default.
- The file is committed with every setting commented out.
- One `KEY=VALUE` per line (blank lines, `#` comments, a leading `export `
  and quoted values allowed). Only `BENCHMARK_*` tuning settings are
  accepted. `RUN_BENCHMARK_TESTS`, `BENCHMARK_REGENERATE_BASELINE` and
  `BENCHMARK_ENV_FILE` are rejected: whether a run happens and whether it
  rewrites the baseline come from the CI job, never from a PR edit.
- Misspelled or unknown keys, duplicates and invalid values are errors. The
  suites load their configuration before checking `RUN_BENCHMARK_TESTS`, so a
  broken file also fails the ordinary `make test-unit` run.
- Gate runs still re-measure what the baseline measured and ignore the
  settings that describe it; `BENCHMARK_ORDER_SEED` still applies, for
  replays.

`make test-benchmark` runs the single-container then horizontal suites;
`make test-benchmark-regression` runs the gate (or regenerates). Both pass
`-ginkgo.timeout` to match `go test -timeout`: Ginkgo's own default suite
timeout (1h) otherwise cuts long runs off mid-rung.

## Current baseline (2026-12-02)

Measured on two m7i.xlarge workers with 512-byte records; full tables and
graphs in `test/benchmark/baseline/viaq-v1-report/` on the CLO branch.

- Ceilings: one node held 7,000 lps (12.5% loss at 8,000), the other 8,000
  (33% at 10,000). Suite ceiling 7,000; sweep 5,600, lossless at every loader
  count, with CPU nearly flat across 10–80 loaders.
- At the limit, delivered rate flattens while collector CPU levels off near
  one core on 4-vCPU nodes, about 3.7–4.2 MiB/s of log file per container. The
  likely explanation (not proven) is a single-threaded collector stage, with
  kubelet log rotation (50 MiB × 5 files, older files compressed) turning the
  lag into loss in whole chunks: the lossy rungs received exactly whole
  seconds of loader output.
- Per-record CPU is about 400,000 cycles regardless of line size (108 or 512
  bytes); larger lines lower the ceiling (≥16k lps at 108 bytes) without
  raising total CPU.

## Known limitations

- A ~4% node difference in gigacycles remained on one cluster after clock
  normalization.
- Ceilings depend on node clock speed (12k–≥16k lps at 108 bytes across three
  clusters); the 20% sweep margin is meant to absorb this.
- Time to consume is noisy (140–274 s in one sweep) and the weakest curve.
- The suspected cause of the ceiling needs the collector's internal metrics to
  confirm.

## Revision history

- **2026-11-27** — initial design: shell loaders, one ladder, sweep at the
  ceiling, mean-cores CPU. Same day: 80-loader sweep with a shared start
  signal; Theil–Sen regression gating; the load client replaces the shell
  loader.
- **2026-11-30** — loader metrics listener disabled for multi-loader pods
  (load-client #48); total CPU per rung (`cpuSeconds`) replaces the window mean;
  shuffled sweep order; rungs pinned to nodes and run in parallel; Ginkgo suite
  timeout passed through the make targets.
- **2026-12-01** — `test-benchmark` namespace label; CPU gated as gigacycles
  with the clock read per rung; CPU read from Prometheus history; one ladder
  per node.
- **2026-12-02** — plots in cores, MiB and seconds; the ladder climbs until loss
  with a table and graphs; records padded to 512 bytes; sweeps 20% below the
  ceiling; benchmark settings read from a committed settings file for CI and
  PR runs.
