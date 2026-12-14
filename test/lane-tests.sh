#!/usr/bin/env bash
# Tests for `ci run --lane fast|full`, passed-fast and the LANE-VERDICT machine line.
# Each refusal has a positive control (the same reader/run accepts the legitimate case).
# LANE_TEST_CI=<path> runs the suite against another build (test/shard-mutation.sh plants faults this way).
# shellcheck disable=SC2015  # ok() and bad() always return 0, so `cond && ok || bad` is a real if-else here
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI="${LANE_TEST_CI:-$ROOT/bin/ci}"
PASS=0; FAIL=0
NO_COLOR=1; export NO_COLOR
ok()  { printf '  ok   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL+1)); }
unset CI_LANE CI_LANE_BASE PORTABLE_CI_LANE

CASES=()
fresh() {
  local d; d="$(mktemp -d)"; CASES+=("$d" "$d.runs"); cd "$d" || exit 1
  PORTABLE_CI_RUNS_DIR="$d.runs"; export PORTABLE_CI_RUNS_DIR
}
cleanup() { local d; for d in "${CASES[@]:-}"; do [ -n "$d" ] && rm -rf "$d"; done; }
trap cleanup EXIT
gitcommit() { git -c user.email=t@t -c user.name=t commit -q "$@"; }
# a repo whose only untracked file (.localci) is excluded, so a clean tree is clean
recrepo() { git init -q . && printf 'x\n' > f && git add -A && gitcommit -m init && printf '.localci\n' >> .git/info/exclude; }
newest_record() {
  local d f newest=""
  for d in "$PORTABLE_CI_RUNS_DIR"/*/"$(git rev-parse HEAD)"; do
    [ -d "$d" ] || continue
    for f in "$d"/*.json; do [ -f "$f" ] && newest="$f"; done
  done
  [ -z "$newest" ] || printf '%s\n' "$newest"
}
RX="$ROOT/contract/attestation.regex"
att_line() { printf '%s\n' "$1" | grep '^portable-ci attestation:' | head -1; }
rx_match() { printf '%s\n' "$1" | LC_ALL=C grep -Eq -f "$RX"; }
RXL="$ROOT/contract/lane-verdict.regex"; RXF="$ROOT/contract/fast-attestation.regex"
lane_line() { printf '%s\n' "$1" | grep '^LANE-VERDICT ' | head -1; }
rxl() { printf '%s\n' "$1" | LC_ALL=C grep -Eq -f "$RXL"; }
Z40=0000000000000000000000000000000000000000
# the step records its selection (unsorted, with a duplicate) only in the fast lane
SEL_CFG='step "t" bash -c '"'"'if [ "$PORTABLE_CI_LANE" = fast ]; then printf "tests/b.py\ntests/a.py\ntests/b.py\n" > "$CI_LANE_SELECTION_FILE"; fi'"'"
want_sel="$(printf 'tests/a.py\ntests/b.py\n' | sha256sum | cut -d' ' -f1)"

# L1. a full run (default lane): still `passed @`, line 1 matches attestation.regex, + one LANE-VERDICT line
fresh; recrepo; printf '%s\n' "$SEL_CFG" > .localci
out="$("$CI" run 2>&1)"; rcl=$?; ll="$(lane_line "$out")"
if [ "$rcl" -eq 0 ] && att_line "$out" | grep -q '^portable-ci attestation: passed @ [0-9a-f]\{12\} · 1/1 checks$'; then ok "lane: default run is lane full, line 1 unchanged ('passed @ <sha> · 1/1 checks')"; else bad "default lane line 1: $(att_line "$out")"; fi
if [ "$(printf '%s\n' "$out" | grep -c '^LANE-VERDICT ')" -eq 1 ] && rxl "$ll" && printf '%s' "$ll" | grep -q " lane=full verdict=pass head=[0-9a-f]\{40\} base=$Z40 selection=n/a "; then ok "lane: a full run prints exactly one LANE-VERDICT line (lane=full, selection=n/a) matching contract/lane-verdict.regex"; else bad "full LANE-VERDICT: '$ll'"; fi
if ! printf '%s\n' "$out" | grep -v '^LANE-VERDICT ' | grep -qi 'lane'; then ok "lane: apart from the LANE-VERDICT line, a full run's output never mentions a lane"; else bad "full run output changed: $(printf '%s\n' "$out" | grep -i lane)"; fi
if rx_match "$(att_line "$out")"; then ok "lane: positive control — the full line matches attestation.regex"; else bad "lane control"; fi
if printf '%s' "$ll" | grep -q " head=$(git rev-parse HEAD) "; then ok "lane: LANE-VERDICT head is the commit tested"; else bad "lane head: $ll"; fi
out="$("$CI" run --lane full 2>&1)"; if att_line "$out" | grep -q '^portable-ci attestation: passed @ ' && lane_line "$out" | grep -q ' lane=full '; then ok "lane: --lane full == the default"; else bad "--lane full: $out"; fi

# L2. a fast run: passed-fast, never `passed @`, ends with the NOT-a-full-suite marker, lane=fast + selection hash
out="$("$CI" run --lane fast 2>&1)"; rcl=$?; al="$(att_line "$out")"; ll="$(lane_line "$out")"
if [ "$rcl" -eq 0 ] && printf '%s' "$al" | grep -q '^portable-ci attestation: passed-fast @ [0-9a-f]\{12\} · 1/1 checks · lane fast · NOT a full-suite verdict$'; then ok "lane: a fast run prints passed-fast and ends '· lane fast · NOT a full-suite verdict'"; else bad "fast line: '$al'"; fi
if ! printf '%s\n' "$out" | grep -q 'passed @ ' && ! printf '%s\n' "$out" | grep -q '^portable-ci: passed'; then ok "lane: a fast run NEVER prints 'passed @' and no line starts 'portable-ci: passed'"; else bad "fast run printed a passed line: $out"; fi
if rxl "$ll" && printf '%s' "$ll" | grep -q " lane=fast verdict=pass .* selection=$want_sel "; then ok "lane: fast LANE-VERDICT carries the sha256 of the SORTED, de-duplicated selection (and matches the regex)"; else bad "fast LANE-VERDICT: '$ll' want selection $want_sel"; fi
if printf '%s\n' "$al" | LC_ALL=C grep -Eq -f "$RXF" && ! rx_match "$al"; then ok "lane: the fast line matches fast-attestation.regex and can NEVER match attestation.regex"; else bad "fast regexes: $al"; fi
if printf '%s\n' "$al · x" | LC_ALL=C grep -Eq -f "$RXF"; then bad "fast regex accepts a suffix"; else ok "lane: fast-attestation.regex rejects an injected suffix"; fi
rec="$(newest_record)"
if grep -q '^  "verdict": "passed-fast"' "$rec" && grep -q '^  "lane": "fast"' "$rec" && grep -q "^  \"selection\": \"$want_sel\"" "$rec"; then ok "lane: the run record names verdict passed-fast, lane fast and the selection"; else bad "fast record: $(head -12 "$rec")"; fi

# L2b. the LANE-VERDICT regex: malformed lines and the lane/selection coupling
for badl in "${ll/ lane=fast / lane=slow }" "${ll/ v=1 / v=2 }" "${ll/ platform=linux/ platform=mac}" "${ll} extra" "${ll}x"; do
  if rxl "$badl"; then bad "lane regex accepted: $badl"; else ok "lane: lane-verdict.regex rejects a malformed line"; fi
done
hex64="$(printf '%064d' 0)"
cpl() { printf 'LANE-VERDICT v=1 lane=%s verdict=pass head=%s base=%s selection=%s platform=linux runner=portable-ci@abcdef0\n' "$1" "$(printf '%040d' 1)" "$Z40" "$2"; }
if rxl "$(cpl full n/a)" && rxl "$(cpl fast "$hex64")"; then ok "lane: positive controls — full+n/a and fast+hash both match lane-verdict.regex"; else bad "coupling positive controls"; fi
if rxl "$(cpl full "$hex64")"; then bad "regex accepts lane=full with a selection hash"; else ok "lane: lane-verdict.regex rejects lane=full with a selection hash"; fi
if rxl "$(cpl fast n/a)"; then bad "regex accepts lane=fast with selection=n/a"; else ok "lane: lane-verdict.regex rejects lane=fast with selection=n/a"; fi

# L3. empty / missing selection FAILS; a failing fast run prints FAILED
printf 'step "t" true\n' > .localci
out="$("$CI" run --lane fast 2>&1)"; rcl=$?
if [ "$rcl" -ne 0 ] && att_line "$out" | grep -q '^portable-ci attestation: FAILED @ ' && lane_line "$out" | grep -q ' lane=fast verdict=fail ' && printf '%s' "$out" | grep -q 'lane fast REFUSED'; then ok "lane: a fast run with no recorded selection is FAILED (verdict=fail)"; else bad "no-selection fast run (rc=$rcl): $out"; fi
printf 'step "t" bash -c %s\n' "': > \"\$CI_LANE_SELECTION_FILE\"'" > .localci
out="$("$CI" run --lane fast 2>&1)"; rcl=$?
if [ "$rcl" -ne 0 ] && att_line "$out" | grep -q '^portable-ci attestation: FAILED @ ' && printf '%s' "$out" | grep -q 'selection is EMPTY' && ! printf '%s\n' "$out" | grep -q 'passed-fast'; then ok "lane: an EMPTY fast selection is FAILED, never passed-fast"; else bad "empty selection (rc=$rcl): $out"; fi
printf 'step "t" bash -c %s\n' "'printf \"\\n  \\n\" > \"\$CI_LANE_SELECTION_FILE\"'" > .localci
out="$("$CI" run --lane fast 2>&1)"; rcl=$?
if [ "$rcl" -ne 0 ] && printf '%s' "$out" | grep -q 'selection is EMPTY'; then ok "lane: a selection of only blank lines is empty too"; else bad "blank selection (rc=$rcl): $out"; fi
printf 'step "t" false\n' > .localci
out="$("$CI" run --lane fast 2>&1)"; rcl=$?
if [ "$rcl" -ne 0 ] && att_line "$out" | grep -q '^portable-ci attestation: FAILED @ ' && lane_line "$out" | grep -q ' verdict=fail '; then ok "lane: a failing fast run prints FAILED and verdict=fail"; else bad "failing fast: $out"; fi

# L4. a fast result is no prior result: fast FAILED then a full pass is plain `passed`, not passed-on-rerun
printf 'step "t" true\n' > .localci
out="$("$CI" run 2>&1)"
if att_line "$out" | grep -q '^portable-ci attestation: passed @ ' && ! printf '%s' "$out" | grep -q 'passed-on-rerun'; then ok "lane: a fast-lane record is no prior result for a full run"; else bad "fast record laundering: $(att_line "$out")"; fi

# L5. refusals by name (exit 2); the lane comes ONLY from the flag
fresh; recrepo; printf '%s\n' "$SEL_CFG" > .localci
for combo in "--lane fast --shard 0/2" "--lane fast --publish-status" "--lane fast --rerun-of $(git rev-parse HEAD)" "--lane fast --affected HEAD" "--lane fast --since HEAD" "--lane bogus" "--lane-base abc" "--lane-base $(printf '%040d' 1)x"; do
  # shellcheck disable=SC2086
  out="$("$CI" run $combo 2>&1)"; rcl=$?
  if [ "$rcl" -eq 2 ] && ! printf '%s' "$out" | grep -q 'passed-fast'; then ok "lane: 'ci run $combo' is refused (exit 2)"; else bad "'$combo' (rc=$rcl): $out"; fi
done
out="$(CI_LANE=fast "$CI" run 2>&1)"; rcl=$?
if [ "$rcl" -eq 0 ] && att_line "$out" | grep -q '^portable-ci attestation: passed @ ' && lane_line "$out" | grep -q ' lane=full ' && ! printf '%s\n' "$out" | grep -q 'passed-fast'; then ok "lane: an ambient CI_LANE=fast is IGNORED (plain run stays full, prints 'passed @')"; else bad "ambient CI_LANE (rc=$rcl): $out"; fi
printf 'step "t" bash -c %s\n' "'echo \"seen CI_LANE=[\${CI_LANE-unset}] PORTABLE_CI_LANE=[\$PORTABLE_CI_LANE]\"'" > .localci
out="$(CI_LANE=fast "$CI" run 2>&1)"
if printf '%s' "$out" | grep -q 'seen CI_LANE=\[unset\] PORTABLE_CI_LANE=\[full\]'; then ok "lane: steps never see an ambient CI_LANE (erased); they get PORTABLE_CI_LANE"; else bad "step env: $out"; fi
out="$(CI_LANE=fast "$CI" run --shard 0/2 2>&1)"; rcl=$?
if [ "$rcl" -ne 2 ] && ! printf '%s' "$out" | grep -q 'lane fast refused'; then ok "lane: CI_LANE=fast with --shard is simply ignored (shard stays lane full)"; else bad "CI_LANE shard (rc=$rcl)"; fi
printf '%s\n' "$SEL_CFG" > .localci
# a shard run is always lane full: its result says so, and it prints no LANE-VERDICT (it is 1/K)
out="$("$CI" run --shard 0/1 2>&1)"
if ! printf '%s\n' "$out" | grep -q '^LANE-VERDICT '; then ok "lane: a shard run prints no LANE-VERDICT line (1/K is not a lane verdict)"; else bad "shard LANE-VERDICT"; fi
if [ -f .portable-ci/shard-result.json ] && grep -q '^  "lane": "full",' .portable-ci/shard-result.json && grep -q '^  "selection": "n/a",' .portable-ci/shard-result.json && grep -q '^  "schema": 2,' .portable-ci/shard-result.json \
   && grep -q '^  "platform": "\(linux\|windows\)",' .portable-ci/shard-result.json && grep -q '^  "runner": "[0-9a-f]\{12\}",' .portable-ci/shard-result.json; then ok "lane: a shard result is schema 2, lane full, selection n/a, and records platform + runner"; else bad "shard result lane fields"; fi
rm -rf .portable-ci
# a scoped (--since) run is a subset: no LANE-VERDICT
printf 'x2\n' > f && git add -A && gitcommit -m two
out="$("$CI" run --since HEAD~1 2>&1)"
if ! printf '%s\n' "$out" | grep -q '^LANE-VERDICT '; then ok "lane: a --since (scoped) run prints no LANE-VERDICT"; else bad "scoped LANE-VERDICT"; fi

# L6. verdict=pass needs a clean tree and base an ancestor of head; base never comes from a stale local ref
printf 'step "t" true\n' > .localci
H2="$(git rev-parse HEAD)"; H1="$(git rev-parse HEAD~1)"
out="$("$CI" run --lane-base "$H1" 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q " verdict=pass head=$H2 base=$H1 " && rxl "$ll"; then ok "lane: positive control — clean tree, base an ancestor of head -> verdict=pass, base printed"; else bad "ancestor base: $ll"; fi
SIDE="$(git -c user.email=t@t -c user.name=t commit-tree -p "$H1" -m side "$H1^{tree}")"
out="$("$CI" run --lane-base "$SIDE" 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q ' verdict=fail ' && printf '%s' "$out" | grep -q 'not an ancestor of head' && att_line "$out" | grep -q '^portable-ci attestation: passed @ '; then ok "lane: a base that is NOT an ancestor of head -> verdict=fail"; else bad "non-ancestor base: $out"; fi
out="$("$CI" run --lane-base "$(printf '%040d' 7)" 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q ' verdict=fail '; then ok "lane: a base unknown to this checkout -> verdict=fail"; else bad "unknown base: $ll"; fi
printf 'dirty\n' > untracked.txt
out="$("$CI" run 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q ' verdict=fail ' && printf '%s' "$out" | grep -q 'working tree is not clean'; then ok "lane: a dirty tree -> verdict=fail"; else bad "dirty tree: $out"; fi
rm -f untracked.txt
printf 'step "t" bash -c %s\n' "'echo changed >> f'" > .localci
out="$("$CI" run 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q ' verdict=fail '; then ok "lane: a step that dirties the tracked tree -> verdict=fail"; else bad "step-dirtied tree: $ll"; fi
git checkout -q -- f; printf 'step "t" true\n' > .localci
# a stale local origin/main ref is NOT read: no remote, but a local refs/remotes/origin/main -> base stays zeros
git update-ref refs/remotes/origin/main "$H1"
out="$("$CI" run 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q " base=$Z40 " && ! printf '%s' "$ll" | grep -q "$H1"; then ok "lane: base ignores a stale local refs/remotes/origin/main (no remote -> 40 zeros)"; else bad "stale local ref used: $ll"; fi
# the real remote tip IS read
RB="$PWD.remote.git"; CASES+=("$RB"); git init -q --bare "$RB"; git remote add origin "$RB"; git push -q origin "$H1:refs/heads/main"
out="$("$CI" run 2>&1)"; ll="$(lane_line "$out")"
if printf '%s' "$ll" | grep -q " verdict=pass head=$H2 base=$H1 "; then ok "lane: base is the REMOTE main tip (git ls-remote) when there is one"; else bad "remote base: $ll"; fi

printf 'lane tests: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
