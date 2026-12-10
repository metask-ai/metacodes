# Bench viewer

A web workbench over Harbor job directories: launch selected tasks/models,
watch progress, then inspect how each task ended and why.

Profile score cards show each suite separately, using its authoritative or latest
task results. Suite and model filters also scope these scores; suites without
valid results show no score.

The supported CLI is [`metacodes-bench`](../../BENCH_WORKBENCH.md).
The server can still be started directly in read-only mode:

```sh
python3 -m bench.harbor.viewer.server --jobs-dir ~/harbor-runs --port 18766
# share on the network: --bind 0.0.0.0
```

| View | Answers |
|---|---|
| Profiles `#/` | one entry per agent, with queued and running evaluations first; choose a version and model to see progress and suite scores, or open 诊断明细 for the detailed model matrix; profile comparison and historical standalone evaluations |
| Profile `#/profile/<id>` | frozen metacodes version and advanced features, jobs grouped by submission with job and evaluation controls, per-suite authoritative evaluation overrides (评测权威与作业对比) and multi-job comparisons, every task's authoritative or latest attempts; the workbench's 全局并发数 (also on the Profiles page: the trials all running datasets of every profile run at once, shared in turn so every queued profile runs side by side, or the most they run while 按负载自动调整 follows the executor's CPU and memory load), rename it, run it again or rerun its invalid tasks in their original evaluation rows (automatically when enabled for this profile or globally on the Profiles page), stop its queue, delete it once ended |
| 任务 `#/profile/<id>/task/<job>/<task>[/<trial>]` | attempts side by side, then the selected attempt as on the trial view, with previous/next task and the replaced runs |
| 创建作业 (dialog in Profiles) | numbered steps, each with its current choice and what it still lacks: executor, harnesses (metacodes versions, advanced features, other harnesses with their fixed versions), models, several suites and their tasks, attempts (concurrency is the workbench's global setting); a bar at the bottom of the window totals the harnesses, models, suites, tasks and trials, says which step blocks the start, and holds the start button |
| 系统配置 `#/settings` | database selection and migration, model providers and Metask account login |
| 评测结果 `#/job/<job>` | per task: outcome, reward, verifier tests passed, stop reason and [symptoms](../../BENCH_WORKBENCH.md#analyzing-traces), turns, tool calls, tokens and cache share, cost, time split (environment / install / agent / verifier); filter by outcome or symptom, sort, CSV |
| 监控 `#/monitor[/<executor>]` | one execution machine: CPU, load, memory, disks, network rate, reachability of the sources and configured mirrors, the mirror settings (editable), Docker's images and build cache, and the hit rates of the apt cache, the download cache and the local image store |
| trial `#/job/<job>/<trial>` | per-request token distribution and context composition, time split (model / tools / other) and per-tool timing, verifier tests, the whole trajectory with each call's execution time, verifier output and metacodes stderr |
| 对比 `#/compare/<job>,<job>` | the same tasks across jobs (models), the pass rate on tasks every job scored |
| 榜单 `#/leaderboard/<suite>` | published results of other agents and models on the suite, with this workbench's jobs ranked among them |
| Artificial Analysis `#/leaderboard/artificial-analysis` | official Coding Agent Index, token usage, cost, execution time, safety refusals and same-model harness comparison |

To sync the official leaderboard at startup and every hour, provision the
Coding Agents Pro+ API key in `<state-dir>/bench/artificial-analysis.key`
on the service host (readable only by the service account), then restart the viewer.
A failed refresh keeps the last complete snapshot and retries in ten minutes.
The viewer can also read an official Coding Agents API export. The manual file
takes precedence when configured. The
[API reference](https://artificialanalysis.ai/data-api/docs/reference) documents
the Pro+ endpoint `/api/v2/language/agents/coding`. Save a complete response
as JSON, or put all response objects in a JSON array for a multi-page export.
Pass the file's absolute path to the Bench service process in
`METACODES_BENCH_ARTIFICIAL_ANALYSIS_SNAPSHOT`. The file can be replaced
with a newer complete export. The viewer reads it on refresh, shows its index
version, and uses only result fields. Keep the API key out of the export and
Bench configuration. Use an export licensed for the audience of your Bench
instance. The index uses the source's benchmark versions and has its own view.

Outcomes follow [doc/BENCHMARKS.md](../../../doc/BENCHMARKS.md): `invalid`
(verifier timeout, provider or environment failure, no reward) stays out of
the pass rate; `agent 超时` counts as a failure. `空回复结束` marks a trial
metacodes ended on a reply with no text and no tool call.

A page showing a running job refreshes when the database announces a change,
and only while its tab is visible ([how](../../BENCH_WORKBENCH.md#evaluation-database)).
The server syncs the jobs
directories into the [evaluation database](../../BENCH_WORKBENCH.md#evaluation-database)
(`../store/`) and serves every view from it; names in requests are looked up
in the database, never used as paths, and every value reaches the page as
plain text (no markup from the data).

The profile, job, trial and CSV views expose total/initial tokens, first-attempt
full-score rate, request-weighted generation TPS, TTFT mean/P50/P95, and cost
coverage, plus the pass-rate 95% interval, tasks solved at least once, cost per
task and per pass, the cost share of non-passing runs, cache hit rate and turns
per pass. The compare page marks the cost-pass frontier. See [metric definitions and storage](../../BENCH_WORKBENCH.md#metric-definitions).
Historical timings remain unknown; new workbench runs capture numeric
request metrics through the host streaming relay.

This directory is only the web presentation: `server.py` maps routes onto the
runtime's `Workbench` and `static/` is the page. The runtime lives in
[`../bench/`](../bench/): `data.py` is the projection (applied to the stored
bytes by `../store/ingest.py`), `runner.py` validates selections, `profiles.py`
freezes a bundle and runs the datasets queued on a profile in order, `worker.py` owns one
durable execution and ingests its job, and `workbench.py` is the facade the
page and the CLI both read. `executors.py` (this machine or SSH hosts),
`remote.py` (the driver on an SSH host), `setup.py` (`bench setup`) and
`providers.py` (imported model providers) let a launch run on any configured
executor through the same worker. The benchmark catalog (suites, categories,
adapters) is `bench/harbor/suites/`. The workbench
has no login (internal network); POSTs with a foreign browser `Origin` are
refused, and a service without `--config` is read-only. Contract tests are
`bench/tests/test_harbor_viewer.py`, `test_bench_workbench.py`,
`test_bench_store.py`, `test_bench_suites.py`, `test_bench_setup.py`,
`test_bench_profiles.py`, `test_bench_providers.py` and `test_bench_monitor.py`.
