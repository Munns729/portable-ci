# Changelog

Notable changes to portable-ci. The version in `bin/ci` is the only signal a
consumer has that their install is behind — `install.sh` installs once from the
moving `v1` tag and nothing re-checks afterwards.

Changes land under **`## [Unreleased]`** as they merge; `VERSION` is bumped once
**at release time**, when `[Unreleased]` is renamed to the new version and `v1`
is re-pointed. That keeps parallel PRs from racing for the same version slot —
a merged change is not yet a release.

## [Unreleased]

## [0.12.0] - 2026-12-14

(Includes the unreleased #32 entries below. The operator's box cuts the release; this PR does not.)

### Added
- **`ci run --affected <base-ref>`** runs only the tests linked to the files changed since `<base-ref>`. The mapping
  is a project-declared hook in `.localci`, `affected_tests CMD...`, declared before the steps: `CMD` receives the
  changed paths on stdin and prints test ids, which steps read as `$CI_AFFECTED_TESTS` (`$CI_AFFECTED_MODE` is `hook`
  or `all`). No hook, or a hook that fails: the run falls back to **everything**, and says so.
  **The result is always PARTIAL.** Its line is
  `portable-ci partial-run: partial (affected vs <base12>) · steps-passed|steps-FAILED · head <sha12> · … · NOT a verdict …`.
  It never carries `portable-ci attestation:` or `shard-result:`, no `<verdict> @ <sha>`, and matches neither
  `contract/*.regex`. The run record's verdict is `partial` (scope `partial (affected vs <base12>)`) and a partial
  record is *no prior result*, like INTERRUPTED. `--affected` refuses `--shard`, `--since`, `--publish-status`,
  `--rerun-of` and `--head`, an unresolvable base, and a missing base, each by name (exit 2). The exit status still
  reports whether the steps that ran passed. The line carries `affected-tests: N` (or `all`), and an
  `affected_tests` hook declared after a step is refused (exit 2).
  `attest-merge` additionally refuses any shard result that carries a `partial*`/`affected*` key or a
  `partial` verdict/scope, by name `[H]`. Tests (`test/affected-tests.sh`) FAIL if any reader accepts a partial
  line: the attestation regex, the shard-result regex, the verdict-shape grep, the run record, the previous-record
  logic and `attest-merge`, each with a positive control.
- **Head binding.** `ci run --shard I/K --head <40-hex>` refuses to run (exit 2) unless the checkout is at exactly that
  head, so a stale shard branch cannot produce a result for another head; it also refuses to *write* the result if HEAD
  moved during the run (`REFUSED [head-binding]`). `ci attest-merge` names each head refusal as
  `head-binding: shard N (file) records head X, not the head being attested (Y) — stale shard result refused`
  (also for a result with no recorded head, and a `--failed-attempt` at another head). One test per exit site.

### Added (lanes)
- **`ci run --lane fast|full`** (default `full`). **Only the flag selects a lane: there is no environment variable.** An ambient
  `CI_LANE` is erased (`unset`) so a config can never run a different lane from the one portable-ci labels; steps read
  **`$PORTABLE_CI_LANE`** (set by portable-ci, never read back). A repo whose `.localci` used to read `CI_LANE` (Streamline's
  will) must read `$PORTABLE_CI_LANE` instead, and its caller must pass `--lane fast` itself. A fast run
  prints `portable-ci attestation: passed-fast @ <sha12> · N/N checks · lane fast · NOT a full-suite verdict`: the word
  `passed-fast`, never `passed` or `passed-on-rerun`; a failing fast run prints `FAILED` as before. The line matches
  [`contract/fast-attestation.regex`](contract/fast-attestation.regex) and never `contract/attestation.regex`. **A reader must
  match ` @` after the verdict word: `passed-fast` starts with `passed`, so a bare prefix match accepts it.** The run's final
  human line is `portable-ci: fast lane steps ok (lane fast — NOT a full-suite verdict)`, which no `portable-ci: passed` prefix
  match catches. The fast step must write its selected test files to `$CI_LANE_SELECTION_FILE`; a fast run that does not, or
  whose selection is empty (no test selected), is FAILED (`lane fast REFUSED`). The selection hash is sha256 of the sorted,
  de-duplicated, blank-free list. A fast run that skipped a step by path predicate is FAILED. A fast record is no prior result
  (it never makes a later full pass `passed-on-rerun`). `--lane fast` refuses `--shard`, `--affected`, `--since`,
  `--publish-status` and `--rerun-of` (exit 2). The repo owns "which paths need full"; portable-ci only labels the lane. The exit
  status of a fast run is 0 on pass (it is not a verdict: read the line).
- **`LANE-VERDICT v=1 …` machine line** ([`contract/lane-verdict.regex`](contract/lane-verdict.regex); two alternations enforce
  `lane=full` only with `selection=n/a` and `lane=fast` only with a 64-hex hash). Printed after the attestation (and record line)
  of every unscoped, unsharded `ci run`, and as **output line 3** of every `ci attest-merge` success (after the attestation and the `shard-results` digest), so lines 1-2 and
  the final per-shard counts / `total:` are unchanged. Fields: lane, verdict, head, base, selection, platform, runner. For `ci run`, `verdict=pass`
  needs the steps to pass, a **clean working tree** (`git status --porcelain` empty at the end), and, for a non-zero base, **base an
  ancestor of head**; otherwise `verdict=fail` (the attestation line is unchanged). `base` is the REMOTE tip of main
  (`git ls-remote`, 30 s timeout, no prompt; a stale local `refs/remotes/origin/main` is never read), or `--lane-base <40-hex>`
  (a nightly's previous green head); 40 zeros if it cannot be asked, which asserts no ancestry (a reader refuses it). `runner` is the
  first 12 hex of the `bin/ci` sha256, not a git sha (the release notes will list that hash per tag). Not printed for a `--shard`,
  `--affected`, `--since` or path-skipped run: those are subsets. For `attest-merge`, `platform` and `runner` are the SHARDS'.
- **`attest-merge` check `[I]`** refuses any shard result or failed attempt whose `lane` is not `full` or whose `selection` is not
  `n/a`. The shard result JSON is **schema 2** (adds `lane`, `selection`, `platform`, `runner`); check `[H]` refuses a schema-1
  result mixed with schema-2 ones, a missing or non-`linux|windows` platform, shards on different platforms, and shards under
  different runners. Shard runs are always lane full. The run record also gains `lane`, `selection`.
- **A shard whose head moved mid-run now FAILS** (exit non-zero, `shard-result: FAILED`, no result written). The head-binding
  refusal used to be swallowed (`write_shard_result || true`), leaving a green shard line with no result.
- Tests: `test/lane-tests.sh` (new), `test/shard-mutation.sh` now plants a fault in check `[I]` and in each lane guard.

### Changed (consumer-visible)
- **The run-record path left the attestation line.** `ci run` used to append ` · record: <path>` to line 1; it is now
  printed on the **next** line as `portable-ci record: <path>`. Line 1 is the verdict and nothing else. A strict
  consumer regex that ended at `· N/N checks` had been rejecting genuine lines (notably `passed-on-rerun`, which
  must name its flake); such consumers now match unchanged. A consumer that *read* the record path off line 1 must
  read line 2 instead. Nothing else on line 1 changed, byte for byte.

### Added
- **The attestation line grammar is a published contract.** `contract/attestation.regex` (and
  `contract/shard-result.regex` for a shard's own non-verdict line) give the complete anchored regex for line 1,
  covering every suffix: advisory findings, path-predicate skips, `scoped to`, failing tests, `flaked:`, and the
  sharded `attest-merge` form. Consumers can vendor the file instead of hand-writing a pattern. README documents it
  under "Attestation grammar (consumer contract)". Tests generate a real line of every shape and match it against the
  file, with negative controls (an injected suffix must not match).
- **A check-B refusal now says *why* the environments differ.** Shard results store the fingerprint step's raw output
  (`env_fingerprint_text`, capped at 4096 bytes) beside its sha256, and `ci attest-merge` prints the first differing
  line of the two texts on a `[B] env_fingerprint differs` refusal. The schema version is unchanged (`SHARD_AGG_SCHEMA`
  is still 1): the field is additive and every existing reader ignores unknown keys. A result written by an older ci
  has no such field; the refusal then says so instead of guessing. README adds the rule that a `fingerprint` step must
  print only values stable across identical machines (memory bucketed by whole GiB, floored, never kB).
- **A killed `ci run` leaves a record, never silence.** On `TERM`/`INT`/`HUP` the run releases its lock, writes a run
  record with `verdict: "INTERRUPTED"` (plus `interrupted_step`, `interrupted_by`, `interrupted_step_elapsed_s`,
  `interrupted_run_elapsed_s`), prints `portable-ci interrupted: <step> after <s>s · NOT a verdict`, and re-raises the
  signal. That line never carries the `portable-ci attestation:` prefix. `passed-on-rerun` treats an INTERRUPTED
  record as *no prior result*: it neither counts as a failure nor hides an earlier real `FAILED` record.
- **README: field notes**, one dated entry per failure above (failure, evidence, rule, enforcement) plus two
  consumer-side notes: run fast guard tests as an early step before a long suite, and an isolated pass of an
  order-dependent test is not a verdict.

## [0.11.1]

### Fixed
- **The version string now matches the release.** The `v0.11.0` tag shipped with `VERSION` still at `0.10.2`, so
  `ci --version`, `shard-result.json` and attestations misreported which ci produced them. `VERSION` is now
  `0.11.1`, and a test requires it to equal the newest versioned CHANGELOG heading.
- **`ci attest-merge` refuses a version mismatch by name.** Shards that disagree on `portable_ci_version`, or a
  format-2 plan run by a ci that predates format-2 support, are refused under check H with a message naming the
  mismatch, instead of surfacing later as a plan or group hash failure.

### Documentation
- README (sharding): the shard runner must install the ci version pinned by the commit under test, after
  checking that commit out.

(The entries below shipped in the `v0.11.0` tag, which still reported `0.10.2`.)

### Added
- **Plan format 2: split a heavy test file into groups across shards.** `partition.plan` may start with
  `# plan-format: 2` and hold `<file>::<group>` lines backed by a `partition.groups` sidecar; `ci run --shard`
  ships it (`shard-partition.groups`, `partition_groups_hash`) and `ci attest-merge` check D verifies each group
  runs in exactly one shard and every node of a split file is in exactly one group. Format 1 is unchanged. See
  README "Splitting heavy files".
- **A guard file is never split by a plan.** `ci run --shard` refuses a format-2 plan that splits a guard file
  into groups, naming the file, before any later step (so before any test) runs. Check F is unchanged. A
  format-2 plan is verified, not produced, by portable-ci; see README "Splitting heavy files".
- **`ci attest-merge` prints the summed test counts.** Below the (unchanged) attestation line and the
  `shard-results` line it prints one `shard <I>/<K>: <passed> passed, <failed> failed, <error> errors,
  <skipped> skipped` line per shard and a `total:` line, so a consumer gating on a minimum passed count need
  not re-read each shard result. If any shard lacks `counts` the total is `total: unavailable (shard <I> has
  no counts)`, never a partial number. With `--failed-attempt`, counts come from the passing attempt only and
  the failed attempt is noted on its own line.

### Changed
- **A plan whose first line starts with `#` is now an unsupported header.** Before plan format 2, such a
  line in a format-1 plan was an ordinary (malformed) entry; now only the first line `# plan-format: 2` is
  understood and any other first line beginning with `#` is refused by check D. A format-1 plan with no
  leading `#` line is unaffected.

## [0.10.2]

### Fixed
- **`ci attest-merge` check [D] now checks the recorded partition plan.** A repo-side partitioner that balances
  files by duration produces a complete, duplicate-free partition that `sha256(path) mod K` refuses. When every
  shard result carries `shard-partition.plan`, the plans are byte-identical and each hashes to the recorded
  `partition_hash`, [D] checks every executed non-guard file against the plan's shard for it; a file absent from
  the plan or assigned to another shard is refused, naming both. [D] also refuses a plan whose hash differs from
  `partition_hash`, shards that disagree on the plan, a plan assigning a file to a shard index >= K (or a
  malformed/duplicated line), and a plan present in only some shards. With no plan recorded the
  `sha256(path) mod K` rule still applies, and the message says which rule was applied. Checks A-C and E-H and
  guard-file handling are unchanged.

## [0.10.1]

### Fixed
- **`ci attest-merge` check [F] no longer requires guard files to run in shard 0.** Rule F is now
  "every guard file executes exactly once across all shards, with at least one executed node". It
  still refuses a guard file with no executed node in any shard, a guard file executed in two
  shards, and a guard list that differs between shards. A repo that hashes guard files across
  shards (streamline's `scripts/ci_shard.py`) was refused with 38 false failures on a valid K=3
  run. Run-once steps still run only in shard 0. `VERSION` is 0.10.1.

### Added
- **Sharded runs and the aggregator.** `ci run --shard I/K` runs shard I of K of the
  configured steps (exports `CI_SHARD_INDEX`, `CI_SHARD_COUNT`, `CI_SHARD_DIR`; keeps each
  step's output; writes `.portable-ci/shard-result.json`). `ci attest-merge R1.json ...
  Rk.json` is the script that issues ONE attestation only if identity checks A to H hold
  (same commit, environment, collection, a true partition, same pytest behaviour, guards
  once, every shard green, provenance) and otherwise prints `REFUSED [X]` and exits 1.
  A run without `--shard` is unchanged. See the README section "Sharded runs". A shard run's own
  last line is `portable-ci shard-result:` (never the `attestation:` prefix); `--failed-attempt`
  carries a red attempt into the aggregate; `VERSION` is bumped to 0.10.0 so shard-capable installs
  are distinguishable from 0.9.0.
- **Durable run records.** Every `ci run` writes a JSON record (sha, branch,
  scope, platform, version, per-step status/exit/duration, and for a failed step
  the last 40 lines of output plus `FAILED <nodeid>` lines) to
  `${PORTABLE_CI_RUNS_DIR:-$HOME/.portable-ci/runs}/<repo>/<sha>/<stamp>.json`.
  The attestation gains `· record: <path>` and, when failed, `· failing tests:
  …` (max 5), appended after the existing fields. A write failure only warns.
- **Recorded re-runs.** `ci run --rerun-of <sha>` (must equal HEAD, else exit 2):
  fail-then-pass gives the weaker verdict `passed-on-rerun` with `flaked: …`.
  A bare `ci run` at a sha with a failed record also yields `passed-on-rerun` (plain `passed` only when none exists). Records also note `dirty` and `scope`. Records are `600` in a `700` directory. Consumers should treat
  `passed-on-rerun` explicitly; it does not match `attestation: passed @`.

### Changed
- Each step's output is now teed to a temp file (stderr merged into stdout), so a
  step runs on the left of a pipe: a `.localci` shell function that sets
  variables for later steps no longer does so.

## 0.9.0 — 2026-09-06

### Added
- **Run lock** — `ci run` takes a per-repository lock (shared across worktrees)
  before its first step, so a second overlapping run on the same machine waits
  visibly instead of competing for memory or reading a tree the first run is
  rewriting. `serialize repo|machine|off [TIMEOUT]` in `.localci`, `--no-lock`
  / `PORTABLE_CI_LOCK=off` to override; a dead holder's lock is reclaimed; past
  the timeout (default 1800s) the run exits `3` naming the holder. Never taken
  inside GitHub Actions. `--list`, `--dry-run`, and `doctor` don't lock.

### Fixed

- **`--publish-status` no longer fails on a non-ASCII description, and reports
  what GitHub actually said.** The payload went to `curl` via `-d`, i.e. in argv
  — and on Git Bash / MSYS a native `curl.exe` re-encodes argv from UTF-8 to the
  ANSI codepage, so the "·" separators in a status description became invalid
  UTF-8 and GitHub answered `400 Problems parsing JSON`. The body is now sent
  from a file (`--data-binary @file`), which removes the whole class: any
  non-ASCII reaching the payload — from a step name, a branch, a repo — failed
  the same way. A non-201 response now prints GitHub's own `message` instead of
  hardcoding "need a token with repo:status scope", which was a guess presented
  as a diagnosis and sent readers to check a token that was correct.

## 0.8.0 — 2026-09-06

### Added

- **Path predicates on steps: `step_unless_only GLOBS name cmd…` and
  `step_when_only GLOBS name cmd…`.** A docs-only fast path expressed as data in
  `.localci` instead of bash pasted into the managed hook (which the next
  `install-hook` overwrites, and which no parity test can see — a consumer had
  exactly that, and it was already stale against its own test list). Skips a
  step when every changed file matches a glob, or runs a step only then. The
  safe direction is hard-coded: no scope or an empty diff means `unless_only`
  runs and `when_only` does not. Only an `unless_only` skip is a coverage
  reduction: it is printed, summarised and **named** in the status description
  and the attestation (`· skipped by path predicate: test`). A `when_only` step
  that does not run is inert and never counted — otherwise every hosted run and
  every code push would read "partial", and the count could not tell a
  docs-only push from a code push. A run in which **every hard step was
  removed fails** —
  nothing verified is not a green verdict, whatever the description says.
  **Hosted Actions never runs `when_only` steps** (no `--since` there); keep
  them a subset of the `unless_only` suite.

### Changed

- **The pre-push hook scopes a NEW branch to its merge-base with the default
  branch** (`origin/HEAD`, else `origin/main` / `origin/master`) instead of
  running unscoped. A first push previously paid for the whole suite even when
  docs-only — five such pushes in one afternoon in a consumer, ~20 minutes each.
  If no default branch resolves, the run stays unscoped (unchanged behaviour);
  `origin/<init.defaultBranch>` is tried between `origin/HEAD` and `origin/main`.
  **Visible side effect for every consumer:** a first push's attestation and
  status description now carry `· scoped to <sha> (partial)` where they used to
  be unscoped. The checks that ran are unchanged (a hard step that ignores
  `$CI_CHANGED_FILES` still runs in full); only the label moved. Anything that
  parses the attestation should key on `skipped by path predicate:` and the
  names after it, not on `(partial)`.
- A `--since` ref that does not resolve now says so and runs **unscoped**,
  instead of exporting an empty, "known" changed-file set that would have
  skipped every `when_only` step silently.

## 0.7.0 — 2026-08-10

### Fixed

- **A delete-only push no longer runs the checks — and no longer ran them
  *unscoped*.** The pre-push hook `continue`d past every deletion when deriving
  `--since`, then fell through and ran anyway with `SINCE_ARG` empty, so
  deleting a branch paid for the entire suite with no scoping. Observed in a
  consumer: removing an already-merged branch took ~6.5 minutes and then
  **failed**, because a concurrent worktree rewrote the shared working tree
  while the suite ran against it — a red verdict on a push that cannot change
  any code. Noise on a gate is how `--no-verify` becomes a habit.

  A push containing **only** ref deletions now skips `.localci` and exits 0.
  Two guards keep the exemption narrow, because the dangerous failure of an
  exemption is firing when it should not and silently turning the gate into a
  no-op that still exits 0: a **mixed** push (delete one ref, update another)
  still runs, and **empty or unparseable stdin** runs the checks rather than
  skipping them — if the read loop ever breaks, the hook fails towards checking.

  **Behaviour change, not just an addition:** the existing self-test asserted
  `ARGS:run` for a deletion (it was skipped for `--since` derivation but the
  suite still ran). That case now asserts the checks are not invoked at all, and
  two false-positive controls were added alongside it. Re-run `install-hook
  pre-push` to pick this up — hooks are written at install time, not read from
  the repo.

## 0.6.0 — 2026-07-21

### Added

- **GitHub Actions annotations.** When `ci run` executes inside a GitHub Actions
  job, each step's output is wrapped in a collapsible `::group::` and a failing
  step raises an inline `::error::` annotation (advisory steps raise
  `::warning::`), so a red check surfaces in the Actions UI and the PR checks tab
  rather than only in the run log. Emitted **only** inside Actions — a local
  `ci run` stays clean (no `::…::` lines leak). Idea adapted from Blacksmith's
  emphasis on failure surfacing.

### Docs

- Document parity's ceiling as an honest limitation: a local run can't reproduce
  hosted-only inputs — **secrets, OIDC tokens, and service containers** — so
  checks that need those belong in hosted CI, while `.localci` covers the
  lint/type/test inner loop. Sharpened the "Why" framing: portable-ci's lever is
  *locality*, not a faster/bigger hosted runner.

## 0.5.0 — 2026-07-20

Ideas adapted from CircleCI's Chunk (its agent-hook wiring, per-command
timeouts, and `validate --list/--dry-run`), reworked to fit portable-ci's
zero-infra, single-script model — no sidecar, account, or remote environment.

### Added

- **`ci install-hook claude`** — wire `ci run` into an AI coding agent's own
  loop by writing `.claude/settings.json`. Two [Claude Code hooks](https://docs.claude.com/en/docs/claude-code/hooks),
  both running the same `.localci`:
  - `PreToolUse` on `git commit` blocks the agent's commit unless `ci run`
    passes — catching commits the git-layer `pre-commit` hook can't, because the
    agent makes them programmatically.
  - `Stop` (turn end) runs `ci run` when the worktree is dirty, so the agent
    can't hand back unchecked code; a clean tree is skipped.

  A failing check exits **2** so Claude Code actually blocks the action — exit 1
  is only a non-blocking error under the hooks contract. Merges safely: with
  `jq` it folds into an existing settings file without clobbering other hooks and
  idempotently on re-run; without `jq` it creates the file but refuses to touch
  an existing one. `PORTABLE_CI_HOOKS_OFF=1` disables both without editing the
  file.

- **`step_timeout N`** — cap every step declared after it at `N` seconds, so a
  hung check can't hang the whole run. A timed-out hard step fails
  (`✗ test (timed out after 300s)`); an advisory one is reported without gating.
  Needs a `timeout`/`gtimeout` binary; without one the cap is skipped with a
  single warning, never silently. A non-numeric argument exits 2 (no verdict)
  rather than being ignored.

  **Honest limit:** a capped step runs as an external process, so — unlike an
  uncapped step — it can't call a shell function defined in `.localci`. Wrap such
  a step in `bash -c '...'`.

- **`ci run --list` / `--dry-run`** — print the configured steps (with any
  `step_timeout` caps) without executing them. Exits 0 with no side effects — a
  plan, not a verdict, so nothing is published or attested.

## 0.4.0 — 2026-07-20

### Fixed

- **The generated hooks leaked git's hook environment into the checks.**
  Git exports `GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE` / `GIT_COMMON_DIR`
  (and `GIT_QUARANTINE_PATH` on push) to hooks. Left set, every `git`
  subprocess a check spawns inherits a repo pointer, which does two bad things:

  1. `git` succeeds even with cwd outside any repository — silently removing
     the precondition of any test asserting "this is not a git repo".
  2. A test running `git add` against what it believes is its own temp repo
     **writes to the real index**. Observed in a consumer on 2026-07-20:
     credential-gate fixtures, including a PEM private key, ended up staged in
     the actual repository. Nothing was committed — but only because that
     repo's own credential gate caught it on the next commit.

  Both generated hooks now unset those variables before running anything.

### Added

- **The pre-push hook derives `--since` from the range actually being pushed.**
  Git feeds pre-push `<local ref> <local sha> <remote ref> <remote sha>` on
  stdin — the one place the pushed range is known unambiguously. The hook
  previously discarded it and ran `ci run` unscoped, so `$CI_CHANGED_FILES` was
  always empty and advisory steps (an LLM review, say) silently no-opped.

  Edge cases, each tested: a new branch (all-zero remote sha) has no baseline
  and runs **unscoped** — the safe direction, since unscoped runs everything;
  a branch deletion (all-zero local sha) is skipped; empty stdin (manual
  invocation) does not hang.

## 0.3.1 — 2026-07-20

### Fixed

- **`install.sh` silently ignored unrecognised arguments.** `bash install.sh
  --dry-run` discarded the flag and performed a real install, while printing a
  `plan:` block that reads exactly like a preview. Dry-run was only ever
  reachable via `PORTABLE_CI_DRY_RUN=1`, and the script had no argument parsing
  at all.

  Anyone reaching for the conventional flag before trusting a `curl | bash` got
  the opposite of what they asked for — which is the wrong failure direction for
  an installer. Found by doing exactly that during a real upgrade.

  `--dry-run` / `-n` and `--help` are now accepted, and **unknown arguments
  abort with exit 2 before anything is changed**. Through a pipe, pass flags
  after `-s --`: `curl -fsSL .../install.sh | bash -s -- --dry-run`.

## 0.3.0 — 2026-07-20

### Added

- **`min_version X.Y.Z`** — a `.localci` can declare the minimum portable-ci it
  needs. An older `ci` stops with an actionable message naming the required and
  actual versions plus the update command, and exits **2** ("couldn't
  determine" — the run produced no verdict) rather than 1.

  Motivation: 0.2.0 made the version string truthful, but a consumer on an old
  install still got `step_soft: command not found`, which names neither cause
  nor fix. `min_version` converts that into a diagnosis.

  A malformed or missing argument **fails**; it never silently passes. A config
  asking for `min_version latest` that quietly succeeded would assert a
  guarantee it never checked.

  **Honest limit:** an install older than `min_version` itself fails with
  `min_version: command not found` — it cannot know what the line means. This
  bounds the problem going forward; it cannot reach installs that already
  exist. `.localci.example` documents a portable guard idiom that works on any
  version, including 0.1.0.

### Fixed

- Version comparison is numeric per field and parses each side independently.
  The first implementation split both versions in a single `set -- $1 "|" $2`
  and read the right-hand fields from fixed positions, which shifts when the
  left side has fewer than three fields: `1` vs `2.0.0` compared the wrong
  operand. `2` vs `1.0.0` returned the right answer for the wrong reason, so a
  happy-path check would have missed it. Caught by a comparison table
  (`test/run-tests.sh` #43), not by a smoke test.

## 0.2.0 — 2026-07-20

Everything below shipped between the 0.1.0 commit and now while the version
string stayed at `0.1.0`. That is the headline defect this release fixes: an
install predating these features reported the *same version* as one containing
them, so no staleness check was possible even in principle.

### Added

- **`step_soft NAME COMMAND...`** — advisory steps. Reported in the run output
  and in a published status *description*, but never fail the run or flip a
  status to failure. Intended for non-deterministic checks (an LLM adversarial
  review gives different output each run). See
  `examples/adversarial-review.localci`.
- **`ci quota [--repo OWNER/REPO]`** — remaining GitHub Actions minutes as a
  real subcommand, with composable exit codes: `0` quota available, `1`
  exhausted, `2` couldn't determine. Replaces hand-rolled
  `gh api .../settings/billing/actions` calls, which silently return nothing
  when the token lacks billing-read scope.
- **Attestation record** — every run ends with a SHA-stamped line recording
  what was verified at which commit.
- **`--config` guard**, `PORTABLE_CI_REPO` / `--repo` override for status
  publishing, and `ci resolve-repo` / `ci resolve-context` introspection.
- **Install trust** — one-file install, pinned URLs, checksum verification,
  `--dry-run`.
- **`ci doctor` interpreter-split warning** — flags a configured tool resolving
  to a different Python than the one running the step.
- **Install staleness check (new in this release)** — `ci doctor` compares the
  running version against the latest published release and prints the update
  command if they differ. Advisory, network-optional, silent without `gh`, and
  never fails doctor.
- **Moving-tag workflow** — `.github/workflows/move-tag.yml` re-points `v1`
  from inside GitHub, where the token has `contents:write`.

### Changed

- `.localci` is documented as the pre-Actions default rather than an
  after-the-fact fallback, with a quota preflight.
- Published local statuses use context `portable-ci/local` and a description
  marked "local backup", so a local run can never be mistaken for a hosted
  Actions result. `ci status` reads HEAD's checks back and labels each one.

### Fixed

- **The version string itself.** `VERSION` had not moved since the initial
  commit despite seven feature PRs. A consumer repo hit the consequence on
  2026-07-20: it wrote a `step_soft` config, the installed `ci` errored
  `step_soft: command not found`, and `ci --version` reported `0.1.0` —
  identical to the version that *does* have the feature. Feature-detection
  (`declare -F step_soft`) was the only reliable workaround available to them.

## 0.1.0

Initial release: local + CI runner, composite action, pre-push hook,
changed-files scoping (`--since` / `$CI_CHANGED_FILES`), `ci doctor`, and the
commit-status publisher.
