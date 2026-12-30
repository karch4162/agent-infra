#!/usr/bin/env bash
# test-suite-isolation.sh — every suite unsets the vault-resolving env (INNOV-343).
#
# Most brain scripts resolve the vault as $BRAIN_ROOT -> $CLAUDE_PROJECT_DIR ->
# cwd. CI has neither set, but a developer or worker shell often exports
# BRAIN_ROOT at the real vault, so a suite that runs a script from a fixture cwd
# without pinning it reads (or, on a write path, corrupts) the live vault. That
# happened in test-consolidate.sh (INNOV-288). The guard: each tests/test-*.sh
# has `unset BRAIN_ROOT CLAUDE_PROJECT_DIR` at top level, before its first
# `bash`/`node` call, so a local run sees the same env as CI. The *.test.mjs files
# run under their test-*.sh wrapper and inherit both guards.
#
# The second guard is a top-level `cd /` (INNOV-516). The scripts now put the cwd's
# project binding before BRAIN_ROOT, so in a checkout bound to a vault (this repo's
# own .claude/settings.local.json counts) a per-call pin (`BRAIN_ROOT="$VAULT" bash
# ...`) would be overridden by the LIVE vault. / belongs to no project.
#
# Run:  bash tests/test-suite-isolation.sh   (from anywhere)
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT

pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
fail() { FAILED=$((FAILED + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }

# Prints one line per suite in $1 that lacks the guard, or runs a script first.
unguarded() { # dir
  local f verdict
  for f in "$1"/test-*.sh; do
    [ -f "$f" ] || continue
    verdict=$(awk '
      { sub(/\r$/, "") }
      /^[[:space:]]*#/ { next }
      /^unset BRAIN_ROOT CLAUDE_PROJECT_DIR([[:space:]]|$)/ { u = 1; next }
      /^cd \/([[:space:]]|$)/ { c = 1; next }
      u && c { v = "ok"; exit }
      /(^|[^[:alnum:]_])(bash|node)[[:space:]]/ { v = "runs a script at line " NR " before the unset and cd /"; exit }
      END { print (v != "" ? v : !u ? "no top-level unset BRAIN_ROOT CLAUDE_PROJECT_DIR" : "no top-level cd /") }
    ' "$f")
    [ "$verdict" = ok ] || echo "$(basename "$f"): $verdict"
  done
}

# --- negative controls: the checker must catch each broken shape ----------
mk() { mkdir -p "$TMPROOT/$1"; printf '%b' "$3" >"$TMPROOT/$1/$2"; }
mk good test-a.sh '#!/usr/bin/env bash\n# runs bash later\nset -u\nunset BRAIN_ROOT CLAUDE_PROJECT_DIR\ncd /\nbash x.sh\n'
mk crlf test-a.sh '#!/usr/bin/env bash\r\nset -u\r\nunset BRAIN_ROOT CLAUDE_PROJECT_DIR\r\ncd /\r\nnode x.mjs\r\n'
mk missing test-a.sh '#!/usr/bin/env bash\nset -u\ncd /\nbash x.sh\n'
mk partial test-a.sh '#!/usr/bin/env bash\nset -u\nunset CLAUDE_PROJECT_DIR\ncd /\nnode x.mjs\n'
mk late test-a.sh '#!/usr/bin/env bash\nset -u\nout=$(node x.mjs)\nunset BRAIN_ROOT CLAUDE_PROJECT_DIR\ncd /\n'
mk nocd test-a.sh '#!/usr/bin/env bash\nset -u\nunset BRAIN_ROOT CLAUDE_PROJECT_DIR\nbash x.sh\n'
mk nested test-a.sh '#!/usr/bin/env bash\nset -u\ncd /\nrun() { (\n  unset BRAIN_ROOT CLAUDE_PROJECT_DIR\n  bash x.sh\n); }\n'

[ -z "$(unguarded "$TMPROOT/good")" ] && pass "control/guarded-passes" || fail "control/guarded-passes" "$(unguarded "$TMPROOT/good")"
[ -z "$(unguarded "$TMPROOT/crlf")" ] && pass "control/crlf-passes" || fail "control/crlf-passes" "$(unguarded "$TMPROOT/crlf")"
for c in missing partial late nested nocd; do
  [ -n "$(unguarded "$TMPROOT/$c")" ] && pass "control/$c-fails" || fail "control/$c-fails" "checker accepted it"
done

# --- the real suites ------------------------------------------------------
out=$(unguarded "$TEST_DIR")
[ -z "$out" ] && pass "every tests/test-*.sh unsets BRAIN_ROOT CLAUDE_PROJECT_DIR and leaves the checkout first" \
  || fail "suites can reach the ambient vault" "$out"

echo
echo "passed: $PASSED  failed: $FAILED"
[ "$FAILED" -eq 0 ]
