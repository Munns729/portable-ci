#!/usr/bin/env bash
# Tests for `ci run --shard I/K` and `ci attest-merge`.
#
# The aggregator is the merge gate's verdict machinery, so every identity check A..H
# has a test where ONE shard's evidence is altered to violate exactly that check and
# the aggregator must REFUSE naming it (a check whose violation does not refuse is a
# bug), plus an all-good test that must attest. test/shard-mutation.sh plants a fault
# per check and proves the matching test goes red.
#
# Fixture: a real git repo whose `.localci` is driven through `ci run --shard i/3`, so
# the producer and the aggregator are tested together. The "test runner" is a stub.
# shellcheck disable=SC2015  # ok() and bad() always return 0, so `cond && ok || bad` is a real if-else here
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI="${SHARD_TEST_CI:-$ROOT/bin/ci}"
PASS=0; FAIL=0
NO_COLOR=1; export NO_COLOR
ok()  { printf '  ok   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL+1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export PORTABLE_CI_RUNS_DIR="$WORK/runs"
export HOME="$WORK/home"; mkdir -p "$HOME"

# ---- fixture repo -----------------------------------------------------------
# Known answers, computed independently with Python: sha256(path) mod 3 is
#   tests/test_i.py -> 0, tests/test_a.py -> 1, tests/test_b.py -> 2
# tests/test_guard.py is a repo-wide guard: it must execute exactly once, in any one shard.
REPO="$WORK/repo"; ORIGIN="$WORK/origin.git"
git init -q --bare "$ORIGIN"
mkdir -p "$REPO/tests" && cd "$REPO" || exit 1
git init -q -b main . && git remote add origin "$ORIGIN"
cat > nodes.all <<'N'
tests/test_a.py::test_one
tests/test_a.py::test_two
tests/test_b.py::test_one
tests/test_b.py::test_two
tests/test_guard.py::test_repo_wide
tests/test_guard.py::test_ratchet
tests/test_i.py::test_one
tests/test_i.py::test_two
N
printf 'tests/test_a.py\t1\ntests/test_b.py\t2\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' > plan.txt
cat > stub.sh <<'S'
#!/usr/bin/env bash
# stub test runner: stub.sh collect | run
d="$CI_SHARD_DIR"
case "$1" in
  collect)
    cp nodes.all "$d/collect.nodes"; cp plan.txt "$d/partition.plan"
    echo "-q -m not-live --dist loadfile" > "$d/pytest.args"; echo "7" > "$d/seed"
    echo "tests/test_guard.py" > "$d/guards.list"; echo "lint" > "$d/once.steps"; echo 0 > "$d/member.mode" ;;
  run)
    : > "$d/executed.nodes"
    while read -r f s; do
      if [ "$s" = "$CI_SHARD_INDEX" ]; then grep "^$f::" nodes.all >> "$d/executed.nodes"; fi
    done < plan.txt
    n="$(grep -c . "$d/executed.nodes")"
    printf 'passed=%s\nfailed=0\nerror=0\nskipped=0\nxfailed=0\nxpassed=0\n' "$n" > "$d/counts" ;;
esac
S
chmod +x stub.sh
cat > .localci <<'L'
# mirrors streamline's .localci: the shard branch only when CI_SHARD_COUNT is set
if [ -n "${CI_SHARD_COUNT:-}" ]; then
  [ "${CI_SHARD_INDEX:-0}" = 0 ] && step "lint" true
  step "fingerprint" echo "python 3.12.8 fixture-env"
  step "shard-collect" ./stub.sh collect
  step "pytest" ./stub.sh run
else
  step "lint" true
  step "pytest" true
fi
L
git add -A && git -c user.email=t@t -c user.name=t commit -q -m fixture && git push -q origin main 2>/dev/null
HEADSHA="$(git rev-parse HEAD)"

BASE="$WORK/base"; mkdir -p "$BASE"
for i in 0 1 2; do
  "$CI" run --shard "$i/3" > "$WORK/run$i.log" 2>&1 || { bad "fixture: shard $i run failed"; cat "$WORK/run$i.log"; }
  mkdir -p "$BASE/s$i" && cp .portable-ci/shard-result.json .portable-ci/shard-*.nodes .portable-ci/shard-partition.plan "$BASE/s$i/"
done

# fresh copy of the good shard results; prints its directory
copy_base() { local d; d="$(mktemp -d "$WORK/case.XXXX")"; cp -R "$BASE"/s0 "$BASE"/s1 "$BASE"/s2 "$d/"; printf '%s' "$d"; }
# --head is mandatory; a caller's own --head (later on the line) overrides the default.
merge() { local d="$1"; shift; "$CI" attest-merge --head "$HEADSHA" "$@" "$d/s0/shard-result.json" "$d/s1/shard-result.json" "$d/s2/shard-result.json" 2>&1; }
# set a scalar field of shard $2 in case dir $1:  setf DIR N key 'raw json value'
setf() { sed -i "s|^  \"$3\": .*|  \"$3\": $4,|" "$1/s$2/shard-result.json"; }
# expect REFUSED naming check $2 (and exit non-zero), no attestation line
expect_refuse() {
  local label="$1" code="$2" out rc; shift 2
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "REFUSED \[$code\]" && ! printf '%s' "$out" | grep -q 'attestation: passed'; then
    ok "check $code: $label -> REFUSED [$code]"
  else bad "check $code: $label (rc=$rc) $(printf '%s' "$out" | head -2)"; fi
}
# expect the run refused with check $2 reported (as first or any failure) and message fragment $3 in the output
expect_mentions() {
  local label="$1" code="$2" frag="$3" out rc; shift 3
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "\[$code\]" && printf '%s' "$out" | grep -qF -- "$frag" && ! printf '%s' "$out" | grep -q 'attestation: passed'; then
    ok "check $code: $label -> REFUSED [$code]"
  else bad "check $code: $label (rc=$rc) $(printf '%s' "$out" | head -3)"; fi
}
# expect a single attestation line and exit 0
expect_accept() {
  local label="$1" out rc; shift
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'attestation: passed @'; then ok "check F: $label -> attested"
  else bad "check F: $label (rc=$rc) $(printf '%s' "$out" | head -3)"; fi
}

# ---- producer ---------------------------------------------------------------
j="$BASE/s1/shard-result.json"
if grep -q "\"head_sha\": \"$HEADSHA\"" "$j" && grep -q '"shard_index": 1,' "$j" && grep -q '"shard_count": 3,' "$j" \
   && grep -q '"tree_clean": true,' "$j" && grep -q '"tree_clean_start": true,' "$j" && grep -q '"behind_main": "false",' "$j" \
   && grep -q '"exit": 0,' "$j" && grep -q '"counts": {"passed": 2, "failed": 0' "$j"; then
  ok "producer: result JSON carries sha, shard, clean tree, behind_main, exit, counts"
else bad "producer fields: $(cat "$j")"; fi
fp0="$(sed -n 's/^  "env_fingerprint": "\(.*\)",/\1/p' "$BASE/s0/shard-result.json")"
exp_fp="$(printf 'python 3.12.8 fixture-env\n' | sha256sum | cut -d' ' -f1)"
if [ "$fp0" = "$exp_fp" ]; then ok "producer: env_fingerprint is sha256 of the fingerprint step's output"; else bad "fingerprint $fp0 != $exp_fp"; fi
exp_ch="$(LC_ALL=C sort "$REPO/nodes.all" | sha256sum | cut -d' ' -f1)"
if grep -q "\"collect_hash\": \"$exp_ch\"" "$j"; then ok "producer: collect_hash is sha256 of the sorted collected node ids"; else bad "collect_hash"; fi
if grep -q '"step_results": {"fingerprint": "pass", "shard-collect": "pass", "pytest": "pass"}' "$j" \
   && grep -q '"step_results": {"lint": "pass", "fingerprint"' "$BASE/s0/shard-result.json"; then
  ok "producer: step_results recorded (lint only in shard 0)"
else bad "step_results: $(grep step_results "$j" "$BASE/s0/shard-result.json")"; fi

# ---- all good: attests ------------------------------------------------------
d="$(copy_base)"; out="$(merge "$d" --head "$HEADSHA")"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qE "^portable-ci attestation: passed @ ${HEADSHA:0:12} · 2/2 checks · sharded K=3 partition=[0-9a-f]{12} env=${fp0:0:12} seed=7 · aggregator portable-ci@[0-9.]+/[0-9a-f]{12}\$"; then
  ok "all-good: ONE attestation line (2/2 checks, fingerprint and shard-* plumbing not counted, sharded K=3 partition= env=, aggregator version)"
else bad "all-good (rc=$rc): $out"; fi
printf '%s' "$out" | grep -q '^shard-results (sha256 json/json+lists, post these): shard0=[0-9a-f]\{12\}/[0-9a-f]\{12\} shard1=[0-9a-f]\{12\}/[0-9a-f]\{12\} shard2=[0-9a-f]\{12\}/[0-9a-f]\{12\}$' \
  && ok "all-good: per-shard result digests printed (H audit trail)" || bad "digests: $out"
# order of arguments must not matter
out2="$("$CI" attest-merge --head "$HEADSHA" "$d/s2/shard-result.json" "$d/s0/shard-result.json" "$d/s1/shard-result.json" 2>&1)"
[ -n "$(printf '%s\n' "$out2" | grep '^portable-ci attestation: ')" ] && [ "$(printf '%s\n' "$out" | grep '^portable-ci attestation: ')" = "$(printf '%s\n' "$out2" | grep '^portable-ci attestation: ')" ] && ok "all-good: argument order does not change the attestation" || bad "order: $out2"

# ---- A: same commit -----------------------------------------------------------
d="$(copy_base)"; setf "$d" 2 head_sha '"0000000000000000000000000000000000000000"'
expect_refuse "one shard at a different 40-char head" A merge "$d"
d="$(copy_base)"; expect_refuse "head differs from the head being attested" A merge "$d" --head 1111111111111111111111111111111111111111
d="$(copy_base)"; setf "$d" 1 head_sha '"abc123"'
expect_refuse "head_sha is not 40 hex chars" A merge "$d"
d="$(copy_base)"; setf "$d" 1 tree_clean false
expect_refuse "tree dirty at the end of a shard" A merge "$d"
d="$(copy_base)"; setf "$d" 0 tree_clean_start false
expect_refuse "tree dirty at the start of a shard" A merge "$d"
d="$(copy_base)"; setf "$d" 2 behind_main '"true"'
expect_refuse "head is behind the remote main" A merge "$d"
d="$(copy_base)"; setf "$d" 2 behind_main '"unknown"'
expect_refuse "behind-main could not be established" A merge "$d"

# ---- B: same environment ----------------------------------------------------
d="$(copy_base)"; setf "$d" 1 env_fingerprint "\"$(printf '%s' "$fp0" | sed 's/^./f/;s/^ff/fe/')\""
expect_refuse "one shard's environment fingerprint differs by a byte" B merge "$d"
d="$(copy_base)"; setf "$d" 2 env_fingerprint '""'
expect_refuse "no fingerprint recorded" B merge "$d"

# ---- C: same collection -----------------------------------------------------
d="$(copy_base)"; setf "$d" 1 collect_hash "\"$(printf '%064d' 7)\""
expect_refuse "one shard recorded a different collect hash" C merge "$d"
d="$(copy_base)"; sed -i '1d' "$d/s2/shard-collect.nodes"
expect_refuse "a shard's shipped collection no longer matches its recorded hash" C merge "$d"

# ---- D: a true partition ----------------------------------------------------
# keep the recorded hash/counts consistent so ONLY the partition is wrong.
resum() { # DIR N : recompute executed hash and counts for shard N from its list
  local f="$1/s$2/shard-executed.nodes" h n
  h="$(LC_ALL=C sort "$f" | sha256sum | cut -d' ' -f1)"; n="$(grep -c . "$f")"
  setf "$1" "$2" executed_nodes_hash "\"$h\""
  setf "$1" "$2" counts "{\"passed\": $n, \"failed\": 0, \"error\": 0, \"skipped\": 0, \"xfailed\": 0, \"xpassed\": 0}"
}
d="$(copy_base)"; sed -i '1d' "$d/s2/shard-executed.nodes"; resum "$d" 2
expect_refuse "a node id dropped from one shard (hash and counts consistent)" D merge "$d"
d="$(copy_base)"; sed -i '1d' "$d/s2/shard-executed.nodes"
expect_refuse "a node id deleted from the executed list without fixing the hash" D merge "$d"
d="$(copy_base)"; head -1 "$d/s1/shard-executed.nodes" >> "$d/s2/shard-executed.nodes"; resum "$d" 2
expect_refuse "a node id executed in two shards" D merge "$d"
d="$(copy_base)"; echo 'tests/test_zzz.py::test_extra' >> "$d/s2/shard-executed.nodes"; resum "$d" 2
expect_refuse "a node id executed that was never collected" D merge "$d"
d="$(copy_base)"; setf "$d" 1 counts '{"passed": 1, "failed": 0, "error": 0, "skipped": 0, "xfailed": 0, "xpassed": 0}'
expect_refuse "counts do not reconcile with the executed node ids" D merge "$d"
d="$(copy_base)"; setf "$d" 1 partition_hash "\"$(printf '%064d' 9)\""
expect_refuse "partition_hash differs between shards" D merge "$d"
d="$(copy_base)"; # swap which shard ran test_a/test_b: lists are whole and consistent, but files are in the wrong shard
cp "$d/s1/shard-executed.nodes" "$WORK/swap"; cp "$d/s2/shard-executed.nodes" "$d/s1/shard-executed.nodes"; cp "$WORK/swap" "$d/s2/shard-executed.nodes"
resum "$d" 1; resum "$d" 2
expect_refuse "files executed in the wrong shard (sha256 mod K)" D merge "$d"

# ---- D: the recorded partition plan (0.10.2) ---------------------------------
# A duration-balanced plan need not satisfy sha256(path) mod K. a<->b swapped relative to mod K (a:1 b:2).
swap_ab() { # DIR : shards 1 and 2 swap test_a/test_b nodes, every plan says a->2 b->1, hashes/counts consistent
  cp "$1/s1/shard-executed.nodes" "$WORK/swap"; cp "$1/s2/shard-executed.nodes" "$1/s1/shard-executed.nodes"; cp "$WORK/swap" "$1/s2/shard-executed.nodes"
  resum "$1" 1; resum "$1" 2
  local s h
  for s in 0 1 2; do
    printf 'tests/test_a.py\t2\ntests/test_b.py\t1\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' > "$1/s$s/shard-partition.plan"
  done
  h="$(LC_ALL=C sort "$1/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"
  for s in 0 1 2; do setf "$1" "$s" partition_hash "\"$h\""; done
}
d="$(copy_base)"; swap_ab "$d"
expect_accept "duration-balanced plan that violates mod K is accepted (D)" merge "$d"
d="$(copy_base)"; swap_ab "$d"; for s in 0 1 2; do rm "$d/s$s/shard-partition.plan"; done
expect_mentions "same partition with no plan falls back to mod K and is refused, naming the rule" D "no partition plan was recorded, so the mod-K rule applied" merge "$d"
d="$(copy_base)"; expect_accept "no plan recorded: mod-K partition still accepted" bash -c "rm '$d'/s?/shard-partition.plan; '$CI' attest-merge --head '$HEADSHA' '$d/s0/shard-result.json' '$d/s1/shard-result.json' '$d/s2/shard-result.json' 2>&1"
d="$(copy_base)"; swap_ab "$d"; # shard 1 runs a (plan says 2): lists whole and consistent, plan says otherwise
cp "$d/s1/shard-executed.nodes" "$WORK/swap"; cp "$d/s2/shard-executed.nodes" "$d/s1/shard-executed.nodes"; cp "$WORK/swap" "$d/s2/shard-executed.nodes"; resum "$d" 1; resum "$d" 2
expect_mentions "a file executed by a shard the plan does not assign it to" D "plan does not assign to it" merge "$d"
d="$(copy_base)"; swap_ab "$d"; sed -i 's/^tests\/test_i.py\t0$/tests\/test_i.py\t1/' "$d/s0/shard-partition.plan" "$d/s1/shard-partition.plan" "$d/s2/shard-partition.plan"
h="$(LC_ALL=C sort "$d/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"; for s in 0 1 2; do setf "$d" "$s" partition_hash "\"$h\""; done
expect_mentions "plan (hash consistent) assigns a file to a shard that did not run it" D "plan does not assign to it" merge "$d"
d="$(copy_base)"; swap_ab "$d"; setf "$d" 0 partition_hash "\"$(printf '%064d' 5)\""; setf "$d" 1 partition_hash "\"$(printf '%064d' 5)\""; setf "$d" 2 partition_hash "\"$(printf '%064d' 5)\""
expect_mentions "plan does not hash to the recorded partition_hash (forged plan)" D "does not hash to its recorded partition_hash" merge "$d"
d="$(copy_base)"; swap_ab "$d"; printf 'tests/test_a.py\t1\ntests/test_b.py\t2\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' > "$d/s2/shard-partition.plan"
expect_mentions "shards carry differing plans" D "shards disagree on the partition plan" merge "$d"
d="$(copy_base)"; swap_ab "$d"; rm "$d/s2/shard-partition.plan"
expect_mentions "plan present in some shards but missing from one" D "all or none" merge "$d"
d="$(copy_base)"; swap_ab "$d"; for s in 0 1 2; do sed -i 's/^tests\/test_i.py\t0$/tests\/test_i.py\t3/' "$d/s$s/shard-partition.plan"; done
h="$(LC_ALL=C sort "$d/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"; for s in 0 1 2; do setf "$d" "$s" partition_hash "\"$h\""; done
expect_mentions "plan assigns a file to shard index >= K" D "shard index >= 3" merge "$d"
d="$(copy_base)"; swap_ab "$d"; for s in 0 1 2; do sed -i '/test_b.py/d' "$d/s$s/shard-partition.plan"; done
h="$(LC_ALL=C sort "$d/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"; for s in 0 1 2; do setf "$d" "$s" partition_hash "\"$h\""; done
expect_mentions "executed file absent from the plan" D "plan shard: none" merge "$d"
d="$(copy_base)"; swap_ab "$d"; for s in 0 1 2; do printf 'tests/test_a.py\t2\n' >> "$d/s$s/shard-partition.plan"; done
h="$(LC_ALL=C sort "$d/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"; for s in 0 1 2; do setf "$d" "$s" partition_hash "\"$h\""; done
expect_mentions "plan lists a file twice" D "more than once" merge "$d"
d="$(copy_base)"; swap_ab "$d"; # guard files stay exempt from the per-file plan rule (placed against the plan, still exactly-once under F)
grep '^tests/test_guard.py::' "$d/s0/shard-executed.nodes" >> "$d/s1/shard-executed.nodes"
sed -i '/^tests\/test_guard.py::/d' "$d/s0/shard-executed.nodes"; resum "$d" 0; resum "$d" 1
expect_accept "guard file executed outside its plan shard is still accepted (0.10.1 behaviour)" merge "$d"

# ---- D, plan format 2: test-level groups (a heavy file split across shards) ----------
# Format 1 stays byte-identical: a format-1 run records no groups sidecar and no groups hash.
if ! grep -q partition_groups_hash "$BASE/s1/shard-result.json" && [ ! -e "$BASE/s1/shard-partition.groups" ]; then
  ok "format 1: result records no groups hash and ships no sidecar (byte-compatible)"; else bad "format 1 leaked groups fields"; fi
P2='# plan-format: 2'
put_plan() { # DIR : plan lines on stdin, written to every shard; partition_hash kept consistent
  local s h; cat > "$WORK/plan.in"
  for s in 0 1 2; do cp "$WORK/plan.in" "$1/s$s/shard-partition.plan"; done
  h="$(LC_ALL=C sort "$WORK/plan.in" | sha256sum | cut -d' ' -f1)"
  for s in 0 1 2; do setf "$1" "$s" partition_hash "\"$h\""; done
}
put_groups() { # DIR : sidecar lines on stdin, written to every shard with its hash recorded
  local s h; cat > "$WORK/groups.in"
  h="$(LC_ALL=C sort "$WORK/groups.in" | sha256sum | cut -d' ' -f1)"
  for s in 0 1 2; do
    cp "$WORK/groups.in" "$1/s$s/shard-partition.groups"
    sed -i '/"partition_groups_hash"/d' "$1/s$s/shard-result.json"
    sed -i "s|^  \"partition_hash\": \(.*\)\$|  \"partition_hash\": \1\n  \"partition_groups_hash\": \"$h\",|" "$1/s$s/shard-result.json"
  done
}
# split tests/test_a.py into three groups g0/g1/g2 (one node each, one per shard); a third node is added to the collection
mk_split() { # DIR
  local s h
  for s in 0 1 2; do echo 'tests/test_a.py::test_three' >> "$1/s$s/shard-collect.nodes"; done
  for s in 0 1 2; do
    h="$(LC_ALL=C sort "$1/s$s/shard-collect.nodes" | sha256sum | cut -d' ' -f1)"; setf "$1" "$s" collect_hash "\"$h\""
  done
  sed -i '/^tests\/test_a.py::/d' "$1/s1/shard-executed.nodes"
  echo 'tests/test_a.py::test_one' >> "$1/s0/shard-executed.nodes"
  echo 'tests/test_a.py::test_two' >> "$1/s1/shard-executed.nodes"
  echo 'tests/test_a.py::test_three' >> "$1/s2/shard-executed.nodes"
  for s in 0 1 2; do resum "$1" "$s"; done
  printf '%s\ntests/test_a.py::g0\t0\ntests/test_a.py::g1\t1\ntests/test_a.py::g2\t2\ntests/test_b.py\t2\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' "$P2" | put_plan "$1"
  printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\ntests/test_a.py::g1\ttests/test_a.py::test_two\ntests/test_a.py::g2\ttests/test_a.py::test_three\n' | put_groups "$1"
}
d="$(copy_base)"; mk_split "$d"
expect_accept "format 2: one file split into 3 groups across 3 shards attests" merge "$d"
d="$(copy_base)"; mk_split "$d"; echo 'tests/test_a.py::test_one' >> "$d/s1/shard-executed.nodes"; resum "$d" 1
expect_mentions "a group's node executed in a shard its group is not assigned to (duplicated across shards)" D "node id(s) executed in more than one shard" merge "$d"
d="$(copy_base)"; mk_split "$d"; sed -i '/test_three/d' "$d/s2/shard-executed.nodes"; resum "$d" 2
expect_mentions "a group's node never ran (group missing)" D "did not run: tests/test_a.py::test_three" merge "$d"
d="$(copy_base)"; mk_split "$d"; sed -i '/test_one/d' "$d/s0/shard-executed.nodes"; echo 'tests/test_a.py::test_one' >> "$d/s2/shard-executed.nodes"; resum "$d" 0; resum "$d" 2
expect_mentions "a group's node run in the wrong shard" D "assigns to shard 0" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf '%s\ntests/test_a.py::g0\t0\ntests/test_a.py::g1\t1\ntests/test_a.py::g1\t2\ntests/test_b.py\t2\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' "$P2" | put_plan "$d"
expect_mentions "the same group listed in two shards of the plan" D "plan lists a file more than once: tests/test_a.py::g1" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\ntests/test_a.py::g1\ttests/test_a.py::test_two\ntests/test_a.py::g2\ttests/test_a.py::test_three\ntests/test_a.py::g2\ttests/test_a.py::test_ghost\n' | put_groups "$d"
expect_mentions "a node in a group but absent from the collection" D "absent from the collection: tests/test_a.py::test_ghost" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\ntests/test_a.py::g1\ttests/test_a.py::test_two\ntests/test_a.py::g2\ttests/test_a.py::test_three\ntests/test_a.py::g2\ttests/test_a.py::test_one\n' | put_groups "$d"
expect_mentions "a node listed in two groups" D "more than one group" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\ntests/test_a.py::g1\ttests/test_a.py::test_two\n' | put_groups "$d"
expect_mentions "a collected node of the split file in no group (and a plan group with no nodes)" D "in no group" merge "$d"
d="$(copy_base)"; mk_split "$d"; { printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\ntests/test_a.py::g1\ttests/test_a.py::test_two\n'; for _ in 1 2 3 4; do printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\n'; done; } | put_groups "$d"
expect_mentions "error cap is per rule: four repeated-node reasons do not hide a later empty-group reason" D "group tests/test_a.py::g2 lists no node ids" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf '%s\ntests/test_a.py\t1\ntests/test_a.py::g0\t0\ntests/test_a.py::g1\t1\ntests/test_a.py::g2\t2\ntests/test_b.py\t2\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' "$P2" | put_plan "$d"
expect_mentions "a whole file listed alongside its own groups" D "both whole and split into groups" merge "$d"
d="$(copy_base)"; mk_split "$d"; rm "$d/s2/shard-partition.groups"
expect_mentions "groups sidecar missing from one shard" D "all or none" merge "$d"
d="$(copy_base)"; mk_split "$d"; for s in 0 1 2; do rm "$d/s$s/shard-partition.groups"; done
expect_mentions "plan lists groups but no sidecar shipped" D "in no group" merge "$d"
d="$(copy_base)"; mk_split "$d"; echo 'tests/test_a.py::g0	tests/test_a.py::test_one' >> "$d/s1/shard-partition.groups"
expect_mentions "a shard's sidecar edited after hashing" D "does not hash to its recorded partition_groups_hash" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf 'tests/test_a.py::g0\ttests/test_a.py::test_two\ntests/test_a.py::g1\ttests/test_a.py::test_one\ntests/test_a.py::g2\ttests/test_a.py::test_three\n' > "$d/s2/shard-partition.groups"
h="$(LC_ALL=C sort "$d/s2/shard-partition.groups" | sha256sum | cut -d' ' -f1)"; sed -i "s|^  \"partition_groups_hash\": .*|  \"partition_groups_hash\": \"$h\",|" "$d/s2/shard-result.json"
expect_mentions "shards carry differing sidecars, each matching its own recorded hash" D "shards disagree on the groups sidecar" merge "$d"
d="$(copy_base)"; mk_split "$d"; printf '%s\ntests/test_a.py\t1\ntests/test_b.py\t2\ntests/test_guard.py\t0\ntests/test_i.py\t0\n' "$P2" | put_plan "$d"
expect_mentions "sidecar shipped but the plan lists no group line" D "names a group the plan does not list" merge "$d"
d="$(copy_base)"; mk_split "$d"; sed -i '1s/.*/# plan-format: 3/' "$d/s0/shard-partition.plan" "$d/s1/shard-partition.plan" "$d/s2/shard-partition.plan"
h="$(LC_ALL=C sort "$d/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"; for s in 0 1 2; do setf "$d" "$s" partition_hash "\"$h\""; done
expect_mentions "unknown plan format header" D "unsupported or misplaced header" merge "$d"
d="$(copy_base)"; printf 'tests/test_a.py::g0\ttests/test_a.py::test_one\n' | put_groups "$d"
expect_mentions "sidecar with a format-1 plan" D "format-1 plan" merge "$d"

# ---- E: same pytest behaviour -----------------------------------------------
d="$(copy_base)"; setf "$d" 1 seed '"8"'
expect_refuse "one shard ran with a different seed" E merge "$d"
d="$(copy_base)"; setf "$d" 2 pytest_args '"-q -m not-live --dist load"'
expect_refuse "one shard ran with different pytest args" E merge "$d"
d="$(copy_base)"; setf "$d" 0 seed '""'; setf "$d" 1 seed '""'; setf "$d" 2 seed '""'
expect_refuse "no explicit seed recorded" E merge "$d"

# ---- F: guards run once -----------------------------------------------------
# a guard may run in ANY one shard (streamline hashes guard files across shards like any other file)
d="$(copy_base)"; # the guard file's nodes move from shard 0 to shard 1: executed exactly once, so accepted
grep '^tests/test_guard.py::' "$d/s0/shard-executed.nodes" >> "$d/s1/shard-executed.nodes"
sed -i '/^tests\/test_guard.py::/d' "$d/s0/shard-executed.nodes"; resum "$d" 0; resum "$d" 1
expect_accept "guard tests ran only in shard 1" merge "$d"
d="$(copy_base)"; # the guard file's nodes are in no shard at all
sed -i '/^tests\/test_guard.py::/d' "$d/s0/shard-executed.nodes"; resum "$d" 0
expect_mentions "guard file executed in no shard" F "has no executed node in any shard" merge "$d"
d="$(copy_base)"; # the guard file is split across shards 0 and 2 (each node once, the FILE twice)
grep '^tests/test_guard.py::test_ratchet' "$d/s0/shard-executed.nodes" >> "$d/s2/shard-executed.nodes"
sed -i '/^tests\/test_guard.py::test_ratchet/d' "$d/s0/shard-executed.nodes"; resum "$d" 0; resum "$d" 2
expect_mentions "guard file executed in shards 0 and 2" F "executed in more than one shard" merge "$d"
d="$(copy_base)"; grep '^tests/test_guard.py::test_ratchet' "$d/s0/shard-executed.nodes" >> "$d/s2/shard-executed.nodes"
sed -i '/^tests\/test_guard.py::test_ratchet/d' "$d/s0/shard-executed.nodes"; resum "$d" 0; resum "$d" 2
out="$(merge "$d")"; if printf '%s' "$out" | grep -q 'guards run once, in shard 0'; then bad "the old shard-0 message still fires"; else ok "check F: no shard-0 guard message remains"; fi
d="$(copy_base)"; sed -i 's|^  "step_results": {|  "step_results": {"lint": "pass", |' "$d/s1/shard-result.json"
expect_refuse "a run-once step (lint) also ran in shard 1" F merge "$d"
d="$(copy_base)"; setf "$d" 2 guard_files '["tests/test_guard.py", "tests/test_b.py"]'
expect_refuse "guard file lists differ between shards" F merge "$d"
d="$(copy_base)"; sed -i 's|"lint": "pass", ||' "$d/s0/shard-result.json"
expect_refuse "the run-once step never ran in shard 0" F merge "$d"

# ---- G: every shard has a verdict -------------------------------------------
d="$(copy_base)"; expect_refuse "only two of three shard results supplied" G "$CI" attest-merge --head "$HEADSHA" "$d/s0/shard-result.json" "$d/s1/shard-result.json"
d="$(copy_base)"; expect_refuse "a shard result file does not exist (shard killed)" G "$CI" attest-merge --head "$HEADSHA" "$d/s0/shard-result.json" "$d/s1/shard-result.json" "$d/s9/shard-result.json"
d="$(copy_base)"; setf "$d" 2 exit 1
expect_refuse "a shard exited non-zero" G merge "$d"
d="$(copy_base)"; setf "$d" 1 verdict '"FAILED"'
expect_refuse "a shard's verdict is FAILED" G merge "$d"
d="$(copy_base)"; sed -i 's|"pytest": "pass"|"pytest": "FAIL"|' "$d/s1/shard-result.json"
expect_refuse "a shard has a failed step" G merge "$d"
d="$(copy_base)"; expect_refuse "the same shard supplied twice" G "$CI" attest-merge --head "$HEADSHA" "$d/s0/shard-result.json" "$d/s1/shard-result.json" "$d/s1/shard-result.json"
d="$(copy_base)"; : > "$d/s2/shard-result.json"
expect_refuse "an empty result file (killed mid-write)" G merge "$d"

# ---- H: provenance ----------------------------------------------------------
d="$(copy_base)"; setf "$d" 1 portable_ci_version '"0.0.1"'
expect_refuse "shards produced by different portable-ci versions" H merge "$d"
d="$(copy_base)"; setf "$d" 2 schema 2
expect_refuse "unknown result schema" H merge "$d"
d="$(copy_base)"; setf "$d" 0 kind '"something-else"'
expect_refuse "not a shard result" H merge "$d"


# ---- review R-SHARD fold: isolating and added controls ------------------------
# A: --head is mandatory; no all-shards-at-an-old-head attestation
d="$(copy_base)"; expect_refuse "no --head given" A "$CI" attest-merge "$d/s0/shard-result.json" "$d/s1/shard-result.json" "$d/s2/shard-result.json"
d="$(copy_base)"; expect_refuse "--head is a 12-char prefix" A merge "$d" --head "${HEADSHA:0:12}"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n head_sha "\"${HEADSHA:0:12}\""; done
expect_refuse "ALL shards at a 12-char head (isolates the 40-hex condition)" A merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n head_sha '"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'; done
expect_refuse "ALL shards consistently at an older head" A merge "$d"
orphan="$(git -c user.email=t@t -c user.name=t commit-tree "$(git hash-object -t tree /dev/null)" -m unrelated)"
d="$(copy_base)"; expect_refuse "head is behind the current remote main at attest time" A merge "$d" --main "$orphan"
d="$(copy_base)"; expect_refuse "current remote main cannot be established" A merge "$d" --main 0000000000000000000000000000000000000000
d="$(copy_base)"; out="$(merge "$d" --no-main-check)"
printf '%s' "$out" | grep -q '^portable-ci attestation: passed' && ok "--no-main-check is an explicit opt-out (still attests)" || bad "--no-main-check: $out"
d="$(copy_base)"; sed -i 's|^  "tree_clean": true,|  "tree_clean": "true",|' "$d/s1/shard-result.json"
expect_refuse "tree_clean as the string \"true\" (type-strict)" A merge "$d"
d="$(copy_base)"; sed -i 's|^  "behind_main": "false",|  "behind_main": false,|' "$d/s1/shard-result.json"
expect_refuse "behind_main as a bare literal (type-strict)" A merge "$d"
# C: collect_hash equality isolated (hash consistent with the shipped list)
d="$(copy_base)"; echo 'tests/test_extra.py::test_x' >> "$d/s2/shard-collect.nodes"
setf "$d" 2 collect_hash "\"$(LC_ALL=C sort "$d/s2/shard-collect.nodes" | sha256sum | cut -d' ' -f1)\""
expect_refuse "one shard collected an extra node (its own hash consistent)" C merge "$d"
# D: union == collected isolated (same file, one node renamed, totals equal)
d="$(copy_base)"; sed -i 's/test_two$/test_twoX/' "$d/s1/shard-executed.nodes"; resum "$d" 1
expect_refuse "same-file node substitution with equal totals" D merge "$d"
d="$(copy_base)"; setf "$d" 1 counts '{"passed": "2", "failed": 0, "error": 0, "skipped": 0, "xfailed": 0, "xpassed": 0}'
expect_refuse "counts with a string where an integer belongs" G merge "$d"
# G: counts must be green; verdict must name flakes; steps are an allowlist
d="$(copy_base)"; setf "$d" 1 counts '{"passed": 1, "failed": 1, "error": 0, "skipped": 0, "xfailed": 0, "xpassed": 0}'
expect_refuse "counts show a failed test though exit is 0 (totals still reconcile)" G merge "$d"
d="$(copy_base)"; setf "$d" 1 counts '{"passed": 1, "failed": 0, "error": 1, "skipped": 0, "xfailed": 0, "xpassed": 0}'
expect_refuse "counts show an errored test though exit is 0" G merge "$d"
d="$(copy_base)"; setf "$d" 1 counts '{"passed": null, "failed": 0, "error": 0, "skipped": 0, "xfailed": 0, "xpassed": 0}'
expect_refuse "a null count (totals no longer reconcile)" D merge "$d"
d="$(copy_base)"; setf "$d" 1 verdict '"passed-on-rerun"'; setf "$d" 1 flaked '""'
expect_refuse "passed-on-rerun that names nothing" G merge "$d"
d="$(copy_base)"; setf "$d" 1 verdict '"passed-on-rerun"'; setf "$d" 1 flaked '"unknown"'
expect_refuse "passed-on-rerun that says only unknown" G merge "$d"
d="$(copy_base)"; sed -i 's|"pytest": "pass"|"pytest": "skipped"|' "$d/s1/shard-result.json"
expect_refuse "a step with status skipped" G merge "$d"
d="$(copy_base)"; sed -i 's|, "pytest": "pass"||' "$d/s1/shard-result.json"
expect_refuse "the pytest step is absent from one shard" G merge "$d"
d="$(copy_base)"; for n in 0 1 2; do sed -i 's|^  "step_results": {|  "step_results": {"review": "advisory-fail", |' "$d/s$n/shard-result.json"; done
out="$(merge "$d")"; printf '%s' "$out" | grep -q '^portable-ci attestation: passed' && ok "an advisory finding does not refuse (same as an unsharded run)" || bad "advisory: $out"
# H: provenance
d="$(copy_base)"; sed -i 's|^  "exit": 0,|  "exit": 0,\n  "exit": 1,|' "$d/s1/shard-result.json"
expect_refuse "duplicate key (exit 0 then exit 1) is read differently by jq" H merge "$d"
d="$(copy_base)"; setf "$d" 1 collect_nodes_file '"../s0/shard-collect.nodes"'
expect_refuse "node-list file name taken from the JSON (path traversal)" H merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n portable_ci_version '"0.0.1"'; done
expect_refuse "every shard from a runner that is not this aggregator's version" H merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n portable_ci_version '""'; done
expect_refuse "empty runner version on every shard" H merge "$d"
# F: the guard match is anchored at the start of the node id
src="$(sed -n '/^_ag_guard_hits()/,/^}/p' "$CI")"
printf 'xtests/test_guard.py::t
other/tests/test_guard.py::t
' > "$WORK/nodes.sub"
printf 'tests/test_guard.py::t
' > "$WORK/nodes.exact"; printf 'tests/test_guard.py
' > "$WORK/guard.one"
if [ -n "$src" ] && [ -z "$(bash -c "$src; _ag_guard_hits $WORK/guard.one gi=0 $WORK/nodes.sub")" ] && [ "$(bash -c "$src; _ag_guard_hits $WORK/guard.one gi=0 $WORK/nodes.exact")" = " 0" ]; then
  ok "check F: guard match is anchored (substring paths do not count)"; else bad "check F anchoring"; fi
# an inherited shard environment must not turn an UNSHARDED run into a subset (finding 4)
rm -rf .portable-ci; out="$(CI_SHARD_COUNT=3 CI_SHARD_INDEX=1 CI_SHARD_DIR="$WORK/leak" "$CI" run 2>&1)"
if printf '%s' "$out" | grep -q '▶ lint' && [ ! -e .portable-ci/shard-result.json ] && [ ! -e "$WORK/leak" ]; then
  ok "unsharded run ignores inherited CI_SHARD_* (full step set, no shard output)"; else bad "env leak: $out"; fi

# ---- sites that stayed green when silenced individually (shard-mutation.sh sites): isolating tests ----
d="$(copy_base)"; ( cd "$WORK" && expect_refuse "no remote main can be established (not in a clone, no --main)" A "$CI" attest-merge --head "$HEADSHA" "$d/s0/shard-result.json" "$d/s1/shard-result.json" "$d/s2/shard-result.json" )
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n env_fingerprint '""'; done
expect_refuse "no fingerprint on ANY shard" B merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n env_fingerprint '"abcdef0123456789"'; done
expect_refuse "the same short non-sha256 fingerprint on every shard" B merge "$d"
d="$(copy_base)"; rm "$d/s1/shard-collect.nodes"
expect_refuse "one shard's collected node list is missing" C merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n pytest_args '""'; done
expect_refuse "no pytest_args on any shard" E merge "$d"
d="$(copy_base)"; setf "$d" 1 shard_count 4
expect_refuse "shard_count differs in one shard" G merge "$d"
d="$(copy_base)"; setf "$d" 1 shard_index '"x"'
expect_refuse "non-numeric shard_index" G merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n step_results '{}'; setf "$d" $n once_steps '[]'; done
expect_refuse "no steps recorded on any shard" G merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n shard_count '"x"'; done
expect_refuse "shard_count is not a number on any shard" G merge "$d"
d="$(copy_base)"; for n in 0 1 2; do setf "$d" $n partition_hash '""'; done
expect_refuse "no partition_hash on any shard" D merge "$d"
d="$(copy_base)"; setf "$d" 2 once_steps '["lint", "mypy"]'
expect_refuse "once_steps lists differ between shards" F merge "$d"

# ---- review OPUS-SHARD fold ---------------------------------------------------
# 1 HIGH: a shard run's own line must not carry the attestation prefix (a judge gate keyed on it would accept 1/K of a suite)
if ! grep -q 'portable-ci attestation:' "$WORK/run1.log" && grep -q '^portable-ci shard-result: passed @ [0-9a-f]\{12\} · [0-9]/[0-9] checks · shard 1/3 · NOT a verdict' "$WORK/run1.log"; then
  ok "shard run prints a shard-result line, never the 'portable-ci attestation:' prefix"
else bad "shard line: $(grep -a 'portable-ci' "$WORK/run1.log" | tail -2)"; fi
# 4 MED: version is bumped past the released 0.9.0
case "$("$CI" --version)" in "portable-ci 0.9."*|"portable-ci 0.8."*) bad "VERSION not bumped past 0.9.x" ;; *) ok "VERSION is past the released 0.9.0 (shard-capable installs are distinguishable)" ;; esac
# 2 MED: attempt history
mkattempt() { # DIR N exit failed_tests_json -> writes DIR/att.json from base shard N
  cp "$BASE/s$2/shard-result.json" "$1/att.json"
  sed -i "s|^  \"exit\": .*|  \"exit\": $3,|; s|^  \"verdict\": .*|  \"verdict\": \"FAILED\",|; s|^  \"failed_tests\": .*|  \"failed_tests\": $4,|" "$1/att.json"
}
d="$(copy_base)"; mkattempt "$d" 1 1 '["tests/test_a.py::test_one"]'
out="$(merge "$d" --failed-attempt "$d/att.json")"
printf '%s' "$out" | grep -q '^portable-ci attestation: passed-on-rerun @ .* · flaked: shard 1: tests: tests/test_a.py::test_one · aggregator' \
  && ok "failed attempt supplied: attested as passed-on-rerun, naming shard and test" || bad "failed attempt: $out"
d="$(copy_base)"; mkattempt "$d" 1 1 '[]'
expect_refuse "failed attempt that names no failing test" G merge "$d" --failed-attempt "$d/att.json"
d="$(copy_base)"; mkattempt "$d" 1 0 '["t::x"]'; sed -i 's|^  "verdict": .*|  "verdict": "passed",|' "$d/att.json"
expect_refuse "an 'attempt' that actually passed" G merge "$d" --failed-attempt "$d/att.json"
d="$(copy_base)"; mkattempt "$d" 1 1 '["t::x"]'; sed -i 's|^  "head_sha": .*|  "head_sha": "1111111111111111111111111111111111111111",|' "$d/att.json"
expect_refuse "failed attempt from a different head" A merge "$d" --failed-attempt "$d/att.json"
d="$(copy_base)"; mkattempt "$d" 1 1 '["t::x"]'; sed -i 's|^  "shard_count": .*|  "shard_count": 4,|' "$d/att.json"
expect_refuse "failed attempt from a different shard count" G merge "$d" --failed-attempt "$d/att.json"
d="$(copy_base)"; expect_refuse "failed attempt file missing" G merge "$d" --failed-attempt "$d/nope.json"
# 8 LOW: member mode is recorded and not aggregable
grep -q '"member_mode": "0",' "$BASE/s1/shard-result.json" && ok "producer records member_mode from the evidence file" || bad "member_mode not recorded"
d="$(copy_base)"; setf "$d" 1 member_mode '"1"'
expect_refuse "a shard ran in negatives member mode" A merge "$d"
grep -q '"failed_tests": \[\],' "$BASE/s1/shard-result.json" && ok "producer records failed_tests (empty on a green shard)" || bad "failed_tests field"
# survivors: a duplicated id inside one shard's list with hash and counts edited to match
d="$(copy_base)"; dupline="$(head -1 "$d/s1/shard-executed.nodes")"; echo "$dupline" >> "$d/s1/shard-executed.nodes"; resum "$d" 1
expect_refuse "an id duplicated inside one shard (hash and counts consistent)" D merge "$d"

# ---- passed-on-rerun is named, not hidden -----------------------------------
d="$(copy_base)"; setf "$d" 1 verdict '"passed-on-rerun"'; setf "$d" 1 flaked '"pytest; tests: tests/test_a.py::test_one"'
out="$(merge "$d")"
if printf '%s' "$out" | grep -q '^portable-ci attestation: passed-on-rerun @ .* · flaked: shard 1: pytest; tests: tests/test_a.py::test_one · aggregator'; then
  ok "passed-on-rerun: attested as the WEAKER verdict, naming shard and test"
else bad "passed-on-rerun: $out"; fi

# ---- a refusal prints nothing on stdout -------------------------------------
d="$(copy_base)"; setf "$d" 2 exit 1
if [ -z "$("$CI" attest-merge --head "$HEADSHA" "$d"/s?/shard-result.json 2>/dev/null)" ]; then ok "a refusal writes nothing to stdout"; else bad "stdout on refusal"; fi

# ---- known answer: sha256(path) mod K (independent of the fixture) ----------
src="$(sed -n '/^_path_shard()/,/^}/p' "$CI"; sed -n '/^_sha256()/,/^}/p' "$CI")"
ka="$(bash -c "$src; for a in 'tests/test_a.py 3' 'tests/test_a.py 4' 'tests/test_d.py 2' 'x 1'; do _path_shard \$a; echo; done" | paste -sd' ' -)"
[ "$ka" = "1 3 0 0" ] && ok "known answer: _path_shard matches Python's int(sha256) % K" || bad "_path_shard: $ka"

# ---- summed counts printed under the attestation ----------------------------
# Different counts per shard (each still sums to its executed node ids: 4, 2, 2).
setcounts() { # DIR N passed skipped xfailed
  setf "$1" "$2" counts "{\"passed\": $3, \"failed\": 0, \"error\": 0, \"skipped\": $4, \"xfailed\": $5, \"xpassed\": 0}"
}
d="$(copy_base)"; setcounts "$d" 0 3 1 0; setcounts "$d" 1 2 0 0; setcounts "$d" 2 1 0 1
out="$(merge "$d" | grep -v '^portable-ci attest-merge: progress: ')"  # merge folds stderr in; progress lines are not the format under test
exp_tail="$(printf 'shard 0/3: 3 passed, 0 failed, 0 errors, 1 skipped\nshard 1/3: 2 passed, 0 failed, 0 errors, 0 skipped\nshard 2/3: 1 passed, 0 failed, 0 errors, 0 skipped\ntotal: 6 passed, 0 failed, 0 errors, 1 skipped')"
if [ "$(printf '%s\n' "$out" | tail -4)" = "$exp_tail" ]; then ok "counts: per-shard lines and total equal the sum of the 3 fixture shards (6/0/0/1)"
else bad "counts totals: $out"; fi
# line 1 is byte-identical to the format consumers parse (built independently from the fixture's own values)
ver="$("$CI" --version | sed 's/^portable-ci //')"; asha="$(sha256sum "$CI" | cut -c1-12)"
ph="$(sed -n 's/^  "partition_hash": "\(.\{12\}\).*/\1/p' "$d/s0/shard-result.json")"; ef="$(sed -n 's/^  "env_fingerprint": "\(.\{12\}\).*/\1/p' "$d/s0/shard-result.json")"
exp1="portable-ci attestation: passed @ ${HEADSHA:0:12} · 2/2 checks · sharded K=3 partition=$ph env=$ef seed=7 · aggregator portable-ci@$ver/$asha"
if [ "$(printf '%s\n' "$out" | sed -n 1p)" = "$exp1" ] && printf '%s\n' "$out" | sed -n 2p | grep -q '^shard-results (sha256 json/json+lists, post these): shard0='; then
  ok "counts: line 1 (the attestation line) is byte-identical; shard-results line still second"
else bad "line 1 changed: $(printf '%s\n' "$out" | sed -n 1p)"; fi
# a shard without counts: the total is unavailable, never a partial number. check G refuses such a result
# before this point, so the reporter is exercised directly.
d="$(copy_base)"; setcounts "$d" 0 3 1 0; setcounts "$d" 2 1 0 1; setf "$d" 1 counts '{"passed": null, "failed": null, "error": null, "skipped": null, "xfailed": null, "xpassed": null}'
src="$(sed -n '/^_rj()/,/^}/p;/^_rj_obj()/,/^}/p;/^_ag_counts_report()/,/^}/p' "$CI")"
out="$(bash -c "$src; _ag_counts_report '0|$d/s0/shard-result.json' '1|$d/s1/shard-result.json' '2|$d/s2/shard-result.json'")"
if [ "$(printf '%s\n' "$out" | tail -1)" = "total: unavailable (shard 1 has no counts)" ] && ! printf '%s' "$out" | grep -q '^total: [0-9]'; then
  ok "counts: a shard without counts -> 'total: unavailable', not a number"
else bad "missing counts: $out"; fi
expect_mentions "end to end, a shard result without counts is still refused" G "not six bare integers" merge "$d"
# --failed-attempt: totals come from the passing attempt only; the failed attempt is noted on its own line
d="$(copy_base)"; setcounts "$d" 0 3 1 0; mkattempt "$d" 1 1 '["tests/test_a.py::test_one"]'
sed -i 's|^  "counts": .*|  "counts": {"passed": 1, "failed": 1, "error": 0, "skipped": 0, "xfailed": 0, "xpassed": 0},|' "$d/att.json"
out="$(merge "$d" --failed-attempt "$d/att.json")"
if printf '%s\n' "$out" | grep -qx 'total: 7 passed, 0 failed, 0 errors, 1 skipped' \
   && printf '%s\n' "$out" | grep -qx 'failed attempt (not counted in the totals): shard 1: tests: tests/test_a.py::test_one' \
   && [ "$(printf '%s\n' "$out" | grep -c '^shard [0-9]/3:')" -eq 3 ]; then
  ok "counts: --failed-attempt totals come from the passing attempt only; failed attempt noted separately"
else bad "failed-attempt counts: $out"; fi

# ---- plan format 2, end to end; a guard file is never split ---------------------------------------------
# A real `ci run --shard i/3` with a stub runner writes a format-2 plan and its sidecar, every shard runs, and
# `ci attest-merge` attests. Node ids include parametrised ids containing `::` and spaces.
REPO2="$WORK/repo2"; ORIGIN2="$WORK/origin2.git"
git init -q --bare "$ORIGIN2"
mkdir -p "$REPO2/tests" && cd "$REPO2" || exit 1
git init -q -b main . && git remote add origin "$ORIGIN2"
cat > nodes.all <<'N'
tests/test_guard.py::test_repo_wide
tests/test_guard.py::test_ratchet
tests/test_heavy.py::test_plain
tests/test_heavy.py::test_param[a::b c-1]
tests/test_heavy.py::test_param[x y-2]
tests/test_heavy.py::TestK::test_m[p q]
tests/test_light.py::test_one
N
printf '# plan-format: 2\ntests/test_guard.py\t0\ntests/test_heavy.py::g0\t1\ntests/test_heavy.py::g1\t2\ntests/test_light.py\t0\n' > plan.good
printf 'tests/test_heavy.py::g0\ttests/test_heavy.py::test_plain\ntests/test_heavy.py::g0\ttests/test_heavy.py::test_param[a::b c-1]\ntests/test_heavy.py::g1\ttests/test_heavy.py::test_param[x y-2]\ntests/test_heavy.py::g1\ttests/test_heavy.py::TestK::test_m[p q]\n' > groups.good
printf '# plan-format: 2\ntests/test_guard.py::g0\t0\ntests/test_guard.py::g1\t1\ntests/test_heavy.py\t2\ntests/test_light.py\t0\n' > plan.badguard
printf 'tests/test_guard.py::g0\ttests/test_guard.py::test_repo_wide\ntests/test_guard.py::g1\ttests/test_guard.py::test_ratchet\n' > groups.badguard
cat > stub.sh <<'S'
#!/usr/bin/env bash
# stub test runner for a format-2 plan: stub.sh collect | run   (PLAN_KIND selects plan.$PLAN_KIND / groups.$PLAN_KIND)
d="$CI_SHARD_DIR"
case "$1" in
  collect)
    cp nodes.all "$d/collect.nodes"; cp "plan.$PLAN_KIND" "$d/partition.plan"; cp "groups.$PLAN_KIND" "$d/partition.groups"
    echo "-q -m not-live --dist loadfile" > "$d/pytest.args"; echo "7" > "$d/seed"
    echo "tests/test_guard.py" > "$d/guards.list"; echo 0 > "$d/member.mode" ;;
  run)
    : > "$d/executed.nodes"
    grep -v '^#' "plan.$PLAN_KIND" | while IFS=$'\t' read -r f s; do
      [ "$s" = "$CI_SHARD_INDEX" ] || continue
      case "$f" in
        *::*) awk -F'\t' -v g="$f" '$1 == g { print $2 }' "groups.$PLAN_KIND" >> "$d/executed.nodes" ;;
        *)    grep -F "$f::" nodes.all >> "$d/executed.nodes" ;;
      esac
    done
    n="$(grep -c . "$d/executed.nodes")"
    printf 'passed=%s\nfailed=0\nerror=0\nskipped=0\nxfailed=0\nxpassed=0\n' "$n" > "$d/counts" ;;
esac
S
chmod +x stub.sh
cat > .localci <<'L'
if [ -n "${CI_SHARD_COUNT:-}" ]; then
  step "fingerprint" echo "fixture-env"
  step "shard-collect" ./stub.sh collect
  step "pytest" ./stub.sh run
fi
L
git add -A && git -c user.email=t@t -c user.name=t commit -q -m fixture2 && git push -q origin main 2>/dev/null
HEAD2="$(git rev-parse HEAD)"
E2E="$WORK/e2e"; mkdir -p "$E2E"
for i in 0 1 2; do
  PLAN_KIND=good "$CI" run --shard "$i/3" > "$WORK/e2e$i.log" 2>&1 || { bad "e2e fixture: shard $i run failed"; cat "$WORK/e2e$i.log"; }
  mkdir -p "$E2E/s$i" && cp .portable-ci/shard-result.json .portable-ci/shard-*.nodes .portable-ci/shard-partition.* "$E2E/s$i/"
done
out="$("$CI" attest-merge --head "$HEAD2" "$E2E/s0/shard-result.json" "$E2E/s1/shard-result.json" "$E2E/s2/shard-result.json" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'attestation: passed @' && printf '%s' "$out" | grep -q '^total: 7 passed' \
   && grep -qF 'tests/test_heavy.py::test_param[a::b c-1]' "$E2E/s1/shard-executed.nodes" \
   && grep -qF 'tests/test_heavy.py::test_param[x y-2]' "$E2E/s2/shard-executed.nodes"; then
  ok "format 2 end to end: ci run --shard x3 with a plan + sidecar, ids with '::' and spaces, attests (guard file whole)"
else bad "format 2 end to end (rc=$rc): $out"; fi
# a format-2 plan that splits a guard file is refused by `ci run --shard` before any test runs
PLAN_KIND=badguard "$CI" run --shard 0/3 > "$WORK/badguard.log" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'splits guard file tests/test_guard.py' "$WORK/badguard.log" && ! grep -q '▶ pytest' "$WORK/badguard.log" \
   && [ ! -s .portable-ci/shard/executed.nodes ]; then
  ok "guard file split by a format-2 plan: ci run --shard refuses before the test step, naming the file"
else bad "split guard file not refused early (rc=$rc): $(cat "$WORK/badguard.log")"; fi
# a format-2 plan run by a ci that predates format 2, and shards that disagree on version: refused by name under H
V2="$WORK/e2e-old"; rm -rf "$V2"; cp -r "$E2E" "$V2"
for i in 0 1 2; do sed -i 's|^  "portable_ci_version": .*|  "portable_ci_version": "0.10.2",|' "$V2/s$i/shard-result.json"; done
expect_mentions "format-2 plan from a pre-format-2 ci names the mismatch" H "plan is format 2" \
  "$CI" attest-merge --head "$HEAD2" "$V2/s0/shard-result.json" "$V2/s1/shard-result.json" "$V2/s2/shard-result.json"
sed -i 's|^  "portable_ci_version": .*|  "portable_ci_version": "0.11.0",|' "$V2/s1/shard-result.json"
expect_mentions "shards disagreeing on portable_ci_version name both versions" H "disagree on portable_ci_version: 0.10.2 vs 0.11.0" \
  "$CI" attest-merge --head "$HEAD2" "$V2/s0/shard-result.json" "$V2/s1/shard-result.json" "$V2/s2/shard-result.json"
cd "$REPO" || exit 1

# ---- one pass per shard, not one process per executed file (attest-merge speed) -----------------
# The per-file plan check started 4-5 processes per executed file and the guard check one awk per guard
# file per shard: ~30 minutes for a 1,900-file suite where process start is slow (Git Bash on Windows).
# Known answers for the two single-pass helpers, then a count of the awk/grep/sed processes one
# aggregation starts, which must not grow with the number of executed files or guard files.
src="$(sed -n '/^_ag_plan_misassigned()/,/^}/p' "$CI"; sed -n '/^_ag_guard_hits()/,/^}/p' "$CI")"
U="$WORK/unit"; mkdir -p "$U"
printf 'tests/a.py\t1\ntests/b.py\t2\ntests/c.py\t01\ntests/s.py::g0\t1\n' > "$U/plan"
printf 'tests/s.py\n' > "$U/split"; printf 'tests/guard.py\n' > "$U/guards"
pm() { bash -c "$src; _ag_plan_misassigned \"\$@\"" _ "$U/plan" "$U/split" "$U/guards" "$U/exec" "$1" | paste -sd'|' -; }
printf 'tests/a.py::t1\ntests/a.py::t2[x::y]\ntests/guard.py::t\ntests/s.py::t\n' > "$U/exec"
[ "$(pm 1)" = "" ] && ok "plan pass: own file, guard file and split file -> nothing reported" || bad "plan pass (clean): $(pm 1)"
[ "$(pm 2)" = "tests/a.py|1" ] && ok "plan pass: a file of another shard is reported with its plan shard" || bad "plan pass (wrong shard): $(pm 2)"
printf 'tests/z.py::t\ntests/b.py::t\ntests/a.py::t\n' > "$U/exec"
[ "$(pm 1)" = "tests/b.py|2" ] && ok "plan pass: the FIRST bad file in LC_ALL=C order is the one reported" || bad "plan pass (first bad): $(pm 1)"
printf 'tests/new.py::t\n' > "$U/exec"
[ "$(pm 1)" = "tests/new.py|" ] && ok "plan pass: a file absent from the plan is reported with an empty plan shard" || bad "plan pass (absent): $(pm 1)"
printf 'tests/c.py::t\n' > "$U/exec"
[ "$(pm 1)" = "tests/c.py|01" ] && ok "plan pass: shard indexes compare as strings (01 is not 1)" || bad "plan pass (string compare): $(pm 1)"
printf 'tests/guard.py\n\ntests/g2.py\ntests/never.py\ntests/guard.py\ntests/g2.py::K\n' > "$U/gl"
printf 'tests/guard.py::a\ntests/guard.pyx::b\ntests/g2.py::K::m[1::2]\n' > "$U/e0"
printf 'xtests/guard.py::a\ntests/g2.py::z\ntests/g2.py::z2\n' > "$U/e1"
gh="$(bash -c "$src; _ag_guard_hits \"\$@\"" _ "$U/gl" gi=0 "$U/e0" gi=1 "$U/e1" | paste -sd'|' -)"
[ "$gh" = " 0| 0 1|| 0| 0" ] && ok "guard pass: one line per listed guard, lists holding a node of it, starts-with match only" || bad "guard pass: '$gh'"
gh="$(bash -c "$src; _ag_guard_hits \"\$@\"" _ "$U/gl" | paste -sd'|' -)"
[ "$gh" = "||||" ] && ok "guard pass: no executed list -> no guard is seen (the caller refuses under F)" || bad "guard pass (no lists): '$gh'"

# widen DIR N: N more test files and N more guard files (one node each, file j in shard j%3); every
# list, plan, hash and count stays consistent, so the widened set must still attest.
widen() {
  local d="$1" n="$2" j s h gl='"tests/test_guard.py"'
  for ((j = 1; j <= n; j++)); do
    s=$((j % 3))
    printf 'tests/test_w%s.py::test_one\ntests/test_wg%s.py::test_one\n' "$j" "$j" >> "$d/s$s/shard-executed.nodes"
    for h in 0 1 2; do
      printf 'tests/test_w%s.py::test_one\ntests/test_wg%s.py::test_one\n' "$j" "$j" >> "$d/s$h/shard-collect.nodes"
      printf 'tests/test_w%s.py\t%s\ntests/test_wg%s.py\t%s\n' "$j" "$s" "$j" "$s" >> "$d/s$h/shard-partition.plan"
    done
    gl="$gl, \"tests/test_wg$j.py\""
  done
  for s in 0 1 2; do
    resum "$d" "$s"; setf "$d" "$s" guard_files "[$gl]"
    setf "$d" "$s" collect_hash "\"$(LC_ALL=C sort "$d/s$s/shard-collect.nodes" | sha256sum | cut -d' ' -f1)\""
    setf "$d" "$s" partition_hash "\"$(LC_ALL=C sort "$d/s$s/shard-partition.plan" | sha256sum | cut -d' ' -f1)\""
  done
}
SHIM="$WORK/shim"; mkdir -p "$SHIM"
for t in awk grep sed; do
  printf '#!/bin/sh\necho %s >> "$SHIM_LOG"\nexec "%s" "$@"\n' "$t" "$(command -v "$t")" > "$SHIM/$t"; chmod +x "$SHIM/$t"
done
# count_procs DIR: awk+grep+sed processes one aggregation of DIR starts (its output is kept in $WORK/shim.out)
count_procs() {
  : > "$WORK/shim.log"
  SHIM_LOG="$WORK/shim.log" PATH="$SHIM:$PATH" "$CI" attest-merge --head "$HEADSHA" "$1/s0/shard-result.json" "$1/s1/shard-result.json" "$1/s2/shard-result.json" > "$WORK/shim.out" 2>&1
  grep -c . "$WORK/shim.log"
}
d="$(copy_base)"; np_small="$(count_procs "$d")"
grep -q 'attestation: passed @' "$WORK/shim.out" && [ "$np_small" -gt 0 ] && ok "process count: the 4-file fixture attests under the counting shims ($np_small awk/grep/sed processes)" || bad "process count (small): $(head -3 "$WORK/shim.out")"
d="$(copy_base)"; widen "$d" 40; np_wide="$(count_procs "$d")"
grep -q 'attestation: passed @' "$WORK/shim.out" && ok "wide set: 84 files, 41 guard files -> attested" || bad "wide set: $(head -3 "$WORK/shim.out")"
[ "$np_wide" = "$np_small" ] && ok "process count: 84 files and 41 guard files start as many processes as 4 files and 1 guard ($np_wide)" \
  || bad "process count grows with the suite: $np_small processes for 4 files, $np_wide for 84 (a per-file or per-guard loop is back)"
d="$(copy_base)"; widen "$d" 40  # w7 and w10 both ran in shard 1; the plan now says shard 2 for both
for s in 0 1 2; do sed -i 's/^\(tests\/test_w7\.py\|tests\/test_w10\.py\)\t1$/\1\t2/' "$d/s$s/shard-partition.plan"; done
h="$(LC_ALL=C sort "$d/s0/shard-partition.plan" | sha256sum | cut -d' ' -f1)"; for s in 0 1 2; do setf "$d" "$s" partition_hash "\"$h\""; done
expect_mentions "two misassigned files: the first in C order is named, with both shards" D "does not assign to it: tests/test_w10.py (plan shard: 2, executed in shard 1)" merge "$d"
if merge "$d" | grep -q 'does not assign to it: tests/test_w7.py'; then bad "the second misassigned file was reported too (one refusal per shard)"; else ok "check D: only the first misassigned file of a shard is reported"; fi
d="$(copy_base)"; widen "$d" 40; sed -i '/^tests\/test_wg5\.py::/d' "$d/s2/shard-executed.nodes"; resum "$d" 2
expect_mentions "wide set: one of 41 guard files executed in no shard" F "guard file tests/test_wg5.py has no executed node in any shard" merge "$d"
d="$(copy_base)"; widen "$d" 40; printf 'tests/test_wg5.py::test_one\n' >> "$d/s0/shard-executed.nodes"; resum "$d" 0
expect_mentions "wide set: one of 41 guard files executed in shards 0 and 2" F "guard file tests/test_wg5.py executed in more than one shard (shards: 0 2)" merge "$d"

# ---- progress goes to stderr, never to stdout ---------------------------------------------------
d="$(copy_base)"
"$CI" attest-merge --head "$HEADSHA" "$d/s0/shard-result.json" "$d/s1/shard-result.json" "$d/s2/shard-result.json" > "$WORK/prog.out" 2> "$WORK/prog.err"
if head -1 "$WORK/prog.out" | grep -q '^portable-ci attestation: passed @' && ! grep -q 'progress' "$WORK/prog.out"; then ok "progress: stdout still starts with the attestation and carries no progress line"
else bad "progress leaked to stdout: $(head -2 "$WORK/prog.out")"; fi
if grep -q '^portable-ci attest-merge: progress: check D: ' "$WORK/prog.err" && grep -q '^portable-ci attest-merge: progress: check F: ' "$WORK/prog.err"; then ok "progress: stderr names the partition (D) and guard (F) passes as they start"
else bad "no progress line on stderr: $(cat "$WORK/prog.err")"; fi

# ---- CLI surface ------------------------------------------------------------
cd "$REPO" || exit 1
for bad_arg in "3/3" "x/3" "1" "0/0" "1/"; do
  if "$CI" run --shard "$bad_arg" --list >/dev/null 2>&1; then bad "--shard $bad_arg should be refused"; else ok "--shard $bad_arg refused"; fi
done
"$CI" run --shard 0/3 --since HEAD >/dev/null 2>&1; [ $? -eq 2 ] && ok "--shard with --since refused (exit 2)" || bad "--shard --since"
out="$("$CI" run --shard 0/3 --list 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ! printf '%s' "$out" | grep -q 'shard-result' && ok "--shard --list plans without running or writing a result" || bad "--list: $out"
# an unsharded run is untouched: no shard file, no shard suffix
rm -rf .portable-ci; out="$("$CI" run 2>&1)"
if [ ! -e .portable-ci/shard-result.json ] && ! printf '%s' "$out" | grep -q 'shard'; then ok "unsharded run: no shard output at all"; else bad "unsharded run leaked shard output: $out"; fi

echo
printf 'shard tests: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
