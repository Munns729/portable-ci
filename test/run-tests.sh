#!/usr/bin/env bash
# Self-test for portable-ci. Each case runs in its own throwaway directory so
# there is no cross-test state (git repos, installed hooks, config files).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI="$ROOT/bin/ci"
PASS=0
FAIL=0
NO_COLOR=1; export NO_COLOR
# Run records go to a throwaway dir, never the developer's real ~/.portable-ci.
PORTABLE_CI_RUNS_DIR="$(mktemp -d)"; export PORTABLE_CI_RUNS_DIR

ok()  { printf '  ok   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL+1)); }

# fresh <name> — make and cd into a clean dir for the next case.
fresh() {
  local d; d="$(mktemp -d)"; CASES+=("$d" "$d.runs"); cd "$d" || exit 1
  # Per-case runs dir: two cases can create byte-identical commits (same second),
  # and must not see each other's records.
  PORTABLE_CI_RUNS_DIR="$d.runs"; export PORTABLE_CI_RUNS_DIR
}
CASES=()
cleanup() { local d; for d in "${CASES[@]:-}"; do [ -n "$d" ] && rm -rf "$d"; done; }
trap 'cleanup; rm -rf "$PORTABLE_CI_RUNS_DIR"' EXIT
gitcommit() { git -c user.email=t@t -c user.name=t commit -q "$@"; }

# 1. --version
fresh
if "$CI" --version | grep -q "portable-ci"; then ok "--version prints name"; else bad "--version"; fi

# 2. passing config exits 0
fresh
printf 'step "true-check" true\n' > .localci
if "$CI" run >/dev/null 2>&1; then ok "passing config -> exit 0"; else bad "passing config exit code"; fi

# 3. failing config exits non-zero
fresh
printf 'step "false-check" false\n' > .localci
if "$CI" run >/dev/null 2>&1; then bad "failing config should be non-zero"; else ok "failing config -> non-zero"; fi

# 4. mixed: one pass, one fail -> non-zero and both reported
fresh
printf 'step "a" true\nstep "b" false\n' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "a" && printf '%s' "$out" | grep -q "b"; then
  ok "mixed run reports both and fails"
else bad "mixed run (rc=$rc)"; fi

# 5. no config, nothing detected -> exit 2
fresh
"$CI" run >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "empty project -> exit 2"; else bad "empty project (rc=$rc)"; fi

# 6. doctor flags a missing tool
fresh
printf 'step "ghost" definitely-not-a-real-binary-xyz\n' > .localci
if "$CI" doctor >/dev/null 2>&1; then bad "doctor should fail on missing tool"; else ok "doctor -> non-zero on missing tool"; fi

# 7. doctor passes when tool present
fresh
printf 'step "real" true\n' > .localci
if "$CI" doctor >/dev/null 2>&1; then ok "doctor -> 0 when present"; else bad "doctor false-negative"; fi

# 8. install-hook writes an executable pre-push hook
fresh
git init -q .
if "$CI" install-hook pre-push >/dev/null 2>&1 && [ -x .git/hooks/pre-push ]; then
  ok "install-hook writes executable pre-push"
else bad "install-hook"; fi

# 9. install-hook refuses to clobber an unmanaged hook
fresh
git init -q .
printf '#!/bin/sh\necho mine\n' > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
if "$CI" install-hook pre-commit >/dev/null 2>&1; then bad "should refuse unmanaged hook"; else ok "refuses to clobber unmanaged hook"; fi

# 10. --since exports CI_CHANGED_FILES
fresh
git init -q .
printf 'step "x" true\n' > .localci
git add -A && gitcommit -m init
echo "new" > newfile.txt && git add -A && gitcommit -m second
printf 'step "changed" bash -c %s\n' "'printf \"%s\" \"\$CI_CHANGED_FILES\" | grep -q newfile.txt'" > .localci
if "$CI" run --since HEAD~1 >/dev/null 2>&1; then ok "--since exports CI_CHANGED_FILES"; else bad "--since scoping"; fi

# 11. resolve-repo honours PORTABLE_CI_REPO
fresh
if [ "$(PORTABLE_CI_REPO=me/proj "$CI" resolve-repo)" = "me/proj" ]; then
  ok "resolve-repo honours PORTABLE_CI_REPO"; else bad "PORTABLE_CI_REPO override"; fi

# 12. resolve-repo honours --repo flag (over env)
fresh
if [ "$(PORTABLE_CI_REPO=env/one "$CI" resolve-repo --repo flag/two)" = "flag/two" ]; then
  ok "resolve-repo --repo overrides env"; else bad "--repo flag override"; fi

# 13. resolve-repo parses a github.com https remote
fresh
git init -q .
git remote add origin https://github.com/acme/widgets.git
if [ "$("$CI" resolve-repo)" = "acme/widgets" ]; then ok "parses https github remote"; else bad "https remote parse"; fi

# 14. resolve-repo parses a github.com ssh remote
fresh
git init -q .
git remote add origin git@github.com:acme/gadgets.git
if [ "$("$CI" resolve-repo)" = "acme/gadgets" ]; then ok "parses ssh github remote"; else bad "ssh remote parse"; fi

# 15. non-github remote yields nothing without an override (the gap this closes)
fresh
git init -q .
git remote add origin http://local_proxy@127.0.0.1:41729/git/acme/thing
if [ -z "$("$CI" resolve-repo)" ]; then ok "non-github remote -> empty (needs override)"; else bad "non-github should be empty"; fi

# 16. ...but the override wins over a non-github remote
fresh
git init -q .
git remote add origin http://local_proxy@127.0.0.1:41729/git/acme/thing
if [ "$(PORTABLE_CI_REPO=acme/thing "$CI" resolve-repo)" = "acme/thing" ]; then
  ok "override wins over non-github remote"; else bad "override over proxied remote"; fi

# 17. init writes a runnable .localci and won't clobber an existing one
fresh
"$CI" init >/dev/null 2>&1
if [ -f .localci ] && "$CI" init >/dev/null 2>&1; then
  bad "init should refuse to clobber an existing .localci"
elif [ -f .localci ]; then
  ok "init writes .localci and refuses to clobber it"
else bad "init did not write .localci"; fi

# 18. init detects Node scripts and fills them in
fresh
printf '{"scripts":{"lint":"eslint","test":"jest"}}\n' > package.json
"$CI" init >/dev/null 2>&1
if grep -q 'npm run lint' .localci && grep -q 'npm run test' .localci; then
  ok "init detects and writes Node scripts"; else bad "init Node detection"; fi

# 19. init's generated config is loadable and runs
fresh
printf '{"scripts":{"test":"true"}}\n' > package.json
"$CI" init >/dev/null 2>&1
# swap the detected command for a no-op so the run doesn't depend on npm
printf 'step "ok" true\n' > .localci
if "$CI" run >/dev/null 2>&1; then ok "config produced by init is runnable"; else bad "init config run"; fi

# 20. resolve-context defaults to a distinct local-backup context.
# Force a non-Actions env: this suite itself runs inside GitHub Actions, where
# the (correct) default is plain `portable-ci` — see the next case.
fresh
if [ "$(env -u GITHUB_ACTIONS -u PORTABLE_CI_CONTEXT "$CI" resolve-context)" = "portable-ci/local" ]; then
  ok "local runs default to portable-ci/local context"; else bad "local context default"; fi

# 21. resolve-context yields plain portable-ci inside GitHub Actions (hosted)
fresh
if [ "$(GITHUB_ACTIONS=true "$CI" resolve-context)" = "portable-ci" ]; then
  ok "Actions runs default to portable-ci context"; else bad "Actions context default"; fi

# 22. an explicit --context always wins
fresh
if [ "$("$CI" resolve-context --context my-ctx)" = "my-ctx" ]; then
  ok "resolve-context honours explicit --context"; else bad "explicit context override"; fi

# 23. status errors cleanly with no token (no network attempted)
fresh
git init -q .
out="$(env -u GITHUB_TOKEN -u GH_TOKEN "$CI" status 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi "token"; then
  ok "status without a token fails cleanly"; else bad "status no-token (rc=$rc)"; fi

# 24. status errors cleanly when the repo can't be resolved
fresh
git init -q .
out="$(GITHUB_TOKEN=x "$CI" status 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi "owner/repo"; then
  ok "status with unresolvable repo fails cleanly"; else bad "status no-repo (rc=$rc)"; fi

# 25. an advisory step that fails does NOT gate the run (exit 0)
fresh
printf 'step "hard" true\nstep_soft "soft" false\n' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qi "advisory"; then
  ok "advisory step failure does not gate the run"; else bad "advisory non-gating (rc=$rc)"; fi

# 26. a hard step still fails even when an advisory step is present
fresh
printf 'step "hard" false\nstep_soft "soft" true\n' > .localci
"$CI" run >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then ok "hard failure still gates alongside advisory"; else bad "hard+advisory gating"; fi

# 27. doctor treats a missing advisory tool as optional (does not fail)
fresh
printf 'step_soft "opt" definitely-not-a-real-binary-xyz\n' > .localci
out="$("$CI" doctor 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qi "optional"; then
  ok "doctor: missing advisory tool is optional"; else bad "doctor advisory optional (rc=$rc)"; fi

# 28. explicit --config to a missing file errors (no silent autodetect fallback)
fresh
printf '{"scripts":{"test":"true"}}\n' > package.json   # would autodetect if we fell through
out="$("$CI" run --config no-such.localci 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -qi "not found"; then
  ok "explicit missing --config errors, no autodetect fallback"; else bad "config guard (rc=$rc)"; fi

# 29. a run prints a SHA-stamped attestation record
fresh
git init -q .
printf 'step "x" true\n' > .localci
git add -A && gitcommit -m init
sha="$(git rev-parse --short=12 HEAD)"
out="$("$CI" run 2>&1)"
if printf '%s' "$out" | grep -q "attestation:" && printf '%s' "$out" | grep -q "$sha"; then
  ok "run prints a SHA-stamped attestation"; else bad "attestation record"; fi

# 30. init nudges the user toward the pre-push hook (the pre-Actions path)
fresh
out="$("$CI" init 2>&1)"
if printf '%s' "$out" | grep -q "install-hook pre-push"; then
  ok "init nudges toward the pre-push hook"; else bad "init hook nudge"; fi

# 31. the installed pre-push hook runs .localci and frames itself as pre-Actions
fresh
git init -q .
"$CI" install-hook pre-push >/dev/null 2>&1
if grep -q "ci run" .git/hooks/pre-push && grep -qi "before push" .git/hooks/pre-push; then
  ok "pre-push hook runs .localci, framed as pre-Actions"; else bad "hook body framing"; fi

# 32. doctor warns on an interpreter split for a deps-sensitive tool (mypy)...
fresh
mkdir -p fakebin
printf '#!/nonexistent/python\n' > fakebin/mypy; chmod +x fakebin/mypy
printf 'step "types" mypy\n' > .localci
out="$(PATH="$PWD/fakebin:$PATH" "$CI" doctor 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "python -m mypy"; then
  ok "doctor warns on interpreter split (mypy), still exits 0"; else bad "doctor interpreter note (rc=$rc)"; fi

# 33. ...but not for a tool that doesn't need the project interpreter (ruff)
fresh
mkdir -p fakebin
printf '#!/nonexistent/python\n' > fakebin/ruff; chmod +x fakebin/ruff
printf 'step "lint" ruff\n' > .localci
out="$(PATH="$PWD/fakebin:$PATH" "$CI" doctor 2>&1)"
if printf '%s' "$out" | grep -q "python -m"; then
  bad "doctor should not warn for non-sensitive ruff"; else ok "doctor: no interpreter note for ruff"; fi

# 34. quota errors cleanly with no token (no network attempted)
fresh
git init -q .
out="$(env -u GITHUB_TOKEN -u GH_TOKEN "$CI" quota 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -qi "token"; then
  ok "quota without a token fails cleanly"; else bad "quota no-token (rc=$rc)"; fi

# 35. quota errors cleanly when the repo can't be resolved
fresh
git init -q .
out="$(GITHUB_TOKEN=x "$CI" quota 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -qi "owner/repo"; then
  ok "quota with unresolvable repo fails cleanly"; else bad "quota no-repo (rc=$rc)"; fi

# 36. quota reports availability (exit 0) via a stubbed billing response
fresh
mkdir -p fakebin
cat > fakebin/curl <<'STUB'
#!/usr/bin/env bash
url="${!#}"
case "$url" in
  */users/*/settings/billing/actions) printf '{"included_minutes":2000,"total_minutes_used":150}\n200' ;;
  *) printf '{}\n404' ;;
esac
STUB
chmod +x fakebin/curl
git init -q . && git remote add origin https://github.com/acme/widgets.git
out="$(PATH="$PWD/fakebin:$PATH" GITHUB_TOKEN=t "$CI" quota 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "1850 remaining"; then
  ok "quota reports remaining minutes (exit 0)"; else bad "quota available (rc=$rc): $out"; fi

# 37. quota reports exhaustion (exit 1) with a warning
fresh
mkdir -p fakebin
cat > fakebin/curl <<'STUB'
#!/usr/bin/env bash
url="${!#}"
case "$url" in
  */users/*/settings/billing/actions) printf '{"included_minutes":2000,"total_minutes_used":2000}\n200' ;;
  *) printf '{}\n404' ;;
esac
STUB
chmod +x fakebin/curl
git init -q . && git remote add origin https://github.com/acme/widgets.git
out="$(PATH="$PWD/fakebin:$PATH" GITHUB_TOKEN=t "$CI" quota 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qi "no Actions minutes left"; then
  ok "quota warns and exits 1 when exhausted"; else bad "quota exhausted (rc=$rc): $out"; fi

# 38. quota falls back to the org billing endpoint when the user endpoint 404s
fresh
mkdir -p fakebin
cat > fakebin/curl <<'STUB'
#!/usr/bin/env bash
url="${!#}"
case "$url" in
  */users/*/settings/billing/actions) printf '{}\n404' ;;
  */orgs/*/settings/billing/actions)  printf '{"included_minutes":3000,"total_minutes_used":500}\n200' ;;
  *) printf '{}\n404' ;;
esac
STUB
chmod +x fakebin/curl
git init -q . && git remote add origin https://github.com/acme/widgets.git
out="$(PATH="$PWD/fakebin:$PATH" GITHUB_TOKEN=t "$CI" quota 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "2500 remaining"; then
  ok "quota falls back to org billing endpoint"; else bad "quota org fallback (rc=$rc): $out"; fi

# 39. min_version: a satisfied requirement runs the config normally
fresh
printf 'min_version 0.0.1
step "echo" echo hi
' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "passed"; then
  ok "min_version: satisfied requirement runs"; else bad "min_version satisfied (rc=$rc): $out"; fi

# 40. min_version: an unmet requirement stops with exit 2 and names the fix.
# Exit 2 = "couldn't determine", not 1 = "your code failed" — the run produced
# no verdict at all.
fresh
printf 'min_version 9999.0.0
step "echo" echo hi
' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "requires portable-ci >= 9999.0.0" && printf '%s' "$out" | grep -q "install.sh"; then
  ok "min_version: unmet requirement stops with exit 2 and an actionable message"
else bad "min_version unmet (rc=$rc): $out"; fi

# 41. min_version: a MALFORMED requirement must FAIL, never silently pass. A
# config asking for `min_version latest` that quietly succeeded would assert a
# guarantee it never checked — this is the false-positive surface.
fresh
printf 'min_version latest
step "echo" echo hi
' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "needs X.Y.Z"; then
  ok "min_version: malformed requirement fails"; else bad "min_version malformed (rc=$rc): $out"; fi

# 42. min_version: a missing argument must fail too
fresh
printf 'min_version
step "echo" echo hi
' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "needs a version argument"; then
  ok "min_version: missing argument fails"; else bad "min_version missing arg (rc=$rc): $out"; fi

# 43. Version comparison is NUMERIC per field, not lexical. 0.3.0 < 0.10.0
# numerically (3 < 10) even though "0.3.0" > "0.10.0" lexically. An earlier
# implementation also split BOTH versions in one `set --` and read the
# right-hand fields from fixed positions, which shifts when the left side has
# fewer fields — `1` vs `2.0.0` compared the wrong operand, while `2` vs
# `1.0.0` returned the right answer for the wrong reason. A happy-path check
# would have missed both.
fresh
# The running version is 0.10.x, so a requirement of 0.9.99 is satisfied numerically; a lexical compare
# ("0.10.0" < "0.9.99") would stop the run with exit 2.
printf 'min_version 0.9.99
step "echo" echo hi
' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
  ok "min_version: 0.10.x satisfies 0.9.99 (numeric, not lexical)"
else bad "min_version numeric compare (rc=$rc): $out"; fi

# 44-47. The pre-push hook must sanitise git's hook environment and derive
# --since from the pushed range. A stub `ci` on PATH reports what it received.
_hookcase() { # <stdin-line> -> echoes the args the hook passed to `ci`
  printf '%s' "$1" | bash .git/hooks/pre-push 2>/dev/null | head -1
}
fresh
git init -q .
printf 'step "echo" echo hi
' > .localci
"$CI" install-hook pre-push >/dev/null 2>&1
mkdir -p stub
cat > stub/ci <<'STUB'
#!/usr/bin/env bash
echo "ARGS:$*"
echo "ENV:GIT_DIR=${GIT_DIR:-unset},GIT_INDEX_FILE=${GIT_INDEX_FILE:-unset}"
STUB
chmod +x stub/ci
PATH="$PWD/stub:$PATH"; export PATH
ZERO=0000000000000000000000000000000000000000

# 44. a normal push forwards the remote sha as --since
out="$(_hookcase 'refs/heads/main aaa111 refs/heads/main bbb222
')"
if [ "$out" = "ARGS:run --since bbb222" ]; then
  ok "pre-push hook derives --since from the pushed range"
else bad "pre-push --since: $out"; fi

# 45. a NEW branch has no remote baseline (all-zero remote sha) -> unscoped.
# Unscoped is the SAFE direction: it runs everything rather than silently
# checking a subset against a ref that does not exist.
out="$(_hookcase "refs/heads/new ccc333 refs/heads/new $ZERO
")"
if [ "$out" = "ARGS:run" ]; then
  ok "pre-push hook omits --since for a new branch"
else bad "pre-push new branch: $out"; fi

# 46. a DELETE-ONLY push lands no commits, so the checks are skipped entirely.
# This used to assert "ARGS:run": the deletion was skipped when deriving --since
# but the suite still ran, and ran UNSCOPED — a ref removal paid for everything.
out="$(_hookcase "(delete) $ZERO refs/heads/gone ddd444
")"
if [ -z "$out" ]; then
  ok "pre-push hook skips the checks for a delete-only push"
else bad "pre-push delete-only should not invoke ci: $out"; fi

# 46a. FALSE-POSITIVE CONTROL — a MIXED push (one deletion, one real update)
# must still run. Without this, an exemption that keys off "any deletion seen"
# would pass 46 while letting real commits through unchecked.
out="$(_hookcase "(delete) $ZERO refs/heads/gone ddd444
refs/heads/main aaa111 refs/heads/main bbb222
")"
if [ "$out" = "ARGS:run --since bbb222" ]; then
  ok "pre-push hook still runs (and scopes) a mixed delete+update push"
else bad "pre-push mixed push: $out"; fi

# 46b. FALSE-POSITIVE CONTROL — empty stdin means we observed NOTHING, not a
# delete-only push. It must run. This is the case that matters most: if the read
# loop ever breaks, the hook must fail towards running the checks, not towards
# silently exiting 0 on every push.
out="$(_hookcase "")"
if [ "$out" = "ARGS:run" ]; then
  ok "pre-push hook runs when stdin is empty (fails towards checking)"
else bad "pre-push empty stdin: $out"; fi

# 47. git's hook env must NOT reach the checks. Left set, a check's `git`
# subprocesses inherit a repo pointer: `git` then succeeds outside any repo
# (inverting any "not a git repo" assertion), and a test doing `git add`
# against its own temp repo writes to the REAL index instead.
out="$(printf 'refs/heads/main aaa111 refs/heads/main bbb222
'   | GIT_DIR=/fake GIT_INDEX_FILE=/fake/idx bash .git/hooks/pre-push 2>/dev/null | sed -n 2p)"
if [ "$out" = "ENV:GIT_DIR=unset,GIT_INDEX_FILE=unset" ]; then
  ok "pre-push hook unsets git's hook environment before running checks"
else bad "pre-push env sanitising: $out"; fi



# 48. step_timeout kills a hard step that overruns its cap -> fail, "timed out"
fresh
if command -v timeout >/dev/null 2>&1; then
  printf 'step_timeout 1\nstep "slow" sleep 5\n' > .localci
  out="$("$CI" run 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi "timed out"; then
    ok "step_timeout fails a slow hard step"; else bad "step_timeout hard (rc=$rc): $out"; fi
else
  ok "step_timeout hard (skipped: no timeout binary)"
fi

# 49. a slow ADVISORY step that times out is reported, never gates the run
fresh
if command -v timeout >/dev/null 2>&1; then
  printf 'step "fast" true\nstep_timeout 1\nstep_soft "slow" sleep 5\n' > .localci
  out="$("$CI" run 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qi "advisory"; then
    ok "step_timeout advisory times out without gating"; else bad "step_timeout soft (rc=$rc): $out"; fi
else
  ok "step_timeout advisory (skipped: no timeout binary)"
fi

# 50. a fast step under the cap still passes normally
fresh
printf 'step_timeout 30\nstep "fast" true\n' > .localci
if "$CI" run >/dev/null 2>&1; then ok "step_timeout leaves a fast step alone"; else bad "step_timeout fast pass"; fi

# 51. step_timeout rejects a non-numeric argument (exit 2, no verdict)
fresh
printf 'step_timeout abc\nstep "x" true\n' > .localci
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -qi "whole number"; then
  ok "step_timeout rejects a non-numeric argument"; else bad "step_timeout bad arg (rc=$rc): $out"; fi

# 52. --list shows configured steps WITHOUT executing them (no side effects)
fresh
printf 'step "make-file" touch SHOULD_NOT_EXIST\n' > .localci
out="$("$CI" run --list 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "make-file" && [ ! -e SHOULD_NOT_EXIST ]; then
  ok "--list shows steps without executing"; else bad "--list (rc=$rc): $out"; fi

# 53. --dry-run prints the plan without executing it
fresh
printf 'step "make-file" touch SHOULD_NOT_EXIST\n' > .localci
out="$("$CI" run --dry-run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qi "would run" && [ ! -e SHOULD_NOT_EXIST ]; then
  ok "--dry-run shows the plan without executing"; else bad "--dry-run (rc=$rc): $out"; fi

# 54. install-hook claude wires ci run into agent hooks (.claude/settings.json)
fresh
git init -q .
out="$("$CI" install-hook claude 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -f .claude/settings.json ] \
   && grep -q "PreToolUse" .claude/settings.json \
   && grep -q "Stop" .claude/settings.json \
   && grep -q "ci run" .claude/settings.json; then
  ok "install-hook claude writes agent hooks"; else bad "install-hook claude (rc=$rc): $out"; fi

# 55. install-hook claude is idempotent — no duplicate entries on re-run
fresh
git init -q .
"$CI" install-hook claude >/dev/null 2>&1
"$CI" install-hook claude >/dev/null 2>&1
n="$(grep -c "PreToolUse" .claude/settings.json 2>/dev/null || echo 0)"
if [ "$n" = "1" ]; then ok "install-hook claude is idempotent"; else bad "install-hook claude idempotency (n=$n)"; fi

# 56. install-hook claude merges into an EXISTING settings file, preserving it
fresh
git init -q .
mkdir -p .claude
printf '{"model":"opus","hooks":{"PreToolUse":[]}}\n' > .claude/settings.json
"$CI" install-hook claude >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && grep -q '"model"' .claude/settings.json && grep -q "ci run" .claude/settings.json; then
  ok "install-hook claude merges without clobbering existing settings"; else bad "install-hook claude merge (rc=$rc)"; fi

# 57. install-hook rejects an unknown hook kind (exit 2)
fresh
git init -q .
"$CI" install-hook bogus >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "install-hook rejects an unknown kind"; else bad "install-hook unknown (rc=$rc)"; fi

# 58. the generated PreToolUse hook must exit 2 (not 1) when ci run fails —
# Claude Code only BLOCKS a tool call on exit 2; exit 1 is a non-blocking error,
# so a plain `ci run` would let the commit through. Run the installed command
# with a failing `ci` on PATH and assert it exits 2.
fresh
git init -q .
mkdir -p stub; printf '#!/bin/sh\nexit 1\n' > stub/ci; chmod +x stub/ci
"$CI" install-hook claude >/dev/null 2>&1
if command -v jq >/dev/null 2>&1; then
  cmd="$(jq -r '.hooks.PreToolUse[0].hooks[0].command' .claude/settings.json)"
  PATH="$PWD/stub:$PATH" bash -c "$cmd" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 2 ]; then ok "PreToolUse hook blocks (exit 2) when ci run fails"; else bad "PreToolUse block (rc=$rc)"; fi
else ok "PreToolUse block (skipped: no jq)"; fi

# 59. the Stop hook exits 2 when the worktree is dirty and ci run fails
fresh
git init -q .
printf 'dirty\n' > afile   # untracked -> porcelain non-empty
mkdir -p stub; printf '#!/bin/sh\nexit 1\n' > stub/ci; chmod +x stub/ci
"$CI" install-hook claude >/dev/null 2>&1
if command -v jq >/dev/null 2>&1; then
  cmd="$(jq -r '.hooks.Stop[0].hooks[0].command' .claude/settings.json)"
  PATH="$PWD/stub:$PATH" bash -c "$cmd" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 2 ]; then ok "Stop hook blocks (exit 2) when dirty and failing"; else bad "Stop block (rc=$rc)"; fi
else ok "Stop block (skipped: no jq)"; fi

# 60. the Stop hook exits 0 on a clean worktree (nothing to check — never blocks)
fresh
git init -q .
mkdir -p stub; printf '#!/bin/sh\nexit 1\n' > stub/ci; chmod +x stub/ci   # would fail if wrongly invoked
"$CI" install-hook claude >/dev/null 2>&1
if command -v jq >/dev/null 2>&1; then
  cmd="$(jq -r '.hooks.Stop[0].hooks[0].command' .claude/settings.json)"
  git add -A && gitcommit -m init   # commit settings + stub so the worktree is genuinely clean now
  PATH="$PWD/stub:$PATH" bash -c "$cmd" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ]; then ok "Stop hook skips a clean worktree (exit 0)"; else bad "Stop clean (rc=$rc)"; fi
else ok "Stop clean (skipped: no jq)"; fi

# 61. PORTABLE_CI_HOOKS_OFF short-circuits the PreToolUse hook (exit 0, ci never runs)
fresh
git init -q .
mkdir -p stub; printf '#!/bin/sh\nexit 1\n' > stub/ci; chmod +x stub/ci
"$CI" install-hook claude >/dev/null 2>&1
if command -v jq >/dev/null 2>&1; then
  cmd="$(jq -r '.hooks.PreToolUse[0].hooks[0].command' .claude/settings.json)"
  PATH="$PWD/stub:$PATH" PORTABLE_CI_HOOKS_OFF=1 bash -c "$cmd" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ]; then ok "PORTABLE_CI_HOOKS_OFF disables the hook (exit 0)"; else bad "hooks-off (rc=$rc)"; fi
else ok "hooks-off (skipped: no jq)"; fi

# 62. inside GitHub Actions, a failing step emits ::group:: + an ::error:: annotation
fresh
printf 'step "boom" false\n' > .localci
out="$(GITHUB_ACTIONS=true "$CI" run 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '::group::boom' \
   && printf '%s' "$out" | grep -q '::endgroup::' \
   && printf '%s' "$out" | grep -q '::error .*boom'; then
  ok "Actions: failing step emits ::group:: + ::error:: annotation"; else bad "gha error annotation (rc=$rc)"; fi

# 63. a failing ADVISORY step emits ::warning:: (not ::error::) and still doesn't gate
fresh
printf 'step_soft "flaky" false\n' > .localci
out="$(GITHUB_ACTIONS=true "$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '::warning .*flaky' \
   && ! printf '%s' "$out" | grep -q '::error'; then
  ok "Actions: advisory failure emits ::warning::, not ::error::"; else bad "gha advisory warning (rc=$rc)"; fi

# 64. a passing step in Actions groups its output but raises no annotation
fresh
printf 'step "ok" true\n' > .localci
out="$(GITHUB_ACTIONS=true "$CI" run 2>&1)"
if printf '%s' "$out" | grep -q '::group::ok' && printf '%s' "$out" | grep -q '::endgroup::' \
   && ! printf '%s' "$out" | grep -q '::error\|::warning'; then
  ok "Actions: passing step groups output, no annotation"; else bad "gha pass grouping"; fi

# 65. OUTSIDE Actions, no workflow-command lines leak into local output
fresh
printf 'step "boom" false\n' > .localci
out="$(env -u GITHUB_ACTIONS "$CI" run 2>&1)"
if printf '%s' "$out" | grep -q '::group::\|::error\|::warning\|::endgroup::'; then
  bad "GHA workflow commands leaked into a local run"; else ok "no GHA annotations in local runs"; fi

# ---------- path predicates (step_unless_only / step_when_only) ----------
# Shared fixture: commit a .localci whose "heavy" step FAILS and whose "light"
# step passes, so the exit code tells us which one ran. A docs-only commit on top.
_pred_fixture() {
  git init -q .
  cat > .localci <<'EOF'
step_unless_only "*.md docs/*" "heavy" false
step_when_only   "*.md docs/*" "light" true
EOF
  git add -A && gitcommit -m init
}

# 66. NO scope (no --since): unless_only RUNS (safe direction) -> heavy fails the run
fresh; _pred_fixture
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "✗ heavy" && printf '%s' "$out" | grep -q "light — not run"; then
  ok "no scope: unless_only runs, when_only skipped"
else bad "no scope predicate semantics (rc=$rc)"; fi

# 67. docs-only diff: unless_only SKIPPED, when_only RUNS -> passes, and the skip is attested
fresh; _pred_fixture
echo "d" > README.md && git add -A && gitcommit -m docs
out="$("$CI" run --since HEAD~1 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "heavy — skipped" && printf '%s' "$out" | grep -q "✓ light" \
   && printf '%s' "$out" | grep -q "skipped by path predicate: heavy"; then
  ok "docs-only diff: heavy skipped, light ran, skip attested"
else bad "docs-only fast path (rc=$rc)"; fi

# 68. ONE non-docs file in the diff -> heavy runs (and fails), light skipped
fresh; _pred_fixture
echo "d" > README.md; echo "x=1" > mod.py; git add -A && gitcommit -m mixed
out="$("$CI" run --since HEAD~1 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "✗ heavy" && printf '%s' "$out" | grep -q "light — not run"; then
  ok "mixed diff: any non-matching file runs the full step"
else bad "mixed diff predicate (rc=$rc)"; fi

# 69. EMPTY diff (--since HEAD): nothing to classify -> treated as no scope
fresh; _pred_fixture
out="$("$CI" run --since HEAD 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "✗ heavy"; then
  ok "empty diff: unless_only still runs"
else bad "empty diff predicate (rc=$rc)"; fi

# 70. globs cross '/' — a nested markdown file is still docs-only
fresh; _pred_fixture
mkdir -p docs/deep notes && echo "d" > docs/deep/page.md && echo "n" > notes/x.md
git add -A && gitcommit -m nested
out="$("$CI" run --since HEAD~1 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "heavy — skipped"; then
  ok "globs match nested paths"
else bad "nested glob match (rc=$rc)"; fi

# 71. --dry-run reports the decision without running anything
fresh; _pred_fixture
echo "d" > README.md && git add -A && gitcommit -m docs
out="$("$CI" run --since HEAD~1 --dry-run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "would skip heavy" && printf '%s' "$out" | grep -q "would run light"; then
  ok "--dry-run shows would-skip / would-run"
else bad "--dry-run predicate display (rc=$rc)"; fi

# 72. doctor ignores predicates: a missing tool behind unless_only is still a miss
fresh; git init -q .
printf 'step_unless_only "*.md" "ghost" definitely-not-a-real-binary-xyz\n' > .localci
if "$CI" doctor >/dev/null 2>&1; then bad "doctor should ignore predicates and flag the tool"; else ok "doctor ignores predicates"; fi

# 73. pre-push hook: a NEW upstream branch is scoped to the merge-base with the default branch
fresh
remote="$(mktemp -d)"; CASES+=("$remote"); git init -q --bare "$remote"
git init -q -b main . 2>/dev/null || { git init -q .; git checkout -q -b main; }
printf 'step "x" true\n' > .localci
git add -A && gitcommit -m init
git remote add origin "$remote" && git push -q -u origin main 2>/dev/null
"$CI" install-hook pre-push >/dev/null 2>&1
git checkout -q -b docs
# the step proves the SCOPE: CI_CHANGED_FILES must contain the branch's file
printf 'step "changed" bash -c %s\n' "'printf \"%s\" \"\$CI_CHANGED_FILES\" | grep -q notes.md'" > .localci
echo "n" > notes.md && git add -A && gitcommit -m docs
mkdir shim && printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$CI" > shim/ci && chmod +x shim/ci
out="$(PATH="$PWD/shim:$PATH" git push -u origin docs 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "new branch upstream — scoping to merge-base"; then
  ok "pre-push hook scopes a new branch to merge-base"
else bad "new-branch merge-base scoping (rc=$rc): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; fi

# 75. PATTERN, not filename: a docs-only DELETION must still classify docs-only.
#     (Before the noglob fix, `*.md` expanded to the surviving README.md and the
#     deleted file never matched -> full suite ran on a docs-only diff.)
fresh; _pred_fixture
echo "a" > README.md; echo "b" > old.md; git add -A && gitcommit -m two
git rm -q old.md && gitcommit -m delete
out="$("$CI" run --since HEAD~1 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "heavy — skipped"; then
  ok "docs-only deletion classifies docs-only (pattern, not filename)"
else bad "deletion glob match (rc=$rc)"; fi

# 76. PATTERN, not filename: nested .md changed while a top-level README.md EXISTS on disk.
#     (Top-level `*.md` expanded to README.md, which does not cross '/', so sub/deep.md
#     failed to match under the old code -> full suite ran.)
fresh; _pred_fixture
echo "a" > README.md; git add -A && gitcommit -m top
mkdir -p sub && echo "d" > sub/deep.md && git add -A && gitcommit -m nested
out="$("$CI" run --since HEAD~1 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "heavy — skipped"; then
  ok "nested docs change matches with a top-level .md present"
else bad "nested-with-toplevel glob match (rc=$rc)"; fi

# 77. every hard step skipped -> the run FAILS (nothing verified is not green)
fresh; git init -q .
printf 'step_unless_only "*.md" "heavy" false\n' > .localci
git add -A && gitcommit -m init
echo "d" > README.md && git add -A && gitcommit -m docs
out="$("$CI" run --since HEAD~1 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "every hard step was skipped"; then
  ok "all-hard-steps-skipped run fails, not 0/0 green"
else bad "0/0 refusal (rc=$rc)"; fi

# 78. a --since ref that does not resolve runs UNSCOPED (when_only skipped, unless_only runs)
fresh; _pred_fixture
out="$("$CI" run --since no-such-ref-xyz 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "did not resolve" && printf '%s' "$out" | grep -q "✗ heavy"; then
  ok "unresolvable --since runs unscoped"
else bad "bad --since handling (rc=$rc)"; fi

# 79. an UNSCOPED run with a passing unless_only step attests CLEAN — no "partial", no
#     skip count — even though its when_only twin did not run (inert, not a reduction)
fresh; git init -q .
cat > .localci <<'EOF'
step_unless_only "*.md" "heavy" true
step_when_only   "*.md" "light" true
EOF
git add -A && gitcommit -m init
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "light — not run" \
   && ! printf '%s' "$out" | grep -q "skipped by path predicate" && ! printf '%s' "$out" | grep -q "partial"; then
  ok "unscoped full run attests clean (inert when_only not counted)"
else bad "clean attestation on full run (rc=$rc)"; fi

# 80. a scoped CODE push (not docs-only) likewise attests clean; a docs-only push names the step
fresh; _pred_fixture
sed -i.bak 's/"heavy" false/"heavy" true/' .localci && rm -f .localci.bak && git add -A && gitcommit -m pass
echo "x=1" > mod.py && git add -A && gitcommit -m code
out_code="$("$CI" run --since HEAD~1 2>&1)"; rc1=$?
echo "d" > README.md && git add -A && gitcommit -m docs
out_docs="$("$CI" run --since HEAD~1 2>&1)"; rc2=$?
if [ "$rc1" -eq 0 ] && ! printf '%s' "$out_code" | grep -q "skipped by path predicate" \
   && [ "$rc2" -eq 0 ] && printf '%s' "$out_docs" | grep -q "skipped by path predicate: heavy"; then
  ok "attestation discriminates: code push clean, docs push names the skipped step"
else bad "attestation discrimination (code rc=$rc1, docs rc=$rc2)"; fi

# 81. all hard steps removed + --publish-status posts state=failure (the consumer keys on STATE)
fresh; git init -q . && git remote add origin https://github.com/acme/widgets.git
printf 'step_unless_only "*.md" "heavy" false\n' > .localci
git add -A && gitcommit -m init
echo "d" > README.md && git add -A && gitcommit -m docs
mkdir -p fakebin
# Capture BOTH payload transports: `-d '{json}'` puts it in argv, while
# --data-binary @file puts it in a file (publish_status switched to the file form
# so non-ASCII in a description survives argv re-encoding on Windows). Appending
# the referenced file keeps this test about the payload's CONTENT, not about how
# curl was handed it.
cat > fakebin/curl <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CURL_CAPTURE"
for _a in "$@"; do
  case "$_a" in
    @*) _f="${_a#@}"; [ -f "$_f" ] && cat "$_f" >> "$CURL_CAPTURE" ;;
  esac
done
printf '201'
STUB
chmod +x fakebin/curl
out="$(CURL_CAPTURE="$PWD/curl.args" PATH="$PWD/fakebin:$PATH" GITHUB_TOKEN=t "$CI" run --since HEAD~1 --publish-status 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && grep -q '"state":"failure"' curl.args 2>/dev/null && grep -q "skipped by path predicate: heavy" curl.args; then
  ok "all-removed run publishes state=failure with the skipped step named"
else bad "publish state on all-removed run (rc=$rc): $(tr '\n' ' ' < curl.args 2>/dev/null | cut -c1-200)"; fi

# 74. same hook, no resolvable default branch -> unscoped (the step would FAIL scoped-to-empty, passes unscoped only if written so)
fresh
remote="$(mktemp -d)"; CASES+=("$remote"); git init -q --bare "$remote"
git init -q -b trunk . 2>/dev/null || { git init -q .; git checkout -q -b trunk; }
printf 'step "x" true\n' > .localci
git add -A && gitcommit -m init
git remote add origin "$remote"
"$CI" install-hook pre-push >/dev/null 2>&1
# scoped-or-not detector: passes only when CI_CHANGED_FILES is UNSET/empty (unscoped)
printf 'step "unscoped" bash -c %s\n' "'[ -z \"\${CI_CHANGED_FILES:-}\" ]'" > .localci
git add -A && gitcommit -m cfg
mkdir shim && printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$CI" > shim/ci && chmod +x shim/ci
out="$(PATH="$PWD/shim:$PATH" git push -u origin trunk 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && ! printf '%s' "$out" | grep -q "merge-base"; then
  ok "no default branch: new-branch push stays unscoped"
else bad "unscoped fallback (rc=$rc): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"; fi
# ---------- run lock ----------
# Every lock case points PORTABLE_CI_LOCK_DIR at its own temp dir so cases can't
# see each other's locks (or a real run on the developer's machine).
# The lock is deliberately never taken inside GitHub Actions — and this
# self-test RUNS inside `ci run` on Actions, so nested invocations would inherit
# GITHUB_ACTIONS=true and skip it. Unset it here; #75 re-sets it explicitly.
unset GITHUB_ACTIONS
# lockpath — the lock dir `ci run` will use for the repo in $PWD (mirrors _lock_key).
lockpath() {
  local key; key="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  printf '%s/portable-ci-locks/%s.lock' "$PORTABLE_CI_LOCK_DIR" "$(printf '%s' "$key" | cksum | awk '{print $1}')"
}
# slowcfg FILE — a 3s step that traces its start/end so overlap is observable.
slowcfg() { printf 'step "slow" bash -c "echo start >> %s/trace; sleep 3; echo end >> %s/trace"\n' "$PWD" "$PWD" > "$1"; }
tracestr() { tr '\n' ' ' < trace 2>/dev/null; }

# 82. two overlapping runs in one repo SERIALISE: the second waits for the first,
#     both pass, and their step windows do not overlap.
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && slowcfg .localci
"$CI" run > a.log 2>&1 & pa=$!
sleep 1
"$CI" run > b.log 2>&1 & pb=$!
wait $pa; ra=$?; wait $pb; rb=$?
if [ "$ra" -eq 0 ] && [ "$rb" -eq 0 ] && [ "$(tracestr)" = "start end start end " ] \
   && grep -q "waiting, not competing" b.log && grep -q "lock acquired after" b.log; then
  ok "overlapping runs serialise (second waits; step windows don't interleave)"
else bad "overlapping runs (ra=$ra rb=$rb trace='$(tracestr)')"; fi

# 83. NEGATIVE: with --no-lock the same two runs DO interleave — proves the
#     serialisation in #66 was the lock's doing, not an accident of timing.
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && slowcfg .localci
"$CI" run --no-lock >/dev/null 2>&1 & pa=$!
sleep 1
"$CI" run --no-lock >/dev/null 2>&1 & pb=$!
wait $pa; wait $pb
if [ "$(tracestr)" = "start start end end " ]; then
  ok "--no-lock: runs interleave (control for #66)"
else bad "--no-lock control (trace='$(tracestr)')"; fi

# 84. a STALE lock (holder PID gone) is reclaimed, not waited on
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
lock="$(lockpath)"
mkdir -p "$lock" && echo 2147483000 > "$lock/pid" && echo /nowhere > "$lock/where" && echo never > "$lock/since"
out="$(PORTABLE_CI_LOCK_TIMEOUT=5 "$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "reclaiming stale lock" && [ ! -d "$lock" ]; then
  ok "stale lock (dead pid) is reclaimed and released after the run"
else bad "stale lock (rc=$rc)"; fi

# 85. a LIVE lock that never frees -> wait until timeout, exit 3, name the holder
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
lock="$(lockpath)"
sleep 30 & holder=$!
mkdir -p "$lock" && echo "$holder" > "$lock/pid" && echo /elsewhere > "$lock/where" && echo 12:00 > "$lock/since"
out="$(PORTABLE_CI_LOCK_TIMEOUT=2 "$CI" run 2>&1)"; rc=$?
kill $holder 2>/dev/null; wait $holder 2>/dev/null
if [ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q "gave up waiting" && printf '%s' "$out" | grep -q "/elsewhere" \
   && ! printf '%s' "$out" | grep -q "portable-ci: passed"; then
  ok "live lock past timeout -> exit 3, holder named, no steps run"
else bad "lock timeout (rc=$rc)"; fi

# 86. --list / --dry-run / doctor never take the lock, even when it is busy
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
lock="$(lockpath)"
sleep 30 & holder=$!
mkdir -p "$lock" && echo "$holder" > "$lock/pid"
PORTABLE_CI_LOCK_TIMEOUT=1 "$CI" run --list >/dev/null 2>&1; r1=$?
PORTABLE_CI_LOCK_TIMEOUT=1 "$CI" run --dry-run >/dev/null 2>&1; r2=$?
PORTABLE_CI_LOCK_TIMEOUT=1 "$CI" doctor >/dev/null 2>&1; r3=$?
kill $holder 2>/dev/null; wait $holder 2>/dev/null
if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ "$r3" -eq 0 ]; then
  ok "--list / --dry-run / doctor ignore a busy lock"
else bad "plan modes took the lock (rc=$r1/$r2/$r3)"; fi

# 87. `serialize off` in .localci runs unlocked; `serialize bogus` is a config error
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'serialize off\nstep "ok" true\n' > .localci
lock="$(lockpath)"
sleep 30 & holder=$!
mkdir -p "$lock" && echo "$holder" > "$lock/pid"
PORTABLE_CI_LOCK_TIMEOUT=1 "$CI" run >/dev/null 2>&1; r1=$?
printf 'serialize bogus\nstep "ok" true\n' > .localci
"$CI" run >/dev/null 2>&1; r2=$?
kill $holder 2>/dev/null; wait $holder 2>/dev/null
if [ "$r1" -eq 0 ] && [ "$r2" -eq 2 ]; then ok "serialize off runs unlocked; serialize bogus -> exit 2"
else bad "serialize directive (rc=$r1/$r2)"; fi

# 88. `serialize machine` locks on a key shared by UNRELATED repos
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
mkdir a b && (cd a && git init -q .) && (cd b && git init -q .)
slowcfg a/.localci; sed -i '1i serialize machine' a/.localci; cp a/.localci b/.localci
(cd a && "$CI" run >/dev/null 2>&1) & pa=$!
sleep 1
(cd b && "$CI" run >/dev/null 2>&1) & pb=$!
wait $pa; wait $pb
if [ "$(tracestr)" = "start end start end " ]; then
  ok "serialize machine: unrelated repos serialise"
else bad "machine scope (trace='$(tracestr)')"; fi

# 89. default (repo) scope: two UNRELATED repos do NOT serialise
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
mkdir a b && (cd a && git init -q .) && (cd b && git init -q .)
slowcfg a/.localci; cp a/.localci b/.localci
(cd a && "$CI" run >/dev/null 2>&1) & pa=$!
sleep 1
(cd b && "$CI" run >/dev/null 2>&1) & pb=$!
wait $pa; wait $pb
if [ "$(tracestr)" = "start start end end " ]; then
  ok "repo scope: unrelated repos run concurrently"
else bad "repo scope isolation (trace='$(tracestr)')"; fi

# 90. a linked WORKTREE shares its main checkout's lock (the pre-push collision case)
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
mkdir main && (cd main && git init -q . && slowcfg .localci && git add .localci && gitcommit -m init && git worktree add -q ../wt -b side)
(cd main && "$CI" run >/dev/null 2>&1) & pa=$!
sleep 1
(cd wt && "$CI" run >/dev/null 2>&1) & pb=$!
wait $pa; wait $pb
if [ "$(tr '
' ' ' < main/trace)" = "start end start end " ]; then
  ok "worktree and main checkout share one lock"
else bad "worktree lock sharing (trace='$(tr '
' ' ' < main/trace)')"; fi

# 91. inside GitHub Actions the lock is never taken
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
lock="$(lockpath)"
sleep 30 & holder=$!
mkdir -p "$lock" && echo "$holder" > "$lock/pid"
PORTABLE_CI_LOCK_TIMEOUT=1 GITHUB_ACTIONS=true "$CI" run >/dev/null 2>&1; rc=$?
kill $holder 2>/dev/null; wait $holder 2>/dev/null
if [ "$rc" -eq 0 ]; then ok "Actions: busy lock ignored"; else bad "Actions lock bypass (rc=$rc)"; fi

# 92. the lock is released when a run FAILS (no leak that blocks the next push)
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "boom" false\n' > .localci
"$CI" run >/dev/null 2>&1
if [ -z "$(ls -A "$PORTABLE_CI_LOCK_DIR/portable-ci-locks" 2>/dev/null)" ]; then ok "lock released after a failing run"
else bad "lock leaked after failure: $(ls "$PORTABLE_CI_LOCK_DIR/portable-ci-locks")"; fi
# 77. CONCURRENT reclaim: three runs start together against a STALE lock. Exactly
#     one may reclaim-and-acquire; the others must queue behind it. A race in the
#     reclaim path shows up here as interleaved windows (two runs at once).
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && slowcfg .localci
lock="$(lockpath)"
mkdir -p "$lock" && echo 2147483000 > "$lock/pid" && echo /nowhere > "$lock/where" && echo never > "$lock/since"
"$CI" run > a.log 2>&1 & pa=$!
"$CI" run > b.log 2>&1 & pb=$!
"$CI" run > c.log 2>&1 & pc=$!
wait $pa; ra=$?; wait $pb; rb=$?; wait $pc; rc_=$?
reclaims="$(cat a.log b.log c.log | grep -c 'reclaiming stale lock')"
if [ "$ra" -eq 0 ] && [ "$rb" -eq 0 ] && [ "$rc_" -eq 0 ] \
   && [ "$(tracestr)" = "start end start end start end " ] && [ "$reclaims" -eq 1 ] \
   && [ -z "$(ls -A "$PORTABLE_CI_LOCK_DIR/portable-ci-locks")" ]; then
  ok "concurrent reclaim of a stale lock: one reclaimer, three strictly serial runs, nothing left behind"
else bad "concurrent reclaim (rc=$ra/$rb/$rc_ reclaims=$reclaims trace='$(tracestr)' left='$(ls "$PORTABLE_CI_LOCK_DIR/portable-ci-locks")')"; fi

# 78. a lock dir with NO pid (holder died between mkdir and writing it) is
#     treated as mid-acquire briefly, then reclaimed — not waited on to timeout
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
lock="$(lockpath)"; mkdir -p "$lock"
out="$(PORTABLE_CI_LOCK_TIMEOUT=20 "$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "reclaiming stale lock" && printf '%s' "$out" | grep -q "portable-ci: passed"; then
  ok "pid-less lock dir is reclaimed after a few polls"
else bad "pid-less lock (rc=$rc)"; fi

# 79. the lock dir `ci` ACTUALLY creates is keyed on the absolute common dir:
#     two repos get distinct lock names, and each equals cksum of its resolved
#     `.git` path. (git < 2.31 reports `--git-common-dir` relative — just `.git`
#     — which would key every repo identically if ci hashed it unresolved.)
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
root="$PORTABLE_CI_LOCK_DIR/portable-ci-locks"
mkdir a b && (cd a && git init -q .) && (cd b && git init -q .)
# each step snapshots the lock root WHILE its own lock is held
printf 'step "snap" bash -c "ls %s > %s/snap_a"\n' "$root" "$PWD" > a/.localci
printf 'step "snap" bash -c "ls %s > %s/snap_b"\n' "$root" "$PWD" > b/.localci
(cd a && "$CI" run >/dev/null 2>&1); (cd b && "$CI" run >/dev/null 2>&1)
want_a="$(printf '%s' "$(cd a/.git && pwd -P)" | cksum | awk '{print $1}').lock"
want_b="$(printf '%s' "$(cd b/.git && pwd -P)" | cksum | awk '{print $1}').lock"
if [ "$(cat snap_a)" = "$want_a" ] && [ "$(cat snap_b)" = "$want_b" ] && [ "$want_a" != "$want_b" ]; then
  ok "ci's lock dir = cksum(absolute common dir); distinct per repo (git reported '$(cd a && git rev-parse --git-common-dir)')"
else bad "lock key: a='$(cat snap_a)' want $want_a; b='$(cat snap_b)' want $want_b"; fi

# 80. a mkdir failure where NO directory exists at the lock path (a file is in
#     the way here; ENOSPC / read-only fs / an unwritable root behave the same)
#     runs unlocked instead of waiting out the timeout as if the lock were busy.
#     NOTE: an existing lock DIR owned by another user is indistinguishable from
#     contention and DOES wait — that case is deliberately not exempted.
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
root="$PORTABLE_CI_LOCK_DIR/portable-ci-locks"; mkdir -p "$root"
lock="$(lockpath)"; : > "$lock"
out="$(PORTABLE_CI_LOCK_TIMEOUT=3 "$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "running unlocked" && printf '%s' "$out" | grep -q "portable-ci: passed"; then
  ok "non-contention mkdir failure -> runs unlocked, not a timeout"
else bad "mkdir error handling (rc=$rc)"; fi

# 81. a WEDGED reclaim mutex (its holder died before writing a pid) over a stale
#     lock: three concurrent runs must all terminate and stay strictly serial.
#     Before the mutex stale-out this hung forever (no exit 3: the reclaim loop
#     skipped the timeout counter).
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && slowcfg .localci
lock="$(lockpath)"
mkdir -p "$lock" "$lock.reclaiming" && echo 2147483000 > "$lock/pid"
PORTABLE_CI_LOCK_TIMEOUT=40 "$CI" run > a.log 2>&1 & pa=$!
PORTABLE_CI_LOCK_TIMEOUT=40 "$CI" run > b.log 2>&1 & pb=$!
PORTABLE_CI_LOCK_TIMEOUT=40 "$CI" run > c.log 2>&1 & pc=$!
wait $pa; ra=$?; wait $pb; rb=$?; wait $pc; rc_=$?
if [ "$ra" -eq 0 ] && [ "$rb" -eq 0 ] && [ "$rc_" -eq 0 ] && [ "$(tracestr)" = "start end start end start end " ] \
   && [ -z "$(ls -A "$PORTABLE_CI_LOCK_DIR/portable-ci-locks")" ]; then
  ok "pid-less wedged reclaim mutex: all three runs terminate, serial, no residue"
else bad "wedged mutex (no pid) (rc=$ra/$rb/$rc_ trace='$(tracestr)' left='$(ls "$PORTABLE_CI_LOCK_DIR/portable-ci-locks")')"; fi

# 82. same, with the mutex holder recorded as a DEAD pid
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && slowcfg .localci
lock="$(lockpath)"
mkdir -p "$lock" "$lock.reclaiming" && echo 2147483000 > "$lock/pid" && echo 2147483001 > "$lock.reclaiming/pid"
PORTABLE_CI_LOCK_TIMEOUT=40 "$CI" run > a.log 2>&1 & pa=$!
PORTABLE_CI_LOCK_TIMEOUT=40 "$CI" run > b.log 2>&1 & pb=$!
PORTABLE_CI_LOCK_TIMEOUT=40 "$CI" run > c.log 2>&1 & pc=$!
wait $pa; ra=$?; wait $pb; rb=$?; wait $pc; rc_=$?
if [ "$ra" -eq 0 ] && [ "$rb" -eq 0 ] && [ "$rc_" -eq 0 ] && [ "$(tracestr)" = "start end start end start end " ] \
   && [ -z "$(ls -A "$PORTABLE_CI_LOCK_DIR/portable-ci-locks")" ]; then
  ok "dead-pid reclaim mutex: all three runs terminate, serial, no residue"
else bad "wedged mutex (dead pid) (rc=$ra/$rb/$rc_ trace='$(tracestr)')"; fi

# 83. the reclaim path HONOURS the timeout: a stale lock whose mutex is held by
#     a LIVE process that never finishes must end in exit 3, not a hang
fresh
export PORTABLE_CI_LOCK_DIR="$PWD/locks"
git init -q . && printf 'step "ok" true\n' > .localci
lock="$(lockpath)"
sleep 60 & holder=$!
mkdir -p "$lock" "$lock.reclaiming" && echo 2147483000 > "$lock/pid" && echo "$holder" > "$lock.reclaiming/pid"
out="$(PORTABLE_CI_LOCK_TIMEOUT=3 "$CI" run 2>&1)"; rc=$?
kill $holder 2>/dev/null; wait $holder 2>/dev/null
if [ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q "gave up waiting"; then
  ok "live-but-stuck reclaimer: waiter exits 3 at the timeout"
else bad "reclaim path timeout (rc=$rc)"; fi

# ---- run records and recorded re-runs ---------------------------------------
# newest record file for the repo in $PWD at HEAD
newest_record() {
  local d f newest=""
  for d in "$PORTABLE_CI_RUNS_DIR"/*/"$(git rev-parse HEAD)"; do
    [ -d "$d" ] || continue
    for f in "$d"/*.json; do [ -f "$f" ] && newest="$f"; done
  done
  [ -z "$newest" ] || printf '%s\n' "$newest"
}
recrepo() { git init -q . && printf 'x\n' > f && git add -A && gitcommit -m init; }
# a step that prints pytest-shaped output (60 lines of noise, then FAILED ids) and fails
cat_failcfg() {
  cat > .localci <<'CFG'
step "unit" bash -c 'for i in $(seq 1 60); do echo "noise line $i"; done; echo "FAILED tests/test_a.py::test_one - assert 1 == 2"; echo "FAILED tests/test_b.py::test_two[x,y] - boom"; exit 1'
CFG
}

# 83. a passing run writes a record with sha, branch, scope, platform, version, step
fresh; recrepo; printf 'step "ok" true\n' > .localci
out="$("$CI" run 2>&1)"; rec="$(newest_record)"
if [ -f "$rec" ] && grep -q "\"sha\": \"$(git rev-parse HEAD)\"" "$rec" && grep -q '"scope": "full"' "$rec" \
   && grep -q '"platform": "' "$rec" && grep -q '"portable_ci_version": "' "$rec" && grep -q '"name": "ok", "status": "pass", "exit_code": 0' "$rec" \
   && grep -q '"verdict": "passed"' "$rec"; then ok "run record written with sha/scope/platform/version/step"; else bad "run record content ($rec)"; fi

# 84. the attestation keeps its prefix; the record path is on its OWN following line, never on line 1
if printf '%s' "$out" | grep -q "^portable-ci attestation: passed @ $(git rev-parse --short=12 HEAD) · 1/1 checks\$" \
   && printf '%s' "$out" | grep -qx "portable-ci record: $rec" \
   && ! printf '%s' "$out" | grep 'portable-ci attestation:' | grep -q 'record:'; then
  ok "attestation prefix unchanged; record path on its own following line"
else bad "attestation line: $(printf '%s' "$out" | grep -A1 attestation)"; fi

# 85. record path layout: <runs>/<slug>/<full-sha>/<stamp>.json
case "$rec" in "$PORTABLE_CI_RUNS_DIR"/*/"$(git rev-parse HEAD)"/[0-9]*T[0-9]*Z.json) ok "record path layout";; *) bad "record path layout: $rec";; esac

# 86. a planted failing step: record has the failure tail (<=40 lines) and failing ids
fresh; recrepo; cat_failcfg
out="$("$CI" run 2>&1)"; rc=$?; rec="$(newest_record)"
if [ "$rc" -eq 1 ] && grep -q '"status": "FAIL", "exit_code": 1' "$rec" \
   && grep -q 'tests/test_a.py::test_one' "$rec" && grep -q 'tests/test_b.py::test_two\[x,y\]' "$rec" \
   && grep -qF 'noise line 60' "$rec" && grep -qF 'noise line 23\n' "$rec" && ! grep -qF 'noise line 22\n' "$rec" \
   && grep -q '"verdict": "FAILED"' "$rec"; then ok "failed step: record keeps last 40 lines + FAILED ids"; else bad "failed step record (rc=$rc)"; fi

# 87. the failed attestation names failing test ids, after the unchanged prefix
if printf '%s' "$out" | grep -q "^portable-ci attestation: FAILED @ .* · 0/1 checks · failing tests: tests/test_a.py::test_one, tests/test_b.py::test_two\[x,y\]\$"; then
  ok "failed attestation names failing test ids"; else bad "failed attestation: $(printf '%s' "$out" | grep attestation)"; fi

# 88. at most 5 ids are named
fresh; recrepo
printf 'step "u" bash -c %s\n' "'for i in 1 2 3 4 5 6 7; do echo \"FAILED t.py::t\$i - x\"; done; exit 1'" > .localci
out="$("$CI" run 2>&1)"
if printf '%s' "$out" | grep attestation | grep -q 't5 (+2 more)' && ! printf '%s' "$out" | grep attestation | grep -q 't6'; then ok "attestation caps failing ids at 5"; else bad "id cap: $(printf '%s' "$out" | grep attestation)"; fi

# 89. a bare run at a sha with a failed record notes it, verdict unchanged
fresh; recrepo; printf 'step "flaky" bash -c %s\n' "'[ -f ok.flag ]'" > .localci
"$CI" run >/dev/null 2>&1; first="$(newest_record)"; touch ok.flag; sleep 1
out="$("$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "previous run at this sha FAILED ($first)" \
   && printf '%s' "$out" | grep -q '^portable-ci attestation: passed-on-rerun @ ' \
   && ! printf '%s' "$out" | grep -q 'attestation: passed @' \
   && printf '%s' "$out" | grep -q 'flaked: flaky'; then ok "bare run over a FAILED record -> passed-on-rerun with flaked:"; else bad "bare run (rc=$rc) $(printf '%s' "$out" | grep attest)"; fi

# 90. --rerun-of after a fail, now passing -> passed-on-rerun + flaked:
fresh; recrepo; printf 'step "flaky" bash -c %s\n' "'[ -f ok.flag ]; r=\$?; [ \$r -ne 0 ] && echo \"FAILED t.py::t_flaky - x\"; exit \$r'" > .localci
"$CI" run >/dev/null 2>&1; touch ok.flag; sleep 1
out="$("$CI" run --rerun-of "$(git rev-parse HEAD)" 2>&1)"; rc=$?; rec="$(newest_record)"
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '^portable-ci attestation: passed-on-rerun @ ' \
   && ! printf '%s' "$out" | grep -q 'attestation: passed @' \
   && printf '%s' "$out" | grep -q 'flaked: flaky; tests: t.py::t_flaky' && grep -q '"verdict": "passed-on-rerun"' "$rec"; then
  ok "rerun after fail -> passed-on-rerun with flaked: steps and tests"; else bad "passed-on-rerun (rc=$rc) $(printf '%s' "$out" | grep -i attest)"; fi

# 91. a further --rerun-of cannot launder passed-on-rerun back into passed
sleep 1
out="$("$CI" run --rerun-of "$(git rev-parse --short HEAD)" 2>&1)"
if printf '%s' "$out" | grep -q '^portable-ci attestation: passed-on-rerun @ ' && printf '%s' "$out" | grep -q 'flaked: flaky'; then
  ok "a later rerun still carries passed-on-rerun (short sha accepted)"; else bad "laundering: $(printf '%s' "$out" | grep attest)"; fi

# 92. --rerun-of when the rerun also fails -> FAILED, not passed-on-rerun
fresh; recrepo; printf 'step "bad" false\n' > .localci
"$CI" run >/dev/null 2>&1; sleep 1
out="$("$CI" run --rerun-of "$(git rev-parse HEAD)" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'attestation: FAILED @'; then ok "rerun that fails again -> FAILED"; else bad "rerun fail (rc=$rc)"; fi

# 93. --rerun-of with no earlier record -> plain passed, says so
fresh; recrepo; printf 'step "ok" true\n' > .localci
out="$("$CI" run --rerun-of "$(git rev-parse HEAD)" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'no earlier record' && printf '%s' "$out" | grep -q 'attestation: passed @'; then ok "rerun with no earlier record is plain passed"; else bad "rerun no record (rc=$rc)"; fi

# 94. --rerun-of a different sha refuses with exit 2 and runs nothing
fresh; recrepo; printf 'step "ran" bash -c %s\n' "'touch ran.flag'" > .localci
old="$(git rev-parse HEAD)"; echo y >> f; git add -A; gitcommit -m two
out="$("$CI" run --rerun-of "$old" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && [ ! -e ran.flag ] && printf '%s' "$out" | grep -q 'must equal the current HEAD'; then ok "--rerun-of other sha refused (exit 2, nothing ran)"; else bad "rerun other sha (rc=$rc)"; fi
"$CI" run --rerun-of not-a-sha >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "--rerun-of unresolvable ref refused (exit 2)"; else bad "rerun garbage (rc=$rc)"; fi

# 95. an unwritable runs dir changes neither verdict nor exit code
fresh; recrepo; printf 'step "ok" true\n' > .localci
printf 'file, not a dir' > blocker
out="$(PORTABLE_CI_RUNS_DIR="$PWD/blocker" "$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'could not write the run record' && printf '%s' "$out" | grep -q '^portable-ci attestation: passed @ ' \
   && ! printf '%s' "$out" | grep -q 'record: '; then ok "unwritable runs dir: warns, verdict + exit unchanged (pass)"; else bad "unwritable (pass) rc=$rc"; fi
printf 'step "bad" false\n' > .localci
out="$(PORTABLE_CI_RUNS_DIR="$PWD/blocker" "$CI" run 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'attestation: FAILED @'; then ok "unwritable runs dir: failing run still exits 1"; else bad "unwritable (fail) rc=$rc"; fi

# 96. --since scope is recorded; --list/--dry-run write no record
fresh; recrepo; printf 'step "ok" true\n' > .localci; "$CI" run --since HEAD >/dev/null 2>&1
if grep -q '"scope": "since HEAD"' "$(newest_record)"; then ok "scoped run records its --since base"; else bad "scope in record"; fi
fresh; recrepo; printf 'step "ok" true\n' > .localci; "$CI" run --dry-run >/dev/null 2>&1; "$CI" run --list >/dev/null 2>&1
if [ -z "$(newest_record)" ]; then ok "--list/--dry-run write no record"; else bad "dry-run wrote a record"; fi

# 97. a failing step's own exit code is preserved through the output capture
fresh; recrepo; printf 'step "seven" bash -c %s\n' "'echo hi; exit 7'" > .localci
out="$("$CI" run 2>&1)"
if printf '%s' "$out" | grep -q 'seven (exit 7' && grep -q '"exit_code": 7' "$(newest_record)"; then ok "step exit code survives capture and lands in the record"; else bad "exit code capture"; fi

# 98. step output still reaches the terminal (stdout and stderr)
fresh; recrepo; printf 'step "talk" bash -c %s\n' "'echo to-out; echo to-err >&2'" > .localci
out="$("$CI" run 2>&1)"
if printf '%s' "$out" | grep -q to-out && printf '%s' "$out" | grep -q to-err; then ok "step stdout and stderr still shown"; else bad "output passthrough"; fi

# 100. a bare run with no failed record stays plain passed; a dirty tree and scope are recorded
fresh; recrepo; printf 'step "ok" true\n' > .localci; echo y > untracked
out="$("$CI" run 2>&1)"; rec="$(newest_record)"
if printf '%s' "$out" | grep -q '^portable-ci attestation: passed @ ' && ! printf '%s' "$out" | grep -q 'passed-on-rerun' \
   && grep -q '"dirty": true' "$rec" && grep -q '"scope": "full"' "$rec"; then ok "no failed record -> plain passed; dirty flag + scope recorded"; else bad "plain passed/dirty: $(printf '%s' "$out" | grep attest)"; fi

# 101. records and runs dir are private (no group/other access)
fresh; recrepo; printf 'step "ok" true\n' > .localci
rm -rf "$PORTABLE_CI_RUNS_DIR"; "$CI" run >/dev/null 2>&1; rec="$(newest_record)"
perm_file="$(stat -c %a "$rec" 2>/dev/null || stat -f %Lp "$rec")"; perm_dir="$(stat -c %a "$(dirname "$rec")" 2>/dev/null || stat -f %Lp "$(dirname "$rec")")"
if [ "$perm_file" = 600 ] && [ "$perm_dir" = 700 ]; then ok "run record is 600 in a 700 directory"; else bad "record perms $perm_file/$perm_dir"; fi

# 102. "newest record" is by stamp then numeric suffix: _10 beats _2
fresh; recrepo; printf 'step "ok" true\n' > .localci
d="$PORTABLE_CI_RUNS_DIR/slug-slug/$(git rev-parse HEAD)"; mkdir -p "$d"
for n in 20261015T000000Z 20261015T000000Z_2 20261015T000000Z_10; do printf '{\n  "verdict": "passed"\n}\n' > "$d/$n.json"; done
printf '{\n  "verdict": "FAILED"\n}\n' > "$d/20261015T000000Z_10.json"
out="$(PORTABLE_CI_REPO=slug/slug "$CI" run 2>&1)"
if printf '%s' "$out" | grep -q "previous run at this sha FAILED ($d/20261015T000000Z_10.json)"; then ok "newest record: _10 sorts after _2"; else bad "newest ordering: $(printf '%s' "$out" | head -3)"; fi

# ---- consumer contract: line 1 of every attestation matches contract/attestation.regex ----
RX="$ROOT/contract/attestation.regex"
att_line() { printf '%s\n' "$1" | grep '^portable-ci attestation:' | head -1; }
rx_match() { printf '%s\n' "$1" | LC_ALL=C grep -Eq -f "$RX"; }
# line 1 is the one attestation line, matches the contract, and the record path (if any) is the NEXT line
check_contract() {
  local label="$1" out="$2" l n
  l="$(att_line "$out")"; n="$(printf '%s\n' "$out" | grep -c '^portable-ci attestation:')"
  if [ "$n" -eq 1 ] && rx_match "$l" && ! printf '%s' "$l" | grep -q 'record:'; then ok "contract: $label line matches contract/attestation.regex"
  else bad "contract: $label — line: '$l' (n=$n)"; fi
}

# C1. passed
fresh; recrepo; printf 'step "ok" true\n' > .localci
out="$("$CI" run 2>&1)"; check_contract "passed" "$out"
if printf '%s\n' "$out" | grep -A1 '^portable-ci attestation:' | tail -1 | grep -q '^portable-ci record: /'; then ok "contract: record path is line 2, on its own line"; else bad "record line placement"; fi

# C2. passed-on-rerun with a flake named
fresh; recrepo; printf 'step "flaky" bash -c %s\n' "'[ -f ok.flag ]; r=\$?; [ \$r -ne 0 ] && echo \"FAILED t.py::t_flaky - x\"; exit \$r'" > .localci
"$CI" run >/dev/null 2>&1; touch ok.flag; sleep 1
out="$("$CI" run 2>&1)"
if att_line "$out" | grep -q 'passed-on-rerun .* · flaked: flaky; tests: t.py::t_flaky$'; then check_contract "passed-on-rerun + flaked" "$out"; else bad "no flaked line: $(att_line "$out")"; fi

# C3. FAILED with failing tests
fresh; recrepo; cat_failcfg
out="$("$CI" run 2>&1)"; check_contract "FAILED + failing tests" "$out"

# C4. skipped by predicate, scoped
fresh; _pred_fixture; echo "d" > README.md && git add -A && gitcommit -m docs
out="$("$CI" run --since HEAD~1 2>&1)"
if att_line "$out" | grep -q 'skipped by path predicate: heavy · scoped to HEAD~1$'; then check_contract "skipped + scoped" "$out"; else bad "skip/scope line: $(att_line "$out")"; fi

# C5. advisory finding
fresh; recrepo; printf 'step "hard" true\nstep_soft "soft" false\n' > .localci
out="$("$CI" run 2>&1)"
if att_line "$out" | grep -q '1 advisory finding(s)$'; then check_contract "advisory finding" "$out"; else bad "advisory line: $(att_line "$out")"; fi

# C6. negative controls: injected / foreign suffixes must NOT match
good="portable-ci attestation: passed @ 0123456789ab · 3/3 checks"
neg_ok=1
for bad_line in "$good · record: /tmp/x.json" "$good · extra" "$good · flaked: x" "$good · failing tests: t::x" \
                "portable-ci attestation: passed-on-rerun @ 0123456789ab · 3/3 checks" "portable-ci attestation: FAILED @ 0123456789ab · 3/3 checks · flaked: x" \
                "portable-ci attestation: passed · 3/3 checks" "$good  " " $good" "portable-ci attestation: PASSED @ 0123456789ab · 3/3 checks"; do
  if rx_match "$bad_line"; then neg_ok=0; echo "    matched but must not: '$bad_line'"; fi
done
if rx_match "$good" && [ "$neg_ok" -eq 1 ]; then ok "contract: negative controls (injected suffixes, record: on line 1, wrong verdict combos) do not match"; else bad "contract negative controls"; fi

# ---- a killed run leaves a record, never silence ----
if command -v setsid >/dev/null 2>&1; then
  # I1. TERM to the run's process group mid-step -> INTERRUPTED record, 'interrupted:' line, NO attestation prefix
  fresh; recrepo; printf 'step "slow" sleep 30\n' > .localci
  setsid "$CI" run > intr.out 2>&1 & ipid=$!
  for _ in $(seq 1 50); do grep -q '▶ slow' intr.out 2>/dev/null && break; sleep 0.2; done
  sleep 1; kill -TERM -- "-$ipid" 2>/dev/null; wait "$ipid" 2>/dev/null; irc=$?
  rec="$(newest_record)"
  if grep -qx 'portable-ci interrupted: slow after [0-9][0-9]*s · NOT a verdict' intr.out && [ -f "$rec" ] \
     && grep -q '"verdict": "INTERRUPTED"' "$rec" && grep -q '"interrupted_step": "slow"' "$rec" && grep -q '"interrupted_by": "TERM"' "$rec" \
     && [ "$irc" -ne 0 ]; then ok "killed run: INTERRUPTED record names the step + elapsed, exit non-zero"; else bad "interrupt record (rc=$irc) $(cat intr.out) rec=$rec"; fi
  if ! grep -q 'portable-ci attestation:' intr.out && ! grep -q 'attestation' "$rec"; then ok "killed run never emits the portable-ci attestation: prefix"; else bad "interrupted run printed an attestation"; fi

  # I2. an INTERRUPTED record is 'no prior result': the next pass is plain passed, not passed-on-rerun
  printf 'step "slow" true\n' > .localci
  out="$("$CI" run 2>&1)"
  if printf '%s' "$out" | grep -q '^portable-ci attestation: passed @ ' && ! printf '%s' "$out" | grep -q 'passed-on-rerun' && ! printf '%s' "$out" | grep -q 'previous run at this sha'; then
    ok "INTERRUPTED record counts as no prior result (next pass is plain passed)"; else bad "interrupted treated as failure: $(att_line "$out")"; fi

  # I3. ...but it does not erase an earlier REAL failure at the same sha
  fresh; recrepo; printf 'step "x" false\n' > .localci; "$CI" run >/dev/null 2>&1; sleep 1
  printf 'step "x" sleep 30\n' > .localci
  setsid "$CI" run > intr.out 2>&1 & ipid=$!
  for _ in $(seq 1 50); do grep -q '▶ x' intr.out 2>/dev/null && break; sleep 0.2; done
  sleep 1; kill -TERM -- "-$ipid" 2>/dev/null; wait "$ipid" 2>/dev/null
  printf 'step "x" true\n' > .localci; sleep 1
  out="$("$CI" run 2>&1)"
  if printf '%s' "$out" | grep -q '^portable-ci attestation: passed-on-rerun @ .* · flaked: x$'; then ok "INTERRUPTED between FAILED and pass does not launder the failure"; else bad "interrupt laundering: $(att_line "$out")"; fi
else
  ok "setsid not available: interrupt tests skipped"
fi

# ---- lane: `ci run --lane fast|full`, passed-fast, the LANE-VERDICT machine line ----
RXL="$ROOT/contract/lane-verdict.regex"; RXF="$ROOT/contract/fast-attestation.regex"
lane_line() { printf '%s\n' "$1" | grep '^LANE-VERDICT ' | head -1; }
rxl() { printf '%s\n' "$1" | LC_ALL=C grep -Eq -f "$RXL"; }
SEL_CFG='step "t" bash -c '"'"'if [ "$CI_LANE" = fast ]; then printf "tests/b.py\ntests/a.py\n" > "$CI_LANE_SELECTION_FILE"; fi'"'"

# L1. a full run (default lane): still `passed @`, line 1 matches attestation.regex, + one LANE-VERDICT line
fresh; recrepo; printf '%s\n' "$SEL_CFG" > .localci
out="$("$CI" run 2>&1)"; rcl=$?; ll="$(lane_line "$out")"
if [ "$rcl" -eq 0 ] && att_line "$out" | grep -q '^portable-ci attestation: passed @ [0-9a-f]\{12\} · 1/1 checks$'; then ok "lane: default run is lane full, line 1 unchanged ('passed @ <sha> · 1/1 checks')"; else bad "default lane line 1: $(att_line "$out")"; fi
if [ "$(printf '%s\n' "$out" | grep -c '^LANE-VERDICT ')" -eq 1 ] && rxl "$ll" && printf '%s' "$ll" | grep -q ' lane=full verdict=pass head=[0-9a-f]\{40\} base=0\{40\} selection=n/a '; then ok "lane: a full run prints exactly one LANE-VERDICT line (lane=full, selection=n/a) matching contract/lane-verdict.regex"; else bad "full LANE-VERDICT: '$ll'"; fi
if ! printf '%s\n' "$out" | grep -v '^LANE-VERDICT ' | grep -qi 'lane'; then ok "lane: apart from the LANE-VERDICT line, a full run's output never mentions a lane"; else bad "full run output changed: $(printf '%s\n' "$out" | grep -i lane)"; fi
if rx_match "$(att_line "$out")"; then ok "lane: positive control — the full line matches attestation.regex"; else bad "lane control"; fi
# head in the line is the real HEAD
if printf '%s' "$ll" | grep -q " head=$(git rev-parse HEAD) "; then ok "lane: LANE-VERDICT head is the commit tested"; else bad "lane head: $ll"; fi
# explicit --lane full behaves the same
out="$("$CI" run --lane full 2>&1)"; if att_line "$out" | grep -q '^portable-ci attestation: passed @ ' && lane_line "$out" | grep -q ' lane=full '; then ok "lane: --lane full == the default"; else bad "--lane full: $out"; fi

# L2. a fast run: passed-fast, never `passed @`, ends with the NOT-a-full-suite marker, lane=fast + selection hash
out="$("$CI" run --lane fast 2>&1)"; rcl=$?; al="$(att_line "$out")"; ll="$(lane_line "$out")"
want_sel="$(printf 'tests/a.py\ntests/b.py\n' | sha256sum | cut -d' ' -f1)"
if [ "$rcl" -eq 0 ] && printf '%s' "$al" | grep -q '^portable-ci attestation: passed-fast @ [0-9a-f]\{12\} · 1/1 checks · lane fast · NOT a full-suite verdict$'; then ok "lane: a fast run prints passed-fast and ends '· lane fast · NOT a full-suite verdict'"; else bad "fast line: '$al'"; fi
if ! printf '%s\n' "$out" | grep -q 'passed @ ' && ! printf '%s\n' "$out" | grep -q 'portable-ci: passed$'; then ok "lane: a fast run NEVER prints 'passed @'"; else bad "fast run printed passed @: $out"; fi
if rxl "$ll" && printf '%s' "$ll" | grep -q " lane=fast verdict=pass .* selection=$want_sel "; then ok "lane: fast LANE-VERDICT carries the sha256 of the SORTED selection (and matches the regex)"; else bad "fast LANE-VERDICT: '$ll' want selection $want_sel"; fi
if printf '%s\n' "$al" | LC_ALL=C grep -Eq -f "$RXF" && ! rx_match "$al"; then ok "lane: the fast line matches fast-attestation.regex and can NEVER match attestation.regex"; else bad "fast regexes: $al"; fi
# negative controls for the regexes
if printf '%s\n' "$al · x" | LC_ALL=C grep -Eq -f "$RXF"; then bad "fast regex accepts a suffix"; else ok "lane: fast-attestation.regex rejects an injected suffix"; fi
for badl in "${ll/ lane=fast / lane=slow }" "${ll/ v=1 / v=2 }" "${ll/ platform=linux/ platform=mac}" "${ll} extra" "${ll}x"; do
  if rxl "$badl"; then bad "lane regex accepted: $badl"; else ok "lane: lane-verdict.regex rejects a malformed line"; fi
done
rec="$(newest_record)"
if grep -q '^  "verdict": "passed-fast"' "$rec" && grep -q '^  "lane": "fast"' "$rec" && grep -q "^  \"selection\": \"$want_sel\"" "$rec"; then ok "lane: the run record names verdict passed-fast, lane fast and the selection"; else bad "fast record: $(head -12 "$rec")"; fi

# L3. a fast run that records no selection FAILS (its selection cannot be audited)
printf 'step "t" true\n' > .localci
out="$("$CI" run --lane fast 2>&1)"; rcl=$?
if [ "$rcl" -ne 0 ] && att_line "$out" | grep -q '^portable-ci attestation: FAILED @ ' && lane_line "$out" | grep -q ' lane=fast verdict=fail ' && printf '%s' "$out" | grep -q 'lane fast REFUSED'; then ok "lane: a fast run with no recorded selection is FAILED (verdict=fail)"; else bad "no-selection fast run (rc=$rcl): $out"; fi
# a failing fast run: FAILED, verdict=fail
printf 'step "t" false\n' > .localci
out="$("$CI" run --lane fast 2>&1)"; rcl=$?
if [ "$rcl" -ne 0 ] && att_line "$out" | grep -q '^portable-ci attestation: FAILED @ ' && lane_line "$out" | grep -q ' verdict=fail '; then ok "lane: a failing fast run prints FAILED and verdict=fail"; else bad "failing fast: $out"; fi

# L4. a fast result is no prior result: fast FAILED then a full pass is plain `passed`, not passed-on-rerun
printf 'step "t" true\n' > .localci
out="$("$CI" run 2>&1)"
if att_line "$out" | grep -q '^portable-ci attestation: passed @ ' && ! printf '%s' "$out" | grep -q 'passed-on-rerun'; then ok "lane: a fast-lane record is no prior result for a full run"; else bad "fast record laundering: $(att_line "$out")"; fi

# L5. refusals by name (exit 2) and the env var
fresh; recrepo; printf '%s\n' "$SEL_CFG" > .localci
for combo in "--lane fast --shard 0/2" "--lane fast --publish-status" "--lane fast --rerun-of $(git rev-parse HEAD)" "--lane fast --affected HEAD" "--lane bogus"; do
  # shellcheck disable=SC2086
  out="$("$CI" run $combo 2>&1)"; rcl=$?
  if [ "$rcl" -eq 2 ] && ! printf '%s' "$out" | grep -q 'passed-fast'; then ok "lane: 'ci run $combo' is refused (exit 2)"; else bad "'$combo' (rc=$rcl): $out"; fi
done
out="$(CI_LANE=fast "$CI" run 2>&1)"; if att_line "$out" | grep -q 'passed-fast @ '; then ok "lane: CI_LANE=fast selects the fast lane"; else bad "CI_LANE env: $out"; fi
out="$(CI_LANE=fast "$CI" run --shard 0/2 2>&1)"; rcl=$?; if [ "$rcl" -eq 2 ]; then ok "lane: CI_LANE=fast with --shard is refused too"; else bad "CI_LANE=fast shard (rc=$rcl)"; fi
# a shard run is always lane full: its result says so, and it prints no LANE-VERDICT (it is 1/K)
out="$("$CI" run --shard 0/1 2>&1)"
if ! printf '%s\n' "$out" | grep -q '^LANE-VERDICT '; then ok "lane: a shard run prints no LANE-VERDICT line (1/K is not a lane verdict)"; else bad "shard LANE-VERDICT"; fi
if [ -f .portable-ci/shard-result.json ] && grep -q '^  "lane": "full",' .portable-ci/shard-result.json && grep -q '^  "selection": "n/a",' .portable-ci/shard-result.json && grep -q '^  "schema": 2,' .portable-ci/shard-result.json; then ok "lane: a shard result is schema 2, lane full, selection n/a"; else bad "shard result lane fields"; fi
# a scoped (--since) run is a subset: no LANE-VERDICT
printf 'x2\n' > f && git add -A && gitcommit -m two
out="$("$CI" run --since HEAD~1 2>&1)"
if ! printf '%s\n' "$out" | grep -q '^LANE-VERDICT '; then ok "lane: a --since (scoped) run prints no LANE-VERDICT"; else bad "scoped LANE-VERDICT"; fi

# 98. the version string equals the newest versioned CHANGELOG heading (a release cannot ship a stale VERSION)
code_ver="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$CI" | head -1)"
log_ver="$(sed -n 's/^## \[\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)\]\{0,1\}.*/\1/p' "$ROOT/CHANGELOG.md" | head -1)"
if [ -n "$code_ver" ] && [ "$code_ver" = "$log_ver" ] && [ "$("$CI" --version)" = "portable-ci $code_ver" ]; then
  ok "VERSION ($code_ver) equals the newest CHANGELOG heading"; else bad "VERSION '$code_ver' vs CHANGELOG '$log_ver'"; fi

# 99. README claims: documented env var, verdict word and flag exist in the tool
if grep -q 'PORTABLE_CI_RUNS_DIR' "$ROOT/README.md" && grep -q 'passed-on-rerun' "$ROOT/README.md" && grep -q -- '--rerun-of' "$ROOT/README.md" \
   && grep -q -- '--rerun-of' "$CI" && grep -q 'passed-on-rerun' "$CI"; then ok "README documents run records, --rerun-of and passed-on-rerun"; else bad "README claims"; fi

unset PORTABLE_CI_LOCK_DIR

echo
printf 'tests: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
