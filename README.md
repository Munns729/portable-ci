# portable-ci

Run your project's CI checks — lint, typecheck, tests, anything — from **one
config**, both **locally** and in **GitHub Actions**. The same `.localci` file
drives both, so your local run and your CI run can never drift.

Because the runner also works locally, it does things a hosted CI runner can't:
install a pre-push git hook, scope checks to changed files, and publish a commit
status that Claude Code's **CI indicator** reflects — useful when you're out of
GitHub Actions minutes and CI can't run at all.

```console
$ ci run
▶ lint
✓ lint (2s)
▶ test
✓ test (11s)
── portable-ci summary ──
  ✓ lint
  ✓ test
portable-ci: passed
```

## Quick start

```bash
# 1. install — grab the one script the product is, read it, put it on your PATH
curl -fsSL https://raw.githubusercontent.com/Munns729/portable-ci/v1/bin/ci -o ci
less ci && install -m 0755 ci ~/.local/bin/ci

# 2. scaffold a config for this project (auto-detects your tools)
cd your-project && ci init

# 3. run your checks
ci run
```

That's the whole loop — no clone, one file you can read in full. Everything below
is detail you can reach for later.

## Why

GitHub Actions is a hosted runner: it only tells you the result *after* you push
(and after it spends your minutes). When the minutes run out, CI stops entirely
and every PR shows a red check regardless of whether the code is fine.

portable-ci is the same checks as a **local command**. You get the result before
you push, for free, offline — and you can mirror that result back to GitHub so
tools that read GitHub status (like Claude Code's CI indicator) stay accurate.

The usual answer to "CI is slow or expensive" is a *faster or bigger hosted
runner*. portable-ci takes the other lever — **locality**: the fastest feedback
isn't a quicker remote job, it's not making a remote round-trip at all. Same
checks, on your machine, before the push — no account, no runner fleet, one
script you can read in full.

## Install

portable-ci is a **single self-contained script** (`bin/ci`) with no runtime
dependencies beyond `bash`, `git`, and `curl` (only for `--publish-status`).
That's the whole audit surface — which shapes the simplest way to install it.

### One file, no clone (most auditable)

You don't need the repo. Grab the one script the product *is*, read it in full,
and drop it on your PATH:

```bash
curl -fsSL https://raw.githubusercontent.com/Munns729/portable-ci/v1/bin/ci -o ci
less ci                                # this file IS the product — nothing else runs
install -m 0755 ci ~/.local/bin/ci     # or anywhere on your PATH
```

Updating is the same three lines. Reading `ci` *is* the audit — there's no
second artifact to trust.

### Installer (manages the symlink + updates)

If you'd rather something handle the PATH symlink and updates for you:

```bash
# read-before-run (recommended):
curl -fsSL https://raw.githubusercontent.com/Munns729/portable-ci/v1/install.sh -o install.sh
less install.sh && bash install.sh

# unattended:
curl -fsSL https://raw.githubusercontent.com/Munns729/portable-ci/v1/install.sh | bash
```

It clones to `~/.portable-ci` and links `ci` into the first writable dir on your
PATH (`~/.local/bin`, then `/usr/local/bin`). Override with `PORTABLE_CI_DIR`,
`PORTABLE_CI_BIN`, or `PORTABLE_CI_REF`. Re-run to update. Preview exactly what it
will do without changing anything: `PORTABLE_CI_DRY_RUN=1 bash install.sh`.

Verifying the installer before you pipe it to a shell:

```bash
curl -fsSL https://raw.githubusercontent.com/Munns729/portable-ci/v1/install.sh | sha256sum
# expected (install.sh @ v1): cfeac88bf18462fe9365c595dfc8cff60e49a3f995ed95976f0df425726ca2da
```

The checksum is regenerated each release (`sha256sum install.sh`); pin
`@<commit-sha>` instead of `@v1` if you want a reference that can never move.

### Developing portable-ci itself

Cloning is for *hacking on* portable-ci — the tests, the action, the examples —
not a prerequisite for using it:

```bash
git clone https://github.com/Munns729/portable-ci && cd portable-ci
./test/run-tests.sh
```

## Configure

The fastest path is `ci init`: it detects your toolchain (Python `ruff`/`mypy`/
`pytest`, Node `lint`/`typecheck`/`test` scripts) and writes a ready-to-run
`.localci` filled in with the tools it found. Review it, tweak the commands, and
you're done — no need to learn the format first.

```console
$ ci init
portable-ci: wrote .localci with 3 detected check(s).
Review it, then run: ci run
```

Prefer to write it yourself? A `.localci` is just a shell fragment where each
`step` is one check (see `.localci.example`):

```sh
step "lint"  ruff check src/
step "types" mypy
step "test"  pytest -q
```

Any non-zero exit fails the run. For compound commands, wrap them in a shell:

```sh
step "build" bash -c "make && make test"
```

`step_timeout N` caps every step declared **after** it at `N` seconds, so a hung
test can't hang the whole run. It's a plain setter, so you can vary it per step:

```sh
step_timeout 30
step "lint" ruff check .
step_timeout 300
step "test" pytest -q          # killed and failed if it runs past 300s
```

A timed-out hard step fails the run (`✗ test (timed out after 300s)`); an
advisory one is reported without gating. It needs a `timeout` binary (coreutils
`timeout`, or `gtimeout` on macOS); without one the cap is skipped with a single
warning, never silently. `step_timeout 0` clears the cap. One caveat: a capped
step runs as an external process, so — unlike an uncapped step — it can't call a
shell function defined in `.localci`; wrap such a step in `bash -c '...'`.

### Path predicates — a docs-only fast path as data

`step_unless_only GLOBS name cmd…` **skips** a step when every changed file
matches one of the space-separated globs; `step_when_only GLOBS name cmd…` runs
a step **only** then. Globs are bash `case` patterns (`*` crosses `/`). The
changed-file set comes from `--since` — which the pre-push hook derives from the
push range, and for a *new* branch from the merge-base with the default branch.

```sh
docs='*.md docs/* wiki/*'
step_unless_only "$docs" "test"        pytest -q                 # skipped on a docs-only diff
step_when_only   "$docs" "docs-guards" pytest tests/test_docs_*.py -q   # runs only then
```

The safe direction is hard-coded: with no scope (no `--since`, not a git repo)
or an empty diff there is nothing to classify, so `unless_only` steps **run**
and `when_only` steps do not — an unscoped run is always the full run.

Only an `unless_only` skip is a **coverage reduction**, and only that is
counted: it is printed, listed in the summary, and **named** in the published
description and the attestation (`· skipped by path predicate: test`), so a
fast-path pass reads as the partial verdict it is — and a code push, whose
`when_only` step simply did not run because the full step covered it, attests
clean. A `when_only` step that does not run is *inert* (printed as `not run`,
never counted), so hosted runs and ordinary pushes are not labelled partial.
Pair every `unless_only` with a `when_only` that runs the reduced checks — a run
in which **every hard step was removed fails** (`✗ every hard step was skipped
by a path predicate — nothing was verified`) rather than posting a green `0/0`.

**Two things to know before relying on it.** (1) Hosted Actions runs `ci run`
with no `--since`, so there `unless_only` steps always run **and `when_only`
steps never do**. Keep every `when_only` check a strict subset of what the
`unless_only` suite already covers; a check that exists *only* behind
`when_only` runs on your machine and nowhere else. (2) Because the pre-push
hook now scopes a **new** branch to its merge-base, a first push's attestation
and status description carry `· scoped to <sha> (partial)` where they used to
be unscoped — the checks that ran are unchanged, only the label is. Tooling that
parses that line should key on `skipped by path predicate:` and the step names
after it, not on `(partial)`.

If there's no `.localci`, portable-ci auto-detects common Python (`ruff` / `mypy`
/ `pytest`) and Node (`npm run lint|typecheck|test`) setups. Autodetect is only a
fallback for the *default* path: an explicit `--config X` (or `PORTABLE_CI_CONFIG`)
that points at a missing file is an error, not a silent fall-through — so a
typo'd path can never quietly run a different set of checks and read as a pass.

### One run at a time (the run lock)

Two `ci run`s overlapping on one machine is the documented way a green suite
turns red for no reason: several pre-push hooks (one per concurrent session or
worktree) each start the full suite and the box runs out of memory — the loser
aborts at N% with **no failed test named** — or one suite reads a working tree
another run is rewriting underneath it. Neither is a check failing, and both
teach `--no-verify`.

So `ci run` takes a lock before its first step, and a later run **waits,
visibly, instead of competing**:

```console
$ ci run
portable-ci: another ci run holds the repo lock (pid 4121 in /work/app since 14:02:11) — waiting, not competing
portable-ci: lock acquired after 38s
▶ test
```

The lock is scoped by `serialize` in `.localci` (before the first `step`):

```sh
serialize repo       # default: one run per repository, shared across its worktrees
serialize machine    # one run per machine, any repository — when the suite is the
                     # resource, not the tree (one 16GB box, three pytest suites)
serialize off        # no lock
serialize repo 600   # optional second arg: seconds to wait before giving up (default 1800)
```

`repo` keys on the git common dir, so a linked worktree and its main checkout
contend for the same lock — the exact pre-push collision. A lock whose holder
has died is reclaimed, never waited on. Past the timeout the run exits `3`
naming the holder, so a wedged lock is a message, not a hang. `--no-lock` on
the command line (or `PORTABLE_CI_LOCK=off`) overrides the file. Inside GitHub
Actions the lock is never taken — the hosted runner is already one job on one
VM, and `concurrency:` groups serialise at the workflow level. Lock files live
under `$PORTABLE_CI_LOCK_DIR`, else `$XDG_RUNTIME_DIR`, else `$TMPDIR`.

## Commands

| Command | What it does |
|---|---|
| `ci init` | Scaffold a `.localci` for this project (auto-detects your tools). Won't clobber an existing config. |
| `ci run` | Run all checks. Exit non-zero if any fails. (default) |
| `ci run --since <ref>` | Also export `$CI_CHANGED_FILES` (files changed vs `<ref>`) so steps can scope to what changed. |
| `ci run --list` / `--dry-run` | Print the configured steps (and any `step_timeout` caps) **without running them** — a plan, not a verdict. Exits 0, no side effects. |
| `ci run --rerun-of <sha>` | Re-run the current `HEAD` after a failed run; a pass is reported as the weaker `passed-on-rerun` with what `flaked:`. See [Recorded re-runs](#recorded-re-runs-passed-on-rerun). |
| `ci run --no-lock` | Skip the [run lock](#one-run-at-a-time-the-run-lock) for this invocation. |
| `ci run --publish-status` | After running, publish a GitHub commit status for `HEAD`. |
| `ci doctor` | Report which configured tools are installed (and versions) vs missing. Warns when a deps-sensitive tool (`mypy`, `pytest`, …) resolves to a different Python than your `python3` — the "bare `mypy` vs `python -m mypy`" split that fails cryptically at run time. |
| `ci status` | Read back what GitHub actually has recorded for `HEAD` and label each check **hosted** (Actions/app) vs **local backup** (portable-ci). Warns when only a local backup vouches for the commit. Needs `jq`. |
| `ci quota` | Report remaining GitHub Actions minutes for the repo owner. Exit `1` when exhausted, `2` when it can't be determined — so it composes in scripts and hooks. |
| `ci install-hook [pre-push\|pre-commit\|claude]` | Install a git hook (or **`claude`** agent hooks) that run `ci run` and block on failure. Won't clobber an existing unmanaged hook. See [Agent hooks](#agent-hooks-claude-code). |
| `ci --version` / `ci --help` | Version / usage. |

### Changed-files scoping

```sh
# in .localci
step "lint-changed" bash -c '[ -z "$CI_CHANGED_FILES" ] || ruff check $CI_CHANGED_FILES'
```

```console
$ ci run --since origin/main
3 file(s) changed since origin/main exported as $CI_CHANGED_FILES
```

The pre-push hook passes `--since` automatically: the remote sha of the ref
being pushed, or — when the branch is new upstream — the merge-base with the
default branch, so a first push is scoped the same way its PR diff will be.
`step_unless_only` / `step_when_only` (above) turn that scope into a decision.

### Advisory steps (and adversarial review)

`step_soft` is like `step`, but a failure is **reported, never gating**: it
doesn't fail the run or flip a published status to failure. Use it for
non-deterministic or informational checks — the canonical case being an LLM
**adversarial review**, which shouldn't block a merge on a low-confidence
opinion.

```sh
# in .localci — hard checks gate; the review is advisory
step      "test"   pytest -q
step_soft "review" bash -c '[ -z "$CI_CHANGED_FILES" ] || claude -p "Review: $CI_CHANGED_FILES"'
```

```console
$ ci run --since origin/main
▶ review (advisory)
⚠ review — advisory (exit 1, 0s), not blocking
...
portable-ci: passed
```

Advisory findings surface in the run output and in the published status
**description** (`… · 1 advisory finding(s)`), but never change the pass/fail
state — so a green dot stays honest. `ci doctor` reports a missing advisory tool
as *optional*, not a hard miss. Full recipe: `examples/adversarial-review.localci`.
Sending your diff to an external reviewer is opt-in — it's a step you add.

### Sharded runs and `ci attest-merge`

One suite can be split across K identical machines and still produce ONE verdict, but
only if a script can prove the K parts together equal the unsharded run.

```
ci run --shard I/K          # I is 0-based; exports CI_SHARD_INDEX, CI_SHARD_COUNT, CI_SHARD_DIR
ci attest-merge --head <40-hex> [--main SHA | --no-main-check] [--failed-attempt Rf.json]... R1.json ... Rk.json
```

`--shard` changes nothing else: steps are your `.localci` steps, and a run without it is
byte-for-byte what it was. It refuses `--since` (a sharded verdict is a full-suite
verdict). Each shard keeps its own run records, so one shard failing never makes another
shard's pass `passed-on-rerun`. A shard run's own last line is `portable-ci shard-result: ...
NOT a verdict`: it deliberately does NOT carry the `portable-ci attestation:` prefix (it covers
1/K of the suite, and anything keying on that prefix would take it for a full pass). Only
`attest-merge` prints an attestation.

The shard runner must install the portable-ci version pinned by the commit under test, after checking that commit out; `attest-merge` refuses shards whose versions differ.

**Hand-off between sessions.** K shards run in K ephemeral containers; `attest-merge` reads each
`shard-result.json` plus its sibling `shard-collect.nodes` and `shard-executed.nodes` (about
3 MB raw, 0.5 MB gzipped each for a 32k-test suite: far over a GitHub comment). portable-ci does
not move them; the dispatcher must publish all three files per shard (and per FAILED attempt) to
somewhere the aggregating session can fetch, for example a `shard-results/<sha12>` branch or a
release asset of gzipped files, and keep them for audit. The attestation's second line prints, per
shard, `sha256(json)/sha256(json+both node lists)`, so the digests cover what was actually read and
the verdict can be re-derived later by re-running `attest-merge` on the published files.

**Re-runs.** A shard re-run in a fresh container comes back as a plain `passed`. Pass the red
attempt's result with `--failed-attempt Rf.json` (repeatable): it must be a failed result at the
same head and shard count and must name at least one failing test (`failed_tests`); the line then
reads `passed-on-rerun ... flaked: shard I: tests: ...`.

portable-ci knows nothing about your test runner. Your steps drop evidence files in
`$CI_SHARD_DIR` and portable-ci hashes and records them in `.portable-ci/shard-result.json`
(plus sibling `shard-collect.nodes`, `shard-executed.nodes`, `shard-partition.plan`, which
ship with it):

| file in `$CI_SHARD_DIR` | meaning |
|---|---|
| `collect.nodes` | every collected test node id (the full collection, same on all shards) |
| `partition.plan` | `<file><TAB><shard>` lines: the plan the selection used |
| `partition.groups` | plan format 2 only: `<file>::<group><TAB><node id>` lines, see [Splitting heavy files](#splitting-heavy-files) |
| `executed.nodes` | node ids this shard actually executed (from the runner's report, not its plan) |
| `counts` | `passed=N failed=N error=N skipped=N xfailed=N xpassed=N` |
| `pytest.args` / `seed` | the invariant part of the test command line, and the explicit random seed |
| `guards.list` | repo-wide guard files: each must execute exactly once, in any one shard (hash them across shards like any other file, or pin them to one) |
| `once.steps` | step names that must run only in shard 0 (lint, types, credential scan) |
| `member.mode` | `1` if the run regenerated a tracked file (not aggregable: check A refuses), else `0` |
| `step-fingerprint.out` | written by portable-ci from the step named `fingerprint` |

Step names starting `shard-` and the step `fingerprint` are plumbing: they must pass but are
not counted in the `N/N checks`. The result also records `head_sha`, `tree_clean_start` /
`tree_clean`, `main_sha` / `behind_main` (against `git ls-remote origin refs/heads/main`),
`env_fingerprint` (sha256 of the `fingerprint` step's output), `env_fingerprint_text` (that
output itself, capped at 4096 bytes, so a check-B refusal can name the differing line), `collect_hash`,
`partition_hash`, `executed_nodes_hash`, `counts`, `step_results`, `verdict`, `exit`,
`started`, `finished` and `portable_ci_version`.

`attest-merge` prints ONE line, and only if every check holds; otherwise it prints
`REFUSED [X]: ...` (X is the first failed check, others listed) on stderr, nothing on
stdout, and exits 1:

- **A** every shard at the full 40-char head passed to `--head` (REQUIRED: without it nothing says which commit is being attested), clean tree at start and end, not behind remote `main` at shard time, and the head still contains the CURRENT remote `main` at attest time (`git ls-remote`, or `--main SHA`; `--no-main-check` opts out and is your call)
- **B** equal environment fingerprints. A refusal prints the first differing line of the two stored
  fingerprint texts (`first differing line, #2: <MemTotal: 16472084 kB> vs <MemTotal: 16472076 kB>`).
  **The `fingerprint` step must print only values that are stable across identical machines.** Never print a raw
  memory size in kB (it jitters: on 2026-11-12 `MemTotal` read 16472084 kB on one VM and 16472076 kB on an identical
  one, check B refused six passing shards, and three shard re-runs were spent before the cause was found). Bucket
  memory by whole GiB, floored (`$((kb / 1024 / 1024)) GiB`), and avoid free/used figures, uptimes, timestamps,
  load, hostnames and PIDs.
- **C** equal collections; each shipped node list hashes to its recorded `collect_hash`
- **D** a true partition: equal `partition_hash`; the union of executed node ids equals the
  collected set exactly; no id twice; each non-guard file ran in shard `sha256(path) mod K`;
  per-shard counts sum to the executed ids, and in total to the collected ids
- **E** equal `pytest_args` and an explicit, equal `seed`
- **F** every guard file executes exactly once across all shards, with at least one executed node (any shard; refused if in no shard, in two shards, or if the guard list differs between shards); run-once steps ran only in shard 0
- **G** every shard present once, `exit` 0, verdict not FAILED, every step `pass` (an allowlist:
  `skipped`, timeouts and unknown statuses refuse; an advisory finding does not, exactly as in an
  unsharded run), every shard ran the same steps, counts are six bare integers with `failed` and
  `error` 0, and a `passed-on-rerun` shard names the flaked test (a missing, empty or killed shard
  is a refusal, never a pass)
- **H** known result schema, no duplicate keys, fixed node-list file names, every shard produced by
  this aggregator's own portable-ci version, and the aggregator's own
  version and sha256 in the attestation, with each result file's digest printed so the
  inputs can be posted and audited

```
portable-ci attestation: passed @ <sha12> · 4/4 checks · sharded K=3 partition=<sha12> env=<sha12> · aggregator portable-ci@<ver>/<sha12>
```

**Summed counts.** After the attestation line and the `shard-results` line, `attest-merge` prints the
test counts of the merged shard results, so a consumer that gates on a minimum passed count does not have
to re-read each shard's `shard-result.json`:

```
shard 0/3: 3 passed, 0 failed, 0 errors, 1 skipped
shard 1/3: 2 passed, 0 failed, 0 errors, 0 skipped
shard 2/3: 2 passed, 0 failed, 0 errors, 0 skipped
total: 7 passed, 0 failed, 0 errors, 1 skipped
```

The attestation line itself is unchanged. If a shard result lacks `counts`, the last line is
`total: unavailable (shard <I> has no counts)`; a partial total is never printed as a complete one (check G
already refuses such a result, so this is a backstop). With `--failed-attempt`, the totals come from the
passing attempts only, and each failed attempt is noted on its own line
(`failed attempt (not counted in the totals): shard <I>: tests: ...`).

**What this does and does not protect.** `attest-merge` catches honest divergence: the wrong or a
stale head, environment, collection or pytest drift, a dropped, duplicated or misplaced file, a
missing or killed shard, a red step, mixed runner versions. It does not catch a writer who edits a
result JSON and its node lists consistently, and nothing is signed: the after-the-fact control is
posting the JSONs, whose sha256s the attestation prints. That is the trust level of today's
self-attested unsharded `ci run`. An unsharded `ci run` unsets `CI_SHARD_*` so an inherited
environment cannot turn it into a subset run.

A shard that failed and then passed makes the line `passed-on-rerun ... flaked: shard I: ...`.
`test/shard-tests.sh` has, for every check, a test that alters one shard's evidence to violate
exactly that check; `test/shard-mutation.sh` plants a fault per check and shows its tests go red.

### Splitting heavy files

A plan assigns whole files to shards, so one very heavy file bounds the wall time. Plan **format 2**
lets a consumer split such a file at test level. Format 1 (no header, whole-file lines only) is
unchanged: its results and the aggregator's behaviour are byte-for-byte what they were.

- **Plan.** `partition.plan` starts with the line `# plan-format: 2`. Besides `<file><TAB><shard>`
  lines it may hold `<file>::<group><TAB><shard>` lines; a group is a stable, named subset of one
  file's collected node ids. Any other header line refuses.
- **Sidecar.** `partition.groups` in `$CI_SHARD_DIR` has one `<file>::<group><TAB><node id>` line per
  node (plain lines, so node ids with quotes or brackets need no escaping). portable-ci ships it as
  `shard-partition.groups` beside the other node lists, records `partition_groups_hash` in the result
  (only when the sidecar exists) and includes it in the second digest of the `shard-results` line.
- **Running a group.** portable-ci does not run tests: your step selects work from the plan, passing
  a whole-file line's path to the runner, and a group line's node ids (from the sidecar) as node ids.
  Record what actually ran in `executed.nodes`, as always.
- **Guarantee.** Every collected node runs exactly once, in the shard its group is assigned to. Check C
  (equal collections) and D (executed ids == collected ids, pairwise disjoint) stay the authority; for
  split files D adds the group rules below.
- **Refused (check D).** A group listed twice in the plan; a whole file listed alongside its own
  groups; a sidecar group the plan does not list, or a plan group with no nodes; a node listed in
  two groups, outside its file, or absent from the collection; a collected node of a split file in no
  group; a group node that did not run in its assigned shard, or any node of a split file that ran in
  another shard; a sidecar present in only some shards, differing between shards, or not matching its
  recorded hash; a sidecar shipped with a format-1 plan; an unknown plan-format header.

**What portable-ci does and does not do here.** It *verifies* a plan; it does not *produce* one.
Choosing the groups, keeping them deterministic and keeping them stable from one run to the next is the
consumer's job (every shard must derive the identical plan and sidecar, or check D refuses). portable-ci ships
no planner.

**Scope of a group.** Align groups with class, module-scoped-fixture and parametrisation boundaries. Tests
that rely on inter-test order or on shared module state must stay in one group. `ci attest-merge` checks
that every node ran exactly once in the right shard; it cannot detect a test that only passes when its
neighbours ran in the same process, so that violation is invisible to it.

**Guard files are never split.** A guard file (one listed in `guards.list`, check F) must execute exactly
once. If a format-2 plan splits one into groups, `ci run --shard` refuses the run as soon as the plan is
written (after the step that writes it, before the next step), naming the file; no test runs. Check F's
meaning is unchanged.

### Affected-test runs (`ci run --affected <base-ref>`)

Run only what the change can break, as a fast pre-check. The mapping is yours, declared in `.localci` **before** the steps:

```bash
# paths on stdin, test ids on stdout
affected_tests bash -c 'sed -n "s|^src/\(.*\)\.py$|tests/test_\1.py|p"'
step "test" bash -c 'pytest -q $CI_AFFECTED_TESTS'
```

`$CI_AFFECTED_TESTS` is the hook's output (empty = nothing affected), `$CI_AFFECTED_MODE` is `hook` or `all`. With no hook,
or one that fails, the run **falls back to everything**. The line states the selection (`affected-tests: N`, or `all`), so an
empty hook result reads as `affected-tests: 0`, not as a silent pass. `affected_tests` must be declared before the first step:
one declared after a step is refused (exit 2), because that step already ran without a selection.

**The result is never a verdict.** The line is `portable-ci partial-run: partial (affected vs <base12>) · steps-passed · head <sha12> · …
· NOT a verdict`. It has no `portable-ci attestation:` prefix and no `passed @ <sha>`, matches neither `contract/attestation.regex` nor
`contract/shard-result.regex`, and `attest-merge` refuses a shard result marked partial. The run record's verdict is `partial`. The exit
status says whether the steps that ran passed. `--affected` refuses `--shard`, `--since`, `--publish-status`, `--rerun-of` and `--head`.
Use it to fail fast; the merge verdict is still the full suite at the exact head.

**Head binding.** `ci run --shard I/K --head <sha40>` refuses unless the checkout is at that head, and refuses to write a result if HEAD
moved mid-run. `ci attest-merge --head <sha40>` names every shard (or failed attempt) whose recorded head differs:
`head-binding: shard 2 (…) records head X, not the head being attested (Y) — stale shard result refused`.

### Lanes (`ci run --lane fast|full`)

`--lane full` (the default) is the normal run. `--lane fast` is for a repo that has declared a cheaper test selection for a class
of change (the repo's own script decides; portable-ci never classifies paths). **Only the flag selects the lane, never the
environment** (an ambient `CI_LANE` is erased). Steps read `$PORTABLE_CI_LANE`:

```bash
if [ "$PORTABLE_CI_LANE" = fast ]; then
  step "pytest" bash -c 'python scripts/ci_lane.py --select | tee "$CI_LANE_SELECTION_FILE" | xargs pytest -q'
else
  step "pytest" pytest -q
fi
```

A fast run prints `portable-ci attestation: passed-fast @ <sha12> · N/N checks · lane fast · NOT a full-suite verdict`
([`contract/fast-attestation.regex`](contract/fast-attestation.regex)); it never matches `contract/attestation.regex`. Match ` @`
after the verdict word: `passed-fast` starts with `passed`. The step **must** write the selected test files to
`$CI_LANE_SELECTION_FILE`, and the list must not be empty, else the run is FAILED. `ci attest-merge` refuses any result whose lane is
not `full` (check `[I]`); shard runs are always lane full. `--lane fast` refuses `--shard`, `--affected`, `--since`, `--publish-status`
and `--rerun-of`.

Every unscoped, unsharded `ci run` and every `ci attest-merge` success also prints one machine line
([`contract/lane-verdict.regex`](contract/lane-verdict.regex); a POSIX ERE, also valid in Python `re` on UTF-8 text):

```
LANE-VERDICT v=1 lane=<fast|full> verdict=<pass|fail> head=<40 hex> base=<40 hex> selection=<64 hex|n/a> platform=<linux|windows> runner=portable-ci@<hex>
```

`lane=full` carries `selection=n/a`; `lane=fast` carries the sha256 of the sorted, de-duplicated selection (the regex enforces the
coupling). `verdict=pass` needs passing steps, a clean tree and (non-zero base) base an ancestor of head. `base` is the remote main
tip (never a local ref), `--lane-base SHA`, or 40 zeros. For `attest-merge` the line is output line 3 and `platform`/`runner` are the
shards'. A reader verifies `head` and `base` itself and recomputes the path class; the line carries none.

### Attestation record

Every `ci run` ends with a SHA-stamped, copy-pasteable line stating exactly what
was verified on which commit — the basis you can quote instead of "CI passed":

```console
portable-ci attestation: passed @ 2435475ec167 · 3/3 checks · 1 advisory finding(s)
```

Appended to that line, never inserted into it (so a parser matching
`portable-ci attestation: passed @ <sha>` keeps working): `· failing tests: …`
(up to 5 pytest-shaped `FAILED` ids, on a failed run). The machine-local path of the run record is **not**
on that line: it is printed on the **next** line, `portable-ci record: <path>`.

#### Attestation grammar (consumer contract)

**Line 1 is a closed grammar.** Anything that reads the verdict should match line 1 against this exact
anchored regex (POSIX ERE; also valid in Python `re` and PCRE), vendored as
[`contract/attestation.regex`](contract/attestation.regex) (one line, no comments):

```
^portable-ci attestation: (passed @ [0-9a-f]{7,40} · [0-9]+/[0-9]+ checks( · [0-9]+ advisory finding\(s\))?( · skipped by path predicate: [^·]+)?( · scoped to [^·]+)?|passed @ [0-9a-f]{7,40} · [0-9]+/[0-9]+ checks · sharded K=[0-9]+ partition=[0-9a-f]{12} env=[0-9a-f]{12} seed=[^·]+ · aggregator portable-ci@[^ ·/]+/[0-9a-f]{0,12}|passed-on-rerun @ [0-9a-f]{7,40} · [0-9]+/[0-9]+ checks( · [0-9]+ advisory finding\(s\))?( · skipped by path predicate: [^·]+)?( · scoped to [^·]+)? · flaked: [^·]+|passed-on-rerun @ [0-9a-f]{7,40} · [0-9]+/[0-9]+ checks · sharded K=[0-9]+ partition=[0-9a-f]{12} env=[0-9a-f]{12} seed=[^·]+ · flaked: [^·]+ · aggregator portable-ci@[^ ·/]+/[0-9a-f]{0,12}|FAILED @ [0-9a-f]{7,40} · [0-9]+/[0-9]+ checks( · [0-9]+ advisory finding\(s\))?( · skipped by path predicate: [^·]+)?( · scoped to [^·]+)?( · failing tests: [^·]+)?)$
```

In words, the five line shapes (` · ` is space, U+00B7 middle dot, space; a free-text field never contains `·`):

| Shape | Line 1 |
|---|---|
| `passed` | `… passed @ <sha> · N/N checks`, then optionally `· K advisory finding(s)`, `· skipped by path predicate: <names>`, `· scoped to <ref>`, in that order |
| `passed-on-rerun` | the same, then **required** `· flaked: <steps>[; tests: <ids>]` (Rule 10: it must name its flake) |
| `FAILED` | the same optional parts as `passed`, then optionally `· failing tests: <up to 5 ids>[ (+N more)]` |
| sharded `passed` (`ci attest-merge`) | `… passed @ <sha12> · N/N checks · sharded K=<k> partition=<12hex> env=<12hex> seed=<s> · aggregator portable-ci@<version>/<12hex>` |
| sharded `passed-on-rerun` | as above with `· flaked: shard <i>: …` between `seed=` and `· aggregator` |

- **The sha is mandatory** (7 to 40 hex). A run outside any commit prints no sha and so does not match: refused by design.
- **A shard's own line is not an attestation.** `ci run --shard I/K` prints `portable-ci shard-result: …
  · shard I/K · NOT a verdict (only ci attest-merge attests a sharded run)`, which can never match the regex
  above (different prefix). Its own grammar is [`contract/shard-result.regex`](contract/shard-result.regex).
- **Colour:** escape codes are emitted only when stdout is a terminal (and `NO_COLOR` is unset); a captured line has none.
- **Anything after the grammar is a new line, never a new suffix.** The run-record path (`portable-ci record: <path>`)
  was a `· record: <path>` suffix on line 1 before this contract; that made a genuine `passed-on-rerun` line fail
  strict consumers, so it moved to line 2. A line with any other suffix does not match: treat that as refusal.
- `ci run` interrupted by a signal prints `portable-ci interrupted: <step> after <s>s · NOT a verdict` and never the
  `portable-ci attestation:` prefix (see *Run records*).
- The tests in `test/run-tests.sh` and `test/shard-tests.sh` generate real lines of each shape and match them
  against these files, plus negative controls.

### Run records — a verdict that outlives the terminal

Hosted CI artefacts expire and only a status survives; a local run is worse, as
the output is gone when the scrollback is. So every `ci run` also writes a JSON
**run record** to

```
${PORTABLE_CI_RUNS_DIR:-$HOME/.portable-ci/runs}/<repo-slug>/<full-sha>/<UTC-stamp>.json
```

with the head sha, branch, scope (`full`, or `since <base>`), platform,
portable-ci version, and each step's name, status, exit code and duration. For a
**failed** step it also keeps the last 40 lines of that step's output and any
`FAILED <nodeid>` lines (pytest's short summary). Failing to write the record
(unwritable directory, full disk) prints a warning on stderr and never changes the
verdict or the exit code. `--list` and `--dry-run` write nothing.

**A killed run leaves a record, never silence.** On `TERM`, `INT` or `HUP` a run (after releasing its lock)
writes a record whose `verdict` is `INTERRUPTED`, with `interrupted_step`, `interrupted_by` (the signal),
`interrupted_step_elapsed_s` and `interrupted_run_elapsed_s`, and prints
`portable-ci interrupted: <step> after <s>s · NOT a verdict`. That line, and the record, never carry the
`portable-ci attestation:` prefix: there is no attestation for a run that did not finish. The next run at the
same sha treats an INTERRUPTED record as **no prior result** (it is neither a failure nor a pass, and it does not
hide an earlier real `FAILED` record). `SIGKILL` cannot be trapped: a run killed that way still leaves nothing, so a
supervisor that kills on a time limit should send `TERM` first.

**Privacy:** the output tail is stored verbatim. A step that prints a secret puts
it in the record (the output tail may contain secrets a step echoed), so the runs directory and each record are created private
(`700` / `600`); a record is as sensitive as the terminal output it came from.

Limit: to capture output, each step now runs on the left of a pipe, so its stderr
is merged into stdout and its stdout is not a terminal. A shell function in
`.localci` that sets variables for *later* steps no longer does so.

### Recorded re-runs (`passed-on-rerun`)

A flaky failure that goes green on a second try should not look like a clean pass.
`ci run --rerun-of <sha>` makes the second try explicit:

- `<sha>` must be the current `HEAD` (any ref that resolves to it); otherwise `ci`
  exits `2` before running anything.
- It reads the newest record for that sha. If that run failed and this one passes,
  the verdict is **`passed-on-rerun`**, not `passed`, and the attestation lists what
  failed before: `· flaked: <steps>; tests: <ids>`. A third run still reports
  `passed-on-rerun` — the failure is carried forward, not forgotten.
- A rerun that fails again is `FAILED`; a rerun with no earlier record is judged
  as a first run and says so.
- A bare `ci run` at a sha whose newest record failed behaves exactly like
  `--rerun-of`: it prints `previous run at this sha FAILED (<record>)` and, when it
  passes, yields `passed-on-rerun` with `flaked: …`. Plain `passed` means no
  failed record exists for that sha.

**`passed-on-rerun` is a weaker verdict than `passed`.** Its exit code is `0`, so a
script that only checks the exit code cannot tell them apart. Anything deciding a
merge from the attestation should match `passed-on-rerun` explicitly and decide,
rather than treat it as `passed` (the `passed @` prefix deliberately does not
match it).

## Your verdict before Actions

The point of portable-ci is that you don't wait on hosted CI to learn whether
your checks pass — you get the verdict **locally, before you push**, so a dead or
quota-exhausted GitHub Actions never sits between you and the answer. Make that
the default, not a fallback:

```bash
ci install-hook pre-push
```

Now `.localci` runs on every `git push` and blocks the push if it fails — the
same checks Actions would run, delivered before Actions is ever in the picture.
`ci init` points you at this the moment you scaffold a config. (Prefer a
lighter touch? Just run `ci run` before pushing; the hook only automates it.)

### Agent hooks (Claude Code)

When an AI coding agent writes the code, the verdict should land inside *its*
loop — before it commits, and before it hands work back — not just at `git push`.
`ci install-hook claude` wires `ci run` into [Claude Code's hooks](https://docs.claude.com/en/docs/claude-code/hooks)
by writing `.claude/settings.json`:

```bash
ci install-hook claude
```

It installs two hooks, both running the **same `.localci`** as everything else:

- **`PreToolUse` on `git commit`** — the agent's commit is blocked unless
  `ci run` passes. The git-layer `pre-commit` hook can't catch a commit the agent
  makes programmatically; this does.
- **`Stop` (turn end) with a dirty worktree** — runs `ci run` when the agent
  finishes a turn with uncommitted changes, so it can't quietly hand back code it
  never checked. A clean worktree is skipped, so a no-op turn costs nothing.

The merge is safe: with `jq` present it merges into an existing
`.claude/settings.json` without clobbering your other hooks and without
duplicating on re-run; without `jq` it creates the file but won't touch an
existing one. `ci` must be on the agent's PATH. Disable both hooks without
editing the file by setting `PORTABLE_CI_HOOKS_OFF=1`.

This is the same "catch failures in the inner loop, before CI" idea as hosted
agent-CI tools — delivered by the one script you already audited, offline, with
no account or remote environment.

### Check Actions quota before you rely on it

On a private repo, exhausted Actions minutes don't fail loudly — jobs "complete"
in ~3 seconds with no logs, which reads like a red X but isn't a real failure.
Before trusting hosted CI, check what's left:

```console
$ ci quota
portable-ci quota: 150/2000 Actions minutes used for acme — 1850 remaining
```

Needs a token that can read billing (classic PAT with `repo`, or a fine-grained
token with **Plan: read**) — tries the personal-account billing endpoint first,
falls back to the organization endpoint. Exits `1` when minutes are exhausted
(so it composes: `ci quota || ci run`), `2` when it can't be determined at all
(no token, no billing access).

If quota's exhausted (or the combined check state is failing with zero-duration
jobs and 404ing logs), Actions can't vouch for the commit — lean on your local
`ci run` / pre-push verdict, and mirror it back with `ci run --publish-status`
(see below), which records under `portable-ci/local` so it's never mistaken for a
hosted pass.

## Use in GitHub Actions

Drop this in `.github/workflows/ci.yml` (full copy in `examples/consumer-ci.yml`):

```yaml
name: CI
on: [push, pull_request]
permissions:
  contents: read
  statuses: write        # only for publish-status
jobs:
  ci:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # set up your language + install deps here
      - uses: Munns729/portable-ci@v1
        with:
          config: ".localci"
          publish-status: "true"
```

The action runs the **same `.localci`** as your local `ci run`. The caller is
responsible for `actions/checkout` and any language setup (`setup-python`, etc.)
— portable-ci runs your checks, it doesn't guess your toolchain.

When it runs inside Actions, each step's output is wrapped in a collapsible log
group and a failing step raises an inline **`::error::` annotation** (advisory
steps raise `::warning::`), so a red check surfaces in the Actions UI and the
PR's checks tab — not just buried in the run log. These are emitted only inside
Actions; a local `ci run` stays clean.

`@v1` tracks the stable major (recommended). Use `@main` for the latest
unreleased changes, or a commit SHA to fully pin.

## Claude Code CI indicator integration

Claude Code's CI indicator (the `●CI` dot on a PR) mirrors GitHub's combined
check/status state for the head commit. `--publish-status` writes a commit
status that the indicator then reflects.

```bash
GITHUB_TOKEN=... ci run --publish-status
# or, with the gh CLI authenticated:
ci run --publish-status
```

Needs a token with the `repo:status` scope (`$GITHUB_TOKEN`, `$GH_TOKEN`, or
`gh auth token`).

### So the recorded status can't mislead you

A backup run should never be mistaken for hosted CI. Two things make sure of it:

- **A distinct context.** Run locally, `--publish-status` publishes under
  `portable-ci/local` (not `portable-ci`, which is what the hosted GitHub Actions
  job uses), with a description marked `local backup · N/N checks passed` — and
  `scoped to <ref> (partial)` when you used `--since`, so a scoped run never reads
  as full coverage. Inside Actions it publishes under `portable-ci` as `hosted`.
  Print the context that will be used with `ci resolve-context`.
- **A way to read back the truth.** `ci status` fetches what GitHub actually has
  for `HEAD` and labels every check *hosted* vs *local backup*, warning loudly
  when the only thing vouching for a commit is a local backup:

  ```console
  $ ci status
  portable-ci status for 7195126b4616 (Munns729/portable-ci)

    ✓  portable-ci/local      local backup         local backup · 3/3 checks passed

  summary: 0 hosted, 1 local backup, 0 other
  ⚠ hosted CI has not verified this commit — the only checks here are local portable-ci backups.
  ```

The repo is derived from your `origin` remote when it's a `github.com` URL. If
`origin` is something else — a proxied checkout, GitHub Enterprise, or a fork —
set the target explicitly:

```bash
PORTABLE_CI_REPO=owner/repo ci run --publish-status
ci run --publish-status --repo owner/repo      # same thing, as a flag
ci resolve-repo                                 # print what it resolved (debug)
```

**Honest limitations:**

- A published backup status **adds** a check under its own context
  (`portable-ci/local`); it does not override others. If a GitHub Actions run
  already **failed** on that same commit, the combined state stays failed. Where
  this shines is commits where Actions **never ran** (e.g. minutes exhausted) —
  then the backup is the only check and the indicator reflects your local result.
  Use `ci status` to confirm which is which before you trust a green dot.
- This reproduces the **checks**, not GitHub's **enforcement**. Required-status
  checks, branch protection, and CODEOWNERS live in repo settings; a local run
  carries none of that gating authority. Treat it as fast, honest signal — not
  as a security gate.
- Local runs use your local toolchain/versions. For exact CI parity, pin the
  same versions in your `.github/workflows/ci.yml` setup steps.
- **Parity has a ceiling: a local run can't reproduce what only the hosted job
  has** — repository/organization **secrets**, **OIDC** tokens (cloud
  federation), and **service containers** (a Postgres/Redis sidecar). A check
  that genuinely needs those still belongs in hosted CI (or a remote runner that
  mirrors it); portable-ci's job is the lint/type/test inner loop you *can* run
  locally, not the secret-dependent integration leg. Keep those checks in
  `ci.yml`, and let `.localci` cover the rest.

## Field notes

Dated lessons from real use, each as failure, evidence, rule, enforcement. (The sharding field notes live under
*Sharded runs and `ci attest-merge`*.)

### 2026-11-13: four failures traced to portable-ci

Each cost a full run of 90 minutes or more, or a stalled merge.

**1. A genuine `passed-on-rerun` line was refused as malformed.**
- *Failure:* a consumer's readiness check accepted only `^portable-ci attestation: (passed|passed-on-rerun[^·]*) @ <sha> · N/N checks$`.
  `ci` appended ` · record: <path>` (and, for a rerun, ` · flaked: …`) to that same line, so the honest line, which
  Rule 10 requires to name its flake, failed the match. The coordinator hand-reposted lines with the record path cut off.
- *Evidence:* the readiness check's `_PLAIN_RE` versus the line `ci run` printed, same day.
- *Rule:* line 1 is a closed, fully specified grammar; machine-local noise goes on its own following line.
- *Enforcement:* `contract/attestation.regex` (vendorable), the grammar in this README, and tests that generate
  real lines of every shape and match them, with a negative control for an injected suffix.

**2. An env-fingerprint refusal that did not say why.**
- *Failure:* `ci attest-merge` refused a sharded verdict where all 6 shards passed, on
  `[B] env_fingerprint differs: <12hex> vs <12hex>`. Finding the cause took a manual dig, and three shard re-runs were spent first.
- *Evidence:* the consumer's fingerprint step printed `MemTotal` in kB, which differed by 8 kB between identical VMs (16472084 vs 16472076).
- *Rule:* the fingerprint step prints only values stable across identical machines (memory in whole GiB, floored); a refusal names the line.
- *Enforcement:* shard results store the fingerprint text (`env_fingerprint_text`, 4 KB cap); a [B] refusal prints the first differing line;
  a test (and a mutant that drops the print) covers it.

**3. A killed run left no record.**
- *Failure:* a full run was killed by its tool's background time limit at 99%, leaving no attestation and no record. Separately,
  a passing run went unnoticed for 70 minutes because nothing distinguished "still running" from "killed".
- *Evidence:* streamline #1958's full run, killed at 99% with nothing left behind.
- *Rule:* a killed `ci run` is visible: INTERRUPTED, naming the step and the elapsed time, never an attestation, never a failure.
- *Enforcement:* `TERM`/`INT`/`HUP` handler writes the INTERRUPTED record; tests prove the prefix never appears and that the
  record counts as "no prior result" for `passed-on-rerun`. A supervisor should send `TERM` before `KILL`.

### Consumer-side notes (2026-11-13)

Not enforced by portable-ci; they come from the same incidents.

- **Run fast guard tests as an early `step` before a long suite.** A missing-sibling-file guard test, run only inside
  the 90-minute suite, failed at the end and cost a 95-minute run. Put the cheap guards in their own step first, so they
  fail in seconds.
- **An isolated pass of an order-dependent test is not a verdict.** If a test fails in the full suite and passes alone,
  re-run the **full** suite at the same sha, and fix test hermeticity separately. Do not attest on the isolated pass.

## Roadmap (not in v1)

Deliberately left out to keep v1 small: `--parallel` (concurrent steps),
`--watch` (re-run on change), and `--fix` (run formatters). Open an issue if you
want one.

## Contributing

portable-ci dogfoods itself — run `./bin/ci run` before you push, or install the
pre-push hook (`./bin/ci install-hook pre-push`) so it runs automatically and CI
failures never reach your inbox. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT — see [LICENSE](LICENSE).
