#!/usr/bin/env bash
# Plant a fault in the aggregator for each identity check A..I (the check can no
# longer fail) and prove test/shard-tests.sh goes red on that check's own tests.
# A check whose removal leaves its tests green is not tested (positive-control rule).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
rc=0
for c in A B C D E F G H I; do
  mut="$W/ci-$c"
  # The fault: _ag_fail (and _ag_incomplete's G) silently drop failures of check $c.
  sed "s/^_ag_fail() { AG_FAILS+=(\"\$1|\$2\"); }/_ag_fail() { [ \"\$1\" = $c ] \&\& return 0; AG_FAILS+=(\"\$1|\$2\"); }/" "$ROOT/bin/ci" > "$mut"
  if cmp -s "$mut" "$ROOT/bin/ci"; then echo "MUTATION NOT APPLIED for $c"; rc=1; continue; fi
  chmod +x "$mut"
  out="$(SHARD_TEST_CI="$mut" "$ROOT/test/shard-tests.sh" 2>&1)"
  red="$(printf '%s\n' "$out" | grep -c "^  FAIL check $c:" || true)"
  other="$(printf '%s\n' "$out" | grep "^  FAIL check [A-I]:" | grep -vc "^  FAIL check $c:" || true)"
  if [ "$red" -gt 0 ]; then echo "check $c: fault planted -> $red of its test(s) went red (other checks' tests red: $other)"
  else echo "check $c: fault planted but NO test of check $c went red -> the check is untested"; rc=1; fi
done

# Diff-print mutant: a [B] refusal that no longer names the differing fingerprint line must turn red.
mut="$W/ci-fpdiff"
# shellcheck disable=SC2016  # the single quotes are deliberate: this is a literal sed pattern, not an expansion
sed 's/\$(_fp_diff "\${ok\[0\]}" "\${ok\[i\]}")//' "$ROOT/bin/ci" > "$mut"
if cmp -s "$mut" "$ROOT/bin/ci"; then echo "MUTATION NOT APPLIED for fp-diff"; rc=1
else
  chmod +x "$mut"
  out="$(SHARD_TEST_CI="$mut" "$ROOT/test/shard-tests.sh" 2>&1)"
  red="$(printf '%s\n' "$out" | grep -c "^  FAIL check B: .*\(differing fingerprint line\|stored fingerprint texts\|text is absent\)" || true)"
  if [ "$red" -gt 0 ]; then echo "fp-diff: print dropped -> $red of its test(s) went red"
  else echo "fp-diff: print dropped but NO test went red -> the diff print is untested"; rc=1; fi
fi

# Mutants for test/affected-tests.sh (partial-never-a-verdict, strict head binding). Each is a loosening that a
# careless edit could make; the matching tests must go red. Patterns are literal sed text.
# shellcheck disable=SC2016  # single quotes are deliberate: the patterns contain literal $ and ${...}
mutate_affected() { # name, sed-expression
  local name="$1" expr="$2" m="$W/ci-aff-$1" red
  sed "$expr" "$ROOT/bin/ci" > "$m"
  if cmp -s "$m" "$ROOT/bin/ci"; then echo "MUTATION NOT APPLIED for $name"; rc=1; return; fi
  chmod +x "$m"
  red="$(AFFECTED_TEST_CI="$m" "$ROOT/test/affected-tests.sh" 2>&1 | grep -c '^  FAIL' || true)"
  if [ "$red" -gt 0 ]; then echo "$name: fault planted -> $red affected/head-binding test(s) went red"
  else echo "$name: fault planted but NO affected/head-binding test went red -> untested"; rc=1; fi
}
# partial line takes the attestation prefix
mutate_affected partial-prefix 's/printf .%sportable-ci partial-run: partial/printf '"'"'%sportable-ci attestation: partial/'
# attest-merge stops refusing partial results
mutate_affected partial-grep 's/^\( *\)if grep -q .^  "\\(affected.*2>\/dev\/null; then$/\1if false; then/'
# attest-merge compares a 12-char prefix instead of the full head
mutate_affected prefix-agg 's/\[ "\${head\[i\]}" = "\$want_head" \] ||/[ "${head[i]:0:12}" = "${want_head:0:12}" ] ||/'
# run --shard --head compares a 12-char prefix
mutate_affected prefix-run 's/if \[ "\$_hb_now" != "\$HEAD_BIND" \]; then/if [ "${_hb_now:0:12}" != "${HEAD_BIND:0:12}" ]; then/'
# a hook declared after a step is accepted again
mutate_affected late-hook 's/if \[ "\$STEPS_DISPATCHED" -eq 1 \]; then/if false; then/'

# shard write refusal swallowed again (`|| true`): the head-moved shard must go red
mutate_affected shard-write-swallowed 's/^if \[ -n "\$SHARD_COUNT" \] && ! write_shard_result; then FAIL=1; finalize_verdict; fi$/if false; then FAIL=1; finalize_verdict; fi/'

# Mutants for test/lane-tests.sh (lane labelling, selection, the verdict=pass conditions, the env). Each is a loosening.
# shellcheck disable=SC2016  # single quotes are deliberate: the patterns contain literal $ and ${...}
mutate_lane() { # name, sed-expression
  local name="$1" expr="$2" m="$W/ci-lane-$1" red
  sed "$expr" "$ROOT/bin/ci" > "$m"
  if cmp -s "$m" "$ROOT/bin/ci"; then echo "MUTATION NOT APPLIED for $name"; rc=1; return; fi
  chmod +x "$m"
  red="$(LANE_TEST_CI="$m" "$ROOT/test/lane-tests.sh" 2>&1 | grep -c '^  FAIL' || true)"
  if [ "$red" -gt 0 ]; then echo "$name: fault planted -> $red lane test(s) went red"
  else echo "$name: fault planted but NO lane test went red -> untested"; rc=1; fi
}
# a fast pass is labelled `passed` again
mutate_lane fast-word 's/\[ "\$LANE" = "fast" \] \&\& { VERDICT="passed-fast"; return 0; }/[ "$LANE" = "never" ] \&\& { VERDICT="passed-fast"; return 0; }/'
# a fast run with no recorded selection (or an empty one) no longer fails
mutate_lane selection-not-failed 's/LANE_SELECTION="n\/a"; FAIL=1/LANE_SELECTION="n\/a"/'
# a dirty tree still prints verdict=pass
mutate_lane dirty-pass 's/vd=fail; printf .portable-ci: LANE-VERDICT verdict=fail: the working tree/vd=pass; printf '"'"'portable-ci: LANE-VERDICT verdict=fail: the working tree/'
# base need not be an ancestor of head
mutate_lane ancestry-skipped 's/if ! git merge-base --is-ancestor "\$bs" "\$hd" 2>\/dev\/null; then/if false; then/'
# an ambient CI_LANE reaches the steps again
mutate_lane env-not-erased 's/^unset CI_LANE CI_LANE_BASE$/true/'
# the local stale origin/main ref is read again
mutate_lane stale-local-base 's/^  case "\$b" in \*\[!0-9a-f\]\*|.., b="" ;; esac$/  [ -n "$b" ] || b="$(git rev-parse --verify -q refs\/remotes\/origin\/main 2>\/dev\/null || true)"\n&/'

# Per-condition mode (`shard-mutation.sh sites`): silence ONE _ag_fail/_ag_incomplete call site at a time and
# report the sites whose removal leaves every test green. Those are either redundant by design (another
# condition catches the same attack: say which) or untested. Slow (one test run per site), 4 in parallel.
if [ "${1:-}" = sites ]; then
  if [ $# -gt 1 ]; then shift; printf '%s\n' "$@" > "$W/sites"   # only these line numbers
  else grep -n '_ag_fail [A-I] \|_ag_incomplete "' "$ROOT/bin/ci" | grep -v '^[0-9]*:_ag_\(fail\|incomplete\)()' | cut -d: -f1 > "$W/sites"; fi
  run_site() {
    local ln="$1" m="$W/site-$1"
    sed "${ln}s/_ag_fail /_ag_nofail /; ${ln}s/_ag_incomplete /_ag_nofail /; s/^_ag_fail() {/_ag_nofail() { :; }\n_ag_fail() {/" "$ROOT/bin/ci" > "$m"; chmod +x "$m"
    if SHARD_TEST_CI="$m" "$ROOT/test/shard-tests.sh" >/dev/null 2>&1; then echo "GREEN-WHEN-SILENCED line $ln: $(sed -n "${ln}p" "$ROOT/bin/ci" | sed 's/^ *//' | cut -c1-110)"; fi
  }
  export -f run_site; export W ROOT
  xargs -P 4 -I{} bash -c 'run_site {}' < "$W/sites" | sort -t' ' -k3 -n
fi
exit $rc
