#!/usr/bin/env bash
# test-label-communities.sh — deterministic quality gate for
# brain/bin/label-communities.mjs (+ its hand-off to build-community-notes.mjs).
#
# Covers two defects:
#
# INNOV-263 — --apply silently ignored a labels file keyed on the digest's
#   DISPLAY form ("Community 0") instead of the raw id ("0"). No error: the run
#   reported success and wrote file-derived filler names. On the NEXT run
#   classify() saw that filler as non-generic and marked it "preserved", so the
#   real labels could never land — the mistake became load-bearing on run two.
#   Contract now: both key forms accepted; an all-unmatched labels file is a
#   loud non-zero failure that writes nothing; the digest hands over a
#   ready-to-fill skeleton keyed the way --apply expects; and derived names
#   carry provenance so they are never re-read as human labels.
#
# INNOV-264 — transformReport() renamed the detail headings but never rewrote
#   the report's LINK LIST, so `[[_COMMUNITY_Community N|Community N]]` entries
#   survived and build-community-notes.mjs manufactured a generic stub for each
#   dangling target (125 across four mirrors on 2026-08-04; 68 of hub-frontend's
#   158 communities). Contract now: after --apply + stub regeneration,
#   `grep -c '_COMMUNITY_Community [0-9]' <repo>-GRAPH_REPORT.md` is 0 and the
#   communities dir holds no `_COMMUNITY_Community <n>.md`.
#
# Invariants re-asserted throughout: an existing non-generic label written by a
# human is never changed (preserved > agent > derived), and a derived name never
# silently merges into an already-taken name.
#
# Run:  bash tests/test-label-communities.sh   (from anywhere)
# No network, no real vault. Requires `node` (the scripts under test are ESM).
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
LABEL="$REPO_ROOT/brain/bin/label-communities.mjs"
STUBS_MJS="$REPO_ROOT/brain/bin/build-community-notes.mjs"

PASSED=0
FAILED=0

TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT

# ---------------------------------------------------------------- helpers ---

pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }

fail() {
  FAILED=$((FAILED + 1))
  echo "FAIL $1"
  shift
  local line
  for line in "$@"; do
    echo "     $line"
  done
}

assert_eq() { # name expected actual [evidence...]
  local name="$1" exp="$2" act="$3"
  shift 3
  if [[ "$exp" == "$act" ]]; then
    pass "$name"
  else
    fail "$name" "expected: [$exp]" "actual:   [$act]" "$@"
  fi
}

assert_ne() { # name not_expected actual [evidence...]
  local name="$1" nexp="$2" act="$3"
  shift 3
  if [[ "$nexp" != "$act" ]]; then
    pass "$name"
  else
    fail "$name" "expected anything but: [$nexp]" "actual: [$act]" "$@"
  fi
}

assert_files_identical() { # name file_a file_b
  if cmp -s "$2" "$3"; then
    pass "$1"
  else
    fail "$1" "expected byte-identical files:" "  a: $2" "  b: $3" \
      "first difference: $(cmp "$2" "$3" 2>&1 | head -n 1)"
  fi
}

assert_grep() { # name pattern file [evidence...]
  local name="$1" pat="$2" f="$3"
  shift 3
  if grep -qF -- "$pat" "$f" 2>/dev/null; then
    pass "$name"
  else
    fail "$name" "expected to find: [$pat]" "in: $f" "$@"
  fi
}

assert_not_grep() { # name pattern file [evidence...]
  local name="$1" pat="$2" f="$3"
  shift 3
  if grep -qF -- "$pat" "$f" 2>/dev/null; then
    fail "$name" "expected NOT to find: [$pat]" "in: $f" \
      "matching lines: [$(grep -F -- "$pat" "$f" | head -n 3 | tr '\n' '/')]" "$@"
  else
    pass "$name"
  fi
}

# Node is a native Windows binary under Git Bash: MSYS rewrites path-shaped
# ARGUMENTS but env vars are less reliable, so convert explicitly.
to_native() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# Evaluate a JS expression against a JSON file. `d` is the parsed document.
jexpr() { # file expr
  node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(String(eval(process.argv[2])))' \
    "$(to_native "$1")" "$2" 2>/dev/null
}

if ! command -v node >/dev/null 2>&1; then
  fail "harness/node-available" "node is required to run label-communities.mjs but was not found on PATH"
  echo
  echo "$PASSED passed, $FAILED failed"
  exit 1
fi

# ---------------------------------------------------------------- fixture ---
#
# Six communities in graph.json; the report gives detail headings to 0, 1 and 2
# only, and 2 is already named by a human ("Payments Core" — untouchable).
# Communities 3, 4 and 5 are LINKED from the hub list with no heading: the
# INNOV-264 residue case. 4 and 5 have different directories but the same
# dominant basename (utils.ts), which exercises deriveName()'s collision
# handling.
GRAPH_JSON='{"nodes":[
  {"id":"a","label":"a","community":0,"source_file":"src/checkout/flow.ts"},
  {"id":"b","label":"b","community":0,"source_file":"src/checkout/flow.ts"},
  {"id":"c","label":"c","community":0,"source_file":"src/checkout/flow.ts"},
  {"id":"d","label":"d","community":1,"source_file":"src/auth/mw.ts"},
  {"id":"e","label":"e","community":1,"source_file":"src/auth/mw.ts"},
  {"id":"f","label":"f","community":2,"source_file":"src/pay/core.ts"},
  {"id":"g","label":"g","community":2,"source_file":"src/pay/core.ts"},
  {"id":"h","label":"h","community":3,"source_file":"src/sync/worker.ts"},
  {"id":"i","label":"i","community":4,"source_file":"src/a/utils.ts"},
  {"id":"j","label":"j","community":5,"source_file":"src/b/utils.ts"}
],"links":[{"source":"a","target":"b"},{"source":"d","target":"e"}]}'

# $1 = box dir. Writes vault/graphify/demo/{graph.json,demo-GRAPH_REPORT.md}.
# $2 (optional) = label to use for community 0's heading (default generic).
write_mirror() {
  local box="$1" c0="${2:-Community 0}" dir="$1/vault/graphify/demo"
  mkdir -p "$dir"
  printf '%s\n' "$GRAPH_JSON" >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n'
    printf '## Summary\n- 10 nodes - 2 edges - 6 communities\n\n'
    printf '## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_%s|%s]]\n' "$c0" "$c0"
    printf -- '- [[_COMMUNITY_Community 1|Community 1]]\n'
    printf -- '- [[_COMMUNITY_Payments Core|Payments Core]]\n'
    printf -- '- [[_COMMUNITY_Community 3|Community 3]]\n'
    printf -- '- [[_COMMUNITY_Community 4|Community 4]]\n'
    printf -- '- [[_COMMUNITY_Community 5|Community 5]]\n\n'
    printf '## Communities\n'
    printf '### Community 0 - "%s"\n' "$c0"
    printf 'Nodes (3): a, b, c\nNeighbors: [[_COMMUNITY_Community 1|Community 1]]\n\n'
    printf '### Community 1 - "Community 1"\n'
    printf 'Nodes (2): d, e\n\n'
    printf '### Community 2 - "Payments Core"\n'
    printf 'Nodes (2): f, g\n\n'
  } >"$dir/demo-GRAPH_REPORT.md"
}

new_box() { # -> echoes box path (fresh vault with the fixture mirror)
  local box
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_mirror "$box"
  echo "$box"
}

REPORT_REL="vault/graphify/demo/demo-GRAPH_REPORT.md"
SIDECAR_REL="vault/graphify/demo/.community-labels.json"

write_labels() { # box json  -> echoes labels file path
  local box="$1"
  printf '%s\n' "$2" >"$box/labels.json"
  echo "$box/labels.json"
}

run_label() { # box args...  -> echoes exit status; box/out.txt, box/err.txt
  local box="$1"
  shift
  (
    BRAIN_ROOT="$(to_native "$box/vault")" node "$(to_native "$LABEL")" "$@"
  ) >"$box/out.txt" 2>"$box/err.txt"
  local st=$?
  cat "$box/out.txt" "$box/err.txt" >"$box/all.txt" 2>/dev/null
  echo $st
}

run_apply() { # box json_labels [extra args...] -> echoes exit status
  local box="$1" json="$2"
  shift 2
  local lf
  lf="$(write_labels "$box" "$json")"
  run_label "$box" --apply demo --labels "$(to_native "$lf")" "$@"
}

run_stubs() { # box -> echoes exit status
  local box="$1"
  (
    BRAIN_ROOT="$(to_native "$box/vault")" node "$(to_native "$STUBS_MJS")" demo
  ) >"$box/stubs.out" 2>"$box/stubs.err"
  echo $?
}

# ================================================================= PART A ===
# --digest: the work order must state, unambiguously, the key --apply expects.

echo "--- A. --digest work order + key form (INNOV-263 c) ---"

box="$(new_box)"
status="$(run_label "$box" --digest demo)"
assert_eq "digest/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
cp "$box/out.txt" "$box/digest.json"

got="$(jexpr "$box/digest.json" "Object.keys(d[0]).filter(k=>['repo','total','preserved','derived','batches'].includes(k)).sort().join(',')")"
assert_eq "digest/keeps-existing-json-shape" "batches,derived,preserved,repo,total" "$got" \
  "digest: [$(head -c 400 "$box/digest.json")]"

assert_eq "digest/total-counts-all-communities" "6" "$(jexpr "$box/digest.json" 'd[0].total')"

# The human's label is preserved and must never enter the naming work order.
assert_eq "digest/human-label-reported-preserved" "Payments Core" \
  "$(jexpr "$box/digest.json" "d[0].preserved['2']")"

# (c) a ready-to-fill skeleton, keyed exactly as --apply expects: raw ids.
assert_eq "digest/emits-labels-template" "0,1,3,4,5" \
  "$(jexpr "$box/digest.json" 'Object.keys(d[0].labels_template).map(Number).sort((a,b)=>a-b).join(",")')"
assert_eq "digest/template-keys-are-raw-ids" "true" \
  "$(jexpr "$box/digest.json" 'Object.keys(d[0].labels_template).every(k=>/^\d+$/.test(k))')"
assert_eq "digest/template-excludes-preserved-id" "false" \
  "$(jexpr "$box/digest.json" "Object.prototype.hasOwnProperty.call(d[0].labels_template,'2')")"
assert_eq "digest/states-the-key-form" "true" \
  "$(jexpr "$box/digest.json" 'typeof d[0].labels_key_form === "string" && d[0].labels_key_form.length > 0')"

# The batch STRINGS stay human-readable prose (display form) for the LLM.
assert_grep "digest/batch-lines-keep-display-prose" 'Community 0 (3 nodes)' "$box/digest.json"

# ================================================================= PART B ===
# --apply must accept BOTH key forms, with surrounding whitespace tolerated.

echo "--- B. --apply key normalization (INNOV-263 a) ---"

# --- B1. display form ("Community 0"), padded, mixed with a raw id ----------
box="$(new_box)"
status="$(run_apply "$box" '{" Community 0 ":"Checkout Flow","1":"Auth Middleware","Community 3":"Sync Worker"}')"
assert_eq "apply/display-form-keys-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "apply/display-form-key-renames-heading" '### Community 0 - "Checkout Flow"' "$box/$REPORT_REL" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_grep "apply/raw-id-key-renames-heading" '### Community 1 - "Auth Middleware"' "$box/$REPORT_REL"
assert_grep "apply/display-form-key-names-appended-community" '### Community 3 - "Sync Worker"' "$box/$REPORT_REL"
assert_not_grep "apply/no-generic-heading-left" '- "Community 0"' "$box/$REPORT_REL"

# preserved > agent > derived: the human's label is byte-identical afterwards.
assert_grep "apply/human-label-untouched" '### Community 2 - "Payments Core"' "$box/$REPORT_REL"

# deriveName collision handling: 4 and 5 share basename utils.ts and must not
# silently merge into one name.
d4="$(sed -n 's/^### Community 4 - "\(.*\)"$/\1/p' "$box/$REPORT_REL")"
d5="$(sed -n 's/^### Community 5 - "\(.*\)"$/\1/p' "$box/$REPORT_REL")"
assert_ne "apply/derived-names-do-not-collide" "$d4" "$d5" "c4: [$d4] c5: [$d5]"
assert_ne "apply/derived-name-c4-non-empty" "" "$d4"
assert_ne "apply/derived-name-c5-non-empty" "" "$d5"

# --- B2. the digest's own template round-trips ------------------------------
box="$(new_box)"
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
ROUNDTRIP="$(jexpr "$box/digest.json" 'JSON.stringify(Object.fromEntries(Object.keys(d[0].labels_template).map(k=>[k,"Round Trip "+k])))')"
status="$(run_apply "$box" "$ROUNDTRIP")"
assert_eq "roundtrip/digest-template-applies-cleanly" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "roundtrip/heading-named-from-template" '### Community 1 - "Round Trip 1"' "$box/$REPORT_REL"
assert_not_grep "roundtrip/no-unmatched-key-warning" "did not match" "$box/err.txt"

# ================================================================= PART C ===
# A labels file that matches nothing is a mistake, never an intent.

echo "--- C. unmatched keys warn loudly / fail (INNOV-263 b) ---"

# --- C1. zero intersection => non-zero exit, nothing written ---------------
box="$(new_box)"
cp "$box/$REPORT_REL" "$box/report.before"
status="$(run_apply "$box" '{"cluster 0":"Checkout Flow","Payments":"Nope"}')"
assert_ne "empty-intersection/exit-is-non-zero" "0" "$status" \
  "stdout: [$(cat "$box/out.txt")]" "stderr: [$(cat "$box/err.txt")]"
assert_files_identical "empty-intersection/report-not-written" "$box/report.before" "$box/$REPORT_REL"
if grep -qi "LABELS NOT APPLIED" "$box/err.txt"; then
  pass "empty-intersection/stderr-is-unmistakable"
else
  fail "empty-intersection/stderr-is-unmistakable" \
    "expected an unmistakable 'LABELS NOT APPLIED' banner on stderr" \
    "stderr: [$(cat "$box/err.txt")]"
fi
if [[ -f "$box/$SIDECAR_REL" ]]; then
  fail "empty-intersection/no-sidecar-written" "a failed apply must not leave a provenance sidecar behind"
else
  pass "empty-intersection/no-sidecar-written"
fi
assert_not_grep "empty-intersection/does-not-report-success" "communities —" "$box/out.txt"

# --- C2. an empty labels file is the same mistake --------------------------
box="$(new_box)"
cp "$box/$REPORT_REL" "$box/report.before"
status="$(run_apply "$box" '{}')"
assert_ne "empty-file/exit-is-non-zero" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_files_identical "empty-file/report-not-written" "$box/report.before" "$box/$REPORT_REL"

# --- C3. SOME keys unmatched => proceed, but name the offenders ------------
box="$(new_box)"
status="$(run_apply "$box" '{"0":"Checkout Flow","99":"No Such Community","Community 7":"Nor This"}')"
assert_eq "partial-match/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "partial-match/matched-key-applied" '### Community 0 - "Checkout Flow"' "$box/$REPORT_REL"
if grep -q "did not match" "$box/err.txt" && grep -q '99' "$box/err.txt"; then
  pass "partial-match/warns-and-samples-unmatched-keys"
else
  fail "partial-match/warns-and-samples-unmatched-keys" \
    "expected a stderr warning naming the unmatched key 99" \
    "stderr: [$(cat "$box/err.txt")]"
fi

# ================================================================= PART D ===
# Provenance: derived filler must not masquerade as a human label on run two.

echo "--- D. derived vs. human provenance (INNOV-263 d) ---"

box="$(new_box)"
# Run 1: only community 0 is named; 1, 3, 4, 5 get derived filler.
status="$(run_apply "$box" '{"0":"Checkout Flow"}')"
assert_eq "provenance/run1-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
derived1="$(sed -n 's/^### Community 1 - "\(.*\)"$/\1/p' "$box/$REPORT_REL")"
assert_ne "provenance/run1-community-1-got-filler" "" "$derived1"
assert_ne "provenance/run1-filler-is-not-generic" "Community 1" "$derived1"

if [[ -f "$box/$SIDECAR_REL" ]]; then
  pass "provenance/sidecar-written"
  assert_eq "provenance/sidecar-marks-filler-derived" "derived" \
    "$(jexpr "$box/$SIDECAR_REL" "d.labels['1'].provenance")"
  assert_eq "provenance/sidecar-marks-agent-label" "agent" \
    "$(jexpr "$box/$SIDECAR_REL" "d.labels['0'].provenance")"
  assert_eq "provenance/sidecar-marks-human-label-preserved" "preserved" \
    "$(jexpr "$box/$SIDECAR_REL" "d.labels['2'].provenance")"
else
  fail "provenance/sidecar-written" "expected a provenance record at $box/$SIDECAR_REL"
  fail "provenance/sidecar-marks-filler-derived" "no sidecar"
  fail "provenance/sidecar-marks-agent-label" "no sidecar"
  fail "provenance/sidecar-marks-human-label-preserved" "no sidecar"
fi

# Run 2 digest: the filler must be back in the work order, NOT in preserved.
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest2.json"
assert_eq "provenance/run2-digest-filler-not-preserved" "false" \
  "$(jexpr "$box/digest2.json" "Object.prototype.hasOwnProperty.call(d[0].preserved,'1')")" \
  "digest: [$(head -c 600 "$box/digest2.json")]"
assert_eq "provenance/run2-digest-filler-is-namable" "true" \
  "$(jexpr "$box/digest2.json" "Object.prototype.hasOwnProperty.call(d[0].labels_template,'1')")"
assert_eq "provenance/run2-digest-agent-label-preserved" "Checkout Flow" \
  "$(jexpr "$box/digest2.json" "d[0].preserved['0']")"
assert_eq "provenance/run2-digest-human-label-preserved" "Payments Core" \
  "$(jexpr "$box/digest2.json" "d[0].preserved['2']")"

# Run 2 apply: the real label lands over the filler.
status="$(run_apply "$box" '{"Community 1":"Auth Middleware","3":"Sync Worker"}')"
assert_eq "provenance/run2-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "provenance/run2-real-label-overwrites-filler" '### Community 1 - "Auth Middleware"' "$box/$REPORT_REL" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_not_grep "provenance/run2-filler-heading-gone" "### Community 1 - \"$derived1\"" "$box/$REPORT_REL"
assert_grep "provenance/run2-human-label-still-untouched" '### Community 2 - "Payments Core"' "$box/$REPORT_REL"
assert_grep "provenance/run2-earlier-agent-label-untouched" '### Community 0 - "Checkout Flow"' "$box/$REPORT_REL"

# --- D2. backward compatibility: no sidecar => non-generic label preserved --
box="$(new_box)"
write_mirror "$box" "Hand Written Name"   # non-generic, no sidecar anywhere
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
assert_eq "backcompat/unmarked-non-generic-label-is-preserved" "Hand Written Name" \
  "$(jexpr "$box/digest.json" "d[0].preserved['0']")" \
  "digest: [$(head -c 600 "$box/digest.json")]"
status="$(run_apply "$box" '{"0":"Should Not Win","1":"Auth Middleware"}')"
assert_eq "backcompat/apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "backcompat/unmarked-label-not-overwritten" '### Community 0 - "Hand Written Name"' "$box/$REPORT_REL"
assert_not_grep "backcompat/agent-could-not-clobber-it" "Should Not Win" "$box/$REPORT_REL"

# ================================================================= PART E ===
# INNOV-264 acceptance: no dangling _COMMUNITY_Community links, no generic stubs.

echo "--- E. report link list + stub regeneration (INNOV-264) ---"

count_generic_links() { # report file -> count
  grep -c '_COMMUNITY_Community [0-9]' "$1" 2>/dev/null || true
}

box="$(new_box)"
# Fixture guard: the untransformed report really does carry the placeholder links.
before="$(count_generic_links "$box/$REPORT_REL")"
if [[ "$before" -gt 0 ]]; then
  pass "acceptance/fixture-has-placeholder-links-before-apply"
else
  fail "acceptance/fixture-has-placeholder-links-before-apply" \
    "the fixture report must contain [[_COMMUNITY_Community N|...]] links or this test proves nothing"
fi

status="$(run_apply "$box" '{"0":"Checkout Flow","Community 1":"Auth Middleware","3":"Sync Worker","4":"Alpha Utils","5":"Beta Utils"}')"
assert_eq "acceptance/apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"

assert_eq "acceptance/report-has-zero-generic-community-links" "0" \
  "$(count_generic_links "$box/$REPORT_REL")" \
  "remaining: [$(grep -n '_COMMUNITY_Community [0-9]' "$box/$REPORT_REL" | head -n 5 | tr '\n' '/')]"

# The hub list must now point at the real names, not just the detail headings.
assert_grep "acceptance/hub-link-rewritten-to-new-name" '[[_COMMUNITY_Checkout Flow|Checkout Flow]]' "$box/$REPORT_REL"
assert_grep "acceptance/heading-less-community-link-rewritten" '[[_COMMUNITY_Sync Worker|Sync Worker]]' "$box/$REPORT_REL"
assert_grep "acceptance/inline-neighbor-link-rewritten" '[[_COMMUNITY_Auth Middleware|Auth Middleware]]' "$box/$REPORT_REL"
assert_grep "acceptance/preserved-hub-link-untouched" '[[_COMMUNITY_Payments Core|Payments Core]]' "$box/$REPORT_REL"

status="$(run_stubs "$box")"
assert_eq "acceptance/stub-regeneration-exit-0" "0" "$status" "stderr: [$(cat "$box/stubs.err")]"

COMM_DIR="$box/vault/graphify/demo/communities"
generic_stubs="$(find "$COMM_DIR" -maxdepth 1 -name '_COMMUNITY_Community *.md' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "acceptance/no-generic-community-stub-files" "0" "$generic_stubs" \
  "found: [$(find "$COMM_DIR" -maxdepth 1 -name '_COMMUNITY_Community *.md' 2>/dev/null | tr '\n' ' ')]"

if [[ -f "$COMM_DIR/_COMMUNITY_Checkout Flow.md" ]]; then
  pass "acceptance/named-stub-exists"
else
  fail "acceptance/named-stub-exists" "expected a stub for the renamed community" \
    "dir: [$(ls "$COMM_DIR" 2>/dev/null | tr '\n' ' ')]"
fi

# --- E2. idempotence: a second apply+rebuild keeps the report clean ---------
status="$(run_apply "$box" '{"0":"Checkout Flow","1":"Auth Middleware","3":"Sync Worker","4":"Alpha Utils","5":"Beta Utils"}')"
assert_eq "acceptance/second-apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "acceptance/second-apply-still-zero-generic-links" "0" \
  "$(count_generic_links "$box/$REPORT_REL")"
status="$(run_stubs "$box")"
generic_stubs="$(find "$COMM_DIR" -maxdepth 1 -name '_COMMUNITY_Community *.md' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "acceptance/second-rebuild-no-generic-stubs" "0" "$generic_stubs"

# --- E3. no report at all => generated fresh, still no generic links --------
box="$(new_box)"
rm -f "$box/$REPORT_REL"
status="$(run_apply "$box" '{"0":"Checkout Flow","1":"Auth Middleware","2":"Payments Core","3":"Sync Worker","4":"Alpha Utils","5":"Beta Utils"}')"
assert_eq "generated-report/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "generated-report/zero-generic-community-links" "0" \
  "$(count_generic_links "$box/$REPORT_REL")"
status="$(run_stubs "$box")"
generic_stubs="$(find "$box/vault/graphify/demo/communities" -maxdepth 1 -name '_COMMUNITY_Community *.md' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "generated-report/no-generic-stubs" "0" "$generic_stubs"

# ================================================================= PART F ===
# INNOV-274 — "what counts as a named label" and "when may an incoming report
# replace an existing one" are ONE module (brain/bin/label-guard.mjs), used by
# both /brain:label (here) and /brain:save (sync-graph.sh). These assertions pin
# the agreement between the two callers, and the one place they deliberately
# differ.

echo "--- F. shared label-guard module agreement (INNOV-274) ---"

GUARD="$REPO_ROOT/brain/bin/label-guard.mjs"

guard_count() { # report_file -> integer
  node "$(to_native "$GUARD")" --count "$(to_native "$1")" 2>/dev/null
}

# Number of ids --digest reports as preserved.
digest_preserved_count() { # box -> integer
  jexpr "$1/digest.json" 'Object.keys(d[0].preserved).length'
}

# --- F1. both callers agree: 1 human label among generic headings -----------
box="$(new_box)"
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
assert_eq "shared/module-counts-the-single-human-label" "1" "$(guard_count "$box/$REPORT_REL")"
assert_eq "shared/digest-preserves-exactly-what-module-counts" \
  "$(guard_count "$box/$REPORT_REL")" "$(digest_preserved_count "$box")" \
  "digest: [$(head -c 400 "$box/digest.json")]"

# --- F2. same fixture, one MORE non-generic label => both counts move together
box="$(new_box)"
write_mirror "$box" "Hand Written Name"
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
assert_eq "shared/module-counts-two-named-labels" "2" "$(guard_count "$box/$REPORT_REL")"
assert_eq "shared/callers-agree-with-a-second-named-label" \
  "$(guard_count "$box/$REPORT_REL")" "$(digest_preserved_count "$box")"
# ...and that provenance-absent label is preserved through an --apply that tries
# to rename it (the INNOV-263 backward-compatible reading, re-asserted here
# because the shared module now owns the "is it a name at all?" half of it).
status="$(run_apply "$box" '{"0":"Should Not Win","1":"Auth Middleware"}')"
assert_grep "shared/provenance-absent-label-still-preserved" \
  '### Community 0 - "Hand Written Name"' "$box/$REPORT_REL"

# --- F3. the deliberate asymmetry ------------------------------------------
# A derived filler name IS a named label to the module (so /brain:save's copy
# guard protects it from a generic rebuild), yet /brain:label may still re-name
# it, because provenance says this script invented it. Both facts at once.
box="$(new_box)"
status="$(run_apply "$box" '{"0":"Checkout Flow"}')"
assert_eq "shared/run1-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
# 6 communities, all named after run 1 (agent + preserved + derived filler).
assert_eq "shared/derived-filler-counts-as-named-to-the-guard" "6" \
  "$(guard_count "$box/$REPORT_REL")" \
  "report: [$(cat "$box/$REPORT_REL")]"
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
assert_eq "shared/derived-filler-is-still-renamable-by-label" "true" \
  "$(jexpr "$box/digest.json" "Object.prototype.hasOwnProperty.call(d[0].labels_template,'1')")" \
  "digest: [$(head -c 600 "$box/digest.json")]"
assert_eq "shared/derived-filler-not-in-preserved" "false" \
  "$(jexpr "$box/digest.json" "Object.prototype.hasOwnProperty.call(d[0].preserved,'1')")"

# --- F4. write-time invariant: --apply never REDUCES the named count --------
# The same rule sync-graph.sh applies at copy time, applied here at write time.
box="$(new_box)"
before_named="$(guard_count "$box/$REPORT_REL")"
status="$(run_apply "$box" '{"0":"Checkout Flow","1":"Auth Middleware"}')"
assert_eq "shared/apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
after_named="$(guard_count "$box/$REPORT_REL")"
if [[ "$after_named" -ge "$before_named" ]]; then
  pass "shared/apply-never-reduces-named-count"
else
  fail "shared/apply-never-reduces-named-count" \
    "named labels went DOWN across --apply: before [$before_named] after [$after_named]" \
    "report: [$(cat "$box/$REPORT_REL")]"
fi
# A fully-named mirror must survive: rerunning --apply with no usable labels
# still leaves every existing name in place (this is the /brain:label-side twin
# of integration/regression-440-named-not-clobbered-by-30-named).
fully_named="$(guard_count "$box/$REPORT_REL")"
status="$(run_apply "$box" '{"0":"Checkout Flow"}')"
assert_eq "shared/fully-named-mirror-survives-a-thin-labels-file" \
  "$fully_named" "$(guard_count "$box/$REPORT_REL")" \
  "exit: $status" "stderr: [$(cat "$box/err.txt")]"

# --- F5. INNOV-397: path-derived headings are NOT names ---------------------
# 2026-10-12 sports-management: a resync report of file-path labels outscored 76
# agent names and the guard let it overwrite them.
assert_eq "shared/path-derived-labels-are-unnamed" \
  "false false false false true true true true true" \
  "$(GUARD_URL="$(to_native "$GUARD")" node --input-type=module -e "
    const { pathToFileURL } = await import('node:url');
    const { isNamedLabel } = await import(pathToFileURL(process.env.GUARD_URL).href);
    console.log(['foo/bar.ts', 'app/api/-param-id-/route.ts', 'Community 12', 'photo-service.ts',
      'Reservation checkout flow', 'Offline Sync / Tab Charging', 'page & related (9)', 'HTTP/2.0', 'Configure -param- Routes'].map(isNamedLabel).join(' '));
  ")"
f5_reports() { # dir eol
  {
    printf '# Graph Report\n\n## Communities\n'
    printf '### Community 0 - "Reservation Checkout Flow"\nNodes (2): a, b\n\n'
    printf '### Community 1 - "Stripe Webhook Handlers"\nNodes (2): c, d\n\n'
    printf '### Community 2 - "Community 2"\nNodes (2): e, f\n'
  } >"$1/existing.md"
  {
    printf '# Graph Report\n\n## Communities\n'
    printf '### Community 0 - "components/checkout.tsx"\nNodes (2): a, b\n\n'
    printf '### Community 1 - "app/api/-param-id-/route.ts"\nNodes (2): c, d\n\n'
    printf '### Community 2 - "photo-service.ts"\nNodes (2): e, f\n\n'
    printf '### Community 3 - "(sub-pages)/layout.tsx"\nNodes (2): g, h\n'
  } >"$1/incoming.md"
  if [[ "$2" == crlf ]]; then sed -i 's/\r*$/\r/' "$1/existing.md" "$1/incoming.md"; fi
}
for eol in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  f5_reports "$box" "$eol"
  assert_eq "shared/all-derived-report-counts-0-$eol" "0" "$(guard_count "$box/incoming.md")"
  rc=0
  out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/existing.md")" "$(to_native "$box/incoming.md")")" || rc=$?
  assert_eq "shared/derived-report-may-not-replace-named-$eol" "refuse 2 0 rc=10" "$out rc=$rc"
done

# ================================================================= PART G ===
# INNOV-2xx — staleness is CLUSTER IDENTITY, not name genericness.
#
# graphify re-mints community ids on every rebuild, so a report can be fully
# non-generic while every name describes a cluster that no longer exists.
# Measured 2026-08-19: a mirror whose report had 470 headings against 185
# graph.json communities, 285 of them naming ids absent from graph.json, and
# community 34 named "route.test & related (3)" while holding an entirely
# different node set. The old "generic name => needs labeling" test called that
# state fully labeled, so /brain:label reported "already labeled, 0 batches" —
# the remedy its own guard prescribes was a guaranteed no-op.
#
# Contract: a heading whose id is absent from graph.json is stale; a heading
# whose stated members overlap graph.json's members for that id below the
# threshold is stale. Stale ids are NOT preserved and DO appear in the work
# order. A genuinely current non-generic label is still never overwritten.

echo "--- G. stale-cluster detection (id/member drift) ---"

# Every graph id carries a non-generic heading, but the member lists belong to
# a previous clustering; ids 90/91 are headings for communities that no longer
# exist at all. Nothing here is generic, so the old check saw "nothing to do".
write_stale_mirror() { # box
  local dir="$1/vault/graphify/demo"
  mkdir -p "$dir"
  printf '%s\n' "$GRAPH_JSON" >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n'
    printf '## Summary\n- 10 nodes - 2 edges - 6 communities\n\n'
    printf '## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_Legacy Zero|Legacy Zero]]\n\n'
    printf '## Communities\n'
    local i
    for i in 0 1 2 3 4 5 90 91; do
      printf '### Community %s - "Legacy Cluster %s"\n' "$i" "$i"
      printf 'Cohesion: 0.04\n'
      printf 'Nodes (3): zz%s_1, zz%s_2, zz%s_3\n\n' "$i" "$i" "$i"
    done
  } >"$dir/demo-GRAPH_REPORT.md"
}

box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_stale_mirror "$box"

# Fixture guard: the report really is fully non-generic (8 named headings).
assert_eq "stale/fixture-is-fully-non-generic" "8" "$(guard_count "$box/$REPORT_REL")" \
  "report: [$(cat "$box/$REPORT_REL")]"

status="$(run_label "$box" --digest demo)"
assert_eq "stale/digest-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
cp "$box/out.txt" "$box/digest.json"

assert_eq "stale/work-order-is-not-empty" "true" \
  "$(jexpr "$box/digest.json" 'd[0].batches.length > 0 && d[0].batches[0].length > 0')" \
  "digest: [$(head -c 800 "$box/digest.json")]"
assert_eq "stale/every-drifted-id-is-namable" "0,1,2,3,4,5" \
  "$(jexpr "$box/digest.json" 'Object.keys(d[0].labels_template).map(Number).sort((a,b)=>a-b).join(",")')" \
  "digest: [$(head -c 800 "$box/digest.json")]"
assert_eq "stale/drifted-labels-not-counted-preserved" "0" \
  "$(jexpr "$box/digest.json" 'Object.keys(d[0].preserved).length')" \
  "digest: [$(head -c 800 "$box/digest.json")]"
assert_eq "stale/unmatched-stale-headings-are-reported" "0,1,2,3,4,5,90,91" \
  "$(jexpr "$box/digest.json" '(d[0].stale_headings||[]).map(Number).sort((a,b)=>a-b).join(",")')" \
  "digest: [$(head -c 800 "$box/digest.json")]"

# ...and --apply actually re-names them (the stale label is gone).
status="$(run_apply "$box" '{"0":"Checkout Flow","1":"Auth Middleware","2":"Payments Core","3":"Sync Worker","4":"Alpha Utils","5":"Beta Utils"}')"
assert_eq "stale/apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "stale/stale-heading-renamed" '### Community 0 - "Checkout Flow"' "$box/$REPORT_REL" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_not_grep "stale/stale-label-gone" 'Legacy Cluster 0' "$box/$REPORT_REL"

# ...and run two must be idempotent: a heading renamed out of staleness must
# carry the CURRENT member list, or the next digest re-flags it forever.
status="$(run_label "$box" --digest demo)"
assert_eq "stale/run2-digest-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
cp "$box/out.txt" "$box/digest2.json"
assert_eq "stale/run2-fresh-label-preserved" "Checkout Flow" \
  "$(jexpr "$box/digest2.json" "d[0].preserved['0']")" \
  "digest: [$(head -c 800 "$box/digest2.json")]" "report: [$(cat "$box/$REPORT_REL")]"
assert_eq "stale/run2-work-order-empty" "0" \
  "$(jexpr "$box/digest2.json" 'd[0].batches.length + Object.keys(d[0].labels_template).length')" \
  "digest: [$(head -c 800 "$box/digest2.json")]"
# SPO-345: --apply deletes the orphan headings, so run two reports none.
assert_eq "stale/run2-absent-headings-removed-by-apply" "" \
  "$(jexpr "$box/digest2.json" '(d[0].stale_headings||[]).map(Number).sort((a,b)=>a-b).join(",")')"

# --- G2. a CURRENT non-generic label is still never overwritten -------------
# Same hard rule as before: the fixture mirror's members match graph.json, so
# "Payments Core" is current, not stale, and survives an --apply that renames it.
box="$(new_box)"
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
assert_eq "stale/current-label-still-preserved" "Payments Core" \
  "$(jexpr "$box/digest.json" "d[0].preserved['2']")" \
  "digest: [$(head -c 600 "$box/digest.json")]"
assert_eq "stale/current-mirror-has-no-stale-headings" "" \
  "$(jexpr "$box/digest.json" '(d[0].stale_headings||[]).join(",")')"
status="$(run_apply "$box" '{"2":"Should Not Win","1":"Auth Middleware"}')"
assert_grep "stale/current-label-survives-apply" '### Community 2 - "Payments Core"' "$box/$REPORT_REL"
assert_not_grep "stale/current-label-not-clobbered" "Should Not Win" "$box/$REPORT_REL"

# ================================================================= PART H ===
# SPO-345 — --apply never REMOVED a heading whose id graph.json no longer has.
#   --digest listed them as stale_headings, but transformReport only visited
#   live ids, so `### Community 108 - "..."` survived every run as a confident
#   valid heading (285 of 470 on the measured mirror). Contract: orphan blocks
#   are deleted, link entries pointing only at an orphan label are dropped, the
#   `## Communities (N total, ...)` count is restated over live ids, every live
#   block is byte-identical, and the INNOV-274 write guard (now counted over
#   live ids only) does not refuse the write.
# SPO-346 — every run that appended anything minted a fresh
#   `## Additional communities (labeled vault-side)` header (1→2 observed).
#   Contract: exactly one header, new entries go under the existing one.

echo "--- H. stale headings removed / Additional section deduped (SPO-345, SPO-346) ---"

ADDL_HEADER='## Additional communities (labeled vault-side)'

# Live ids 0..5 all current and named; 100 and 108 are headings (and hub links)
# for communities graph.json no longer has. "Old Gone" is linked only by 108.
write_orphan_mirror() { # box
  local dir="$1/vault/graphify/demo"
  mkdir -p "$dir"
  printf '%s\n' "$GRAPH_JSON" >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n'
    printf '## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_Checkout Flow|Checkout Flow]]\n'
    printf -- '- [[_COMMUNITY_Payments Core|Payments Core]]\n'
    printf -- '- [[_COMMUNITY_Legacy Hundred|Legacy Hundred]]\n'
    printf -- '- [[_COMMUNITY_Old Gone|Old Gone]]\n\n'
    printf '## Communities (8 total, 0 thin omitted)\n'
    printf '### Community 0 - "Checkout Flow"\nNodes (3): a, b, c\n\n'
    printf '### Community 1 - "Auth Middleware"\nNodes (2): d, e\n\n'
    printf '### Community 2 - "Payments Core"\nCohesion: 0.5\nNodes (2): f, g\nNeighbors: [[_COMMUNITY_Checkout Flow|Checkout Flow]]\n\n'
    printf '### Community 100 - "Legacy Hundred"\nNodes (2): zz1, zz2\n\n'
    printf '### Community 3 - "Sync Worker"\nNodes (1): h\n\n'
    printf '### Community 4 - "Alpha Utils"\nNodes (1): i\n\n'
    printf '### Community 5 - "Beta Utils"\nNodes (1): j\n\n'
    printf '### Community 108 - "Old Gone"\nNodes (1): zz3\n'
  } >"$dir/demo-GRAPH_REPORT.md"
}

block_of() { # report id -> the heading block for that id (heading .. before next heading)
  awk -v id="$2" '/^### Community /{p=($0 ~ "^### Community " id " - ")} /^## /{p=0} p' "$1"
}

box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_orphan_mirror "$box"
block2_before="$(block_of "$box/$REPORT_REL" 2)"
status="$(run_apply "$box" '{"0":"Checkout Flow"}')"
assert_eq "orphan/apply-exit-0-guard-does-not-trip" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_not_grep "orphan/heading-100-removed" '### Community 100 - ' "$box/$REPORT_REL" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_not_grep "orphan/heading-108-removed" '### Community 108 - ' "$box/$REPORT_REL"
assert_not_grep "orphan/orphan-member-line-removed" 'zz1, zz2' "$box/$REPORT_REL"
assert_grep "orphan/summary-line-names-removed-ids" 'removed 2 stale heading(s): 100,108' "$box/out.txt" \
  "stdout: [$(cat "$box/out.txt")]"
assert_grep "orphan/header-count-restated-over-live-ids" '## Communities (6 total, 0 thin omitted)' "$box/$REPORT_REL"
assert_eq "orphan/live-block-byte-identical" "$block2_before" "$(block_of "$box/$REPORT_REL" 2)"
for i in 0 1 3 4 5; do
  assert_grep "orphan/live-heading-$i-intact" "### Community $i - " "$box/$REPORT_REL"
done
# (c) link list: orphan-only labels gone, live ones intact.
assert_not_grep "orphan/link-to-orphan-label-removed" '[[_COMMUNITY_Old Gone|Old Gone]]' "$box/$REPORT_REL"
assert_not_grep "orphan/link-to-other-orphan-label-removed" '[[_COMMUNITY_Legacy Hundred|Legacy Hundred]]' "$box/$REPORT_REL"
assert_grep "orphan/live-hub-link-intact" '- [[_COMMUNITY_Payments Core|Payments Core]]' "$box/$REPORT_REL"
assert_grep "orphan/live-inline-link-intact" 'Neighbors: [[_COMMUNITY_Checkout Flow|Checkout Flow]]' "$box/$REPORT_REL"
# Idempotent: a second digest sees nothing stale.
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/digest.json"
assert_eq "orphan/run2-digest-no-stale-headings" "" \
  "$(jexpr "$box/digest.json" '(d[0].stale_headings||[]).join(",")')"

# --- H2. SPO-346: one Additional header across two appending runs ----------
box="$(new_box)"
status="$(run_apply "$box" '{"0":"Checkout Flow","1":"Auth Middleware","3":"Sync Worker","4":"Alpha Utils","5":"Beta Utils"}')"
assert_eq "additional/run1-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "additional/run1-one-header" "1" "$(grep -cF -- "$ADDL_HEADER" "$box/$REPORT_REL")"
# A rebuild minted a new thin community 6 with no heading yet.
node -e '
const fs=require("fs"),p=process.argv[1],g=JSON.parse(fs.readFileSync(p,"utf8"));
g.nodes.push({id:"k",label:"k",community:6,source_file:"src/c/new.ts"});
fs.writeFileSync(p,JSON.stringify(g));' "$(to_native "$box/vault/graphify/demo/graph.json")"
status="$(run_apply "$box" '{"6":"New Thing"}')"
assert_eq "additional/run2-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "additional/run2-still-one-header" "1" "$(grep -cF -- "$ADDL_HEADER" "$box/$REPORT_REL")" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_grep "additional/run2-new-entry-appended" '### Community 6 - "New Thing"' "$box/$REPORT_REL"
assert_grep "additional/run1-entries-survive" '### Community 3 - "Sync Worker"' "$box/$REPORT_REL"
# Third run against a CRLF report: core.autocrlf=true hands --apply `\r\n`
# endings on a vault checkout, and a `\n<header>\n` predicate misses the
# existing header (observed on the first real SPO-345 run: 1 -> 2 headers).
node -e '
const fs=require("fs"),p=process.argv[1];
fs.writeFileSync(p,fs.readFileSync(p,"utf8").replace(/\r?\n/g,"\r\n"));' "$(to_native "$box/$REPORT_REL")"
node -e '
const fs=require("fs"),p=process.argv[1],g=JSON.parse(fs.readFileSync(p,"utf8"));
g.nodes.push({id:"m",label:"m",community:7,source_file:"src/c/crlf.ts"});
fs.writeFileSync(p,JSON.stringify(g));' "$(to_native "$box/vault/graphify/demo/graph.json")"
status="$(run_apply "$box" '{"7":"CRLF Thing"}')"
assert_eq "additional/run3-crlf-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "additional/run3-crlf-still-one-header" "1" "$(grep -cF -- "$ADDL_HEADER" "$box/$REPORT_REL")" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_grep "additional/run3-crlf-new-entry-appended" '### Community 7 - "CRLF Thing"' "$box/$REPORT_REL"

# ================================================================= PART I ===
# SPO-347 — re-minted community ids must not clobber existing names.
#
# graphify re-mints ids on every resync, so a fully-named report can wake up
# with its names sitting under ids that now denote DIFFERENT clusters. The old
# --digest preserved a name only when its heading id still matched graph.json
# membership, so displaced names landed in batches as "unlabeled" and --apply
# overwrote them (2026-08-22 repro: 25 named -> 9 preserved, 16 clobbered).
# Contract: a displaced name is matched to the live cluster that still holds
# its stated members (member overlap, same rule as isStale) and preserved at
# its NEW id; only names with no surviving cluster enter the work order, and
# they are listed in stale_headings. Fixtures run in LF *and* CRLF variants —
# the vault is autocrlf and LF-only fixtures gave a false green before
# (SPO-346).

echo "--- I. re-minted ids: names remap by member overlap (SPO-347) ---"

# graph.json AFTER a resync re-minted ids: the "Checkout Flow" cluster (a,b,c)
# moved 10->11, "Auth Middleware" (d,e) moved 11->12; "Payments Core" kept id 0;
# 13 is brand new; old heading 99's members have no surviving cluster.
REMINT_GRAPH='{"nodes":[
  {"id":"f","label":"f","community":0,"source_file":"src/pay/core.ts"},
  {"id":"g","label":"g","community":0,"source_file":"src/pay/core.ts"},
  {"id":"a","label":"a","community":11,"source_file":"src/checkout/flow.ts"},
  {"id":"b","label":"b","community":11,"source_file":"src/checkout/flow.ts"},
  {"id":"c","label":"c","community":11,"source_file":"src/checkout/flow.ts"},
  {"id":"d","label":"d","community":12,"source_file":"src/auth/mw.ts"},
  {"id":"e","label":"e","community":12,"source_file":"src/auth/mw.ts"},
  {"id":"x","label":"x","community":13,"source_file":"src/new/thing.ts"},
  {"id":"y","label":"y","community":13,"source_file":"src/new/thing.ts"}
],"links":[]}'

write_remint_mirror() { # box [crlf]
  local dir="$1/vault/graphify/demo"
  mkdir -p "$dir"
  printf '%s\n' "$REMINT_GRAPH" >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n'
    printf '## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_Payments Core|Payments Core]]\n'
    printf -- '- [[_COMMUNITY_Checkout Flow|Checkout Flow]]\n'
    printf -- '- [[_COMMUNITY_Auth Middleware|Auth Middleware]]\n\n'
    printf '## Communities (4 total, 0 thin omitted)\n'
    printf '### Community 0 - "Payments Core"\nNodes (2): f, g\n\n'
    printf '### Community 10 - "Checkout Flow"\nNodes (3): a, b, c\n\n'
    printf '### Community 11 - "Auth Middleware"\nNodes (2): d, e\n\n'
    printf '### Community 99 - "Totally Gone"\nNodes (2): q1, q2\n'
  } >"$dir/demo-GRAPH_REPORT.md"
  # CRLF variant: the vault checks reports out with autocrlf (SPO-346 lesson).
  if [[ "${2:-}" == crlf ]]; then sed -i 's/\r*$/\r/' "$dir/demo-GRAPH_REPORT.md"; fi
}

run_remint_suite() { # variant-tag [crlf]
  local tag="$1" crlf="${2:-}" box status
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_remint_mirror "$box" "$crlf"

  # --- digest: displaced names preserved at their NEW ids ---------------------
  status="$(run_label "$box" --digest demo)"
  assert_eq "remint-$tag/digest-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "remint-$tag/name-remapped-10-to-11" "Checkout Flow" \
    "$(jexpr "$box/digest.json" "d[0].preserved['11']")" \
    "digest: [$(head -c 800 "$box/digest.json")]"
  assert_eq "remint-$tag/name-remapped-11-to-12" "Auth Middleware" \
    "$(jexpr "$box/digest.json" "d[0].preserved['12']")"
  assert_eq "remint-$tag/in-place-name-still-preserved" "Payments Core" \
    "$(jexpr "$box/digest.json" "d[0].preserved['0']")"
  assert_eq "remint-$tag/remapped-records-old-id" "10" \
    "$(jexpr "$box/digest.json" "d[0].remapped['11'].from")"
  assert_eq "remint-$tag/only-truly-new-cluster-in-work-order" "13" \
    "$(jexpr "$box/digest.json" 'Object.keys(d[0].labels_template).join(",")')" \
    "digest: [$(head -c 800 "$box/digest.json")]"
  assert_eq "remint-$tag/unmatched-old-heading-listed-stale" "99" \
    "$(jexpr "$box/digest.json" '(d[0].stale_headings||[]).join(",")')"

  # --- apply: no existing name is renamed; headings move to the new ids -------
  status="$(run_apply "$box" '{"13":"Fresh Cluster"}')"
  assert_eq "remint-$tag/apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "remint-$tag/name-lands-at-new-id-11" '### Community 11 - "Checkout Flow"' "$box/$REPORT_REL" \
    "report: [$(cat "$box/$REPORT_REL")]"
  assert_grep "remint-$tag/name-lands-at-new-id-12" '### Community 12 - "Auth Middleware"' "$box/$REPORT_REL"
  assert_grep "remint-$tag/in-place-heading-untouched" '### Community 0 - "Payments Core"' "$box/$REPORT_REL"
  assert_grep "remint-$tag/new-cluster-gets-agent-name" '### Community 13 - "Fresh Cluster"' "$box/$REPORT_REL"
  assert_not_grep "remint-$tag/old-heading-10-removed" '### Community 10 - ' "$box/$REPORT_REL"
  assert_not_grep "remint-$tag/unmatched-old-heading-removed" 'Totally Gone' "$box/$REPORT_REL"
  # Link entries keep pointing at the surviving names (keepLinkNames path).
  assert_grep "remint-$tag/hub-link-to-remapped-name-survives" '- [[_COMMUNITY_Checkout Flow|Checkout Flow]]' "$box/$REPORT_REL"
  assert_grep "remint-$tag/hub-link-to-other-remapped-name-survives" '- [[_COMMUNITY_Auth Middleware|Auth Middleware]]' "$box/$REPORT_REL"
  # The remapped heading's member line is refreshed to the CURRENT cluster.
  assert_grep "remint-$tag/remapped-heading-members-refreshed" 'Nodes (3): a, b, c' "$box/$REPORT_REL"

  # --- run 2 digest: fully idempotent ----------------------------------------
  status="$(run_label "$box" --digest demo)"
  cp "$box/out.txt" "$box/digest2.json"
  assert_eq "remint-$tag/run2-all-preserved" "4" \
    "$(jexpr "$box/digest2.json" 'Object.keys(d[0].preserved).length')" \
    "digest: [$(head -c 800 "$box/digest2.json")]" "report: [$(cat "$box/$REPORT_REL")]"
  assert_eq "remint-$tag/run2-work-order-empty" "0" \
    "$(jexpr "$box/digest2.json" 'd[0].batches.length + Object.keys(d[0].labels_template).length')"
  assert_eq "remint-$tag/run2-no-stale-headings" "" \
    "$(jexpr "$box/digest2.json" '(d[0].stale_headings||[]).join(",")')"
}

run_remint_suite lf
run_remint_suite crlf crlf

# CRLF write hygiene: the refreshed member line under the remapped heading must
# keep its CRLF ending, not desync the report into mixed endings at that line.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_remint_mirror "$box" crlf
status="$(run_apply "$box" '{"13":"Fresh Cluster"}')"
# Byte-exact via node: Git Bash grep/command-substitution CR handling is not
# trustworthy for asserting a literal \r (the SPO-346 false-green lesson).
if node -e 'const t=require("fs").readFileSync(process.argv[1],"utf8");process.exit(/Nodes \(3\): a, b, c\r\n/.test(t)?0:1)' "$(to_native "$box/$REPORT_REL")"; then
  pass "remint-crlf/refreshed-member-line-keeps-crlf"
else
  fail "remint-crlf/refreshed-member-line-keeps-crlf" \
    "expected the rewritten member line to end with CRLF" \
    "line: [$(grep -n 'Nodes (3): a, b, c' "$box/$REPORT_REL" | head -n 1)]"
fi

# --- I2. remap-only apply: an EMPTY labels file is legitimate when every -----
# displaced name found its re-minted id (nothing left for the agent to name).
# Without this carve-out the INNOV-263 zero-match banner would exit 2 and the
# remap could never land on a mirror with no genuinely-new communities.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_remint_mirror "$box"
status="$(run_apply "$box" '{}')"
assert_eq "remap-only/empty-labels-file-applies" "0" "$status" \
  "stdout: [$(cat "$box/out.txt")]" "stderr: [$(cat "$box/err.txt")]"
assert_grep "remap-only/name-moved-to-new-id" '### Community 11 - "Checkout Flow"' "$box/$REPORT_REL" \
  "report: [$(cat "$box/$REPORT_REL")]"
assert_grep "remap-only/says-what-it-did" 'remap-only apply' "$box/err.txt"
# ...but a MIS-KEYED labels file (has keys, none match) still fails loudly even
# when a remap exists: keys that match nothing are a mistake, never an intent.
cp "$box/$REPORT_REL" "$box/report.before2"
status="$(run_apply "$box" '{"cluster 11":"Nope"}')"
assert_ne "remap-only/mis-keyed-file-still-fails" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_files_identical "remap-only/mis-keyed-file-writes-nothing" "$box/report.before2" "$box/$REPORT_REL"

# ================================================================= PART J ===
# SPO-355 — member-overlap rename protection must never bind a renamed
# community to a filename that belongs to a DIFFERENT live community.
#
# Repro (2026-08-24, 0.2.40): after ids re-minted and a relabel via the SPO-347
# remap, community 9 (now "Label Guard") matched old id 9's occupant's stub
# `_COMMUNITY_Eval Runner.md` by member overlap and took that NAME as its
# filename — while live community 10 IS "Eval Runner". One of the two then got
# a collision suffix (`_COMMUNITY_Eval Runner (2).md`). Contract: a community
# whose current label is X gets `_COMMUNITY_X.md`; a matched old identity
# survives only in `aliases:`; no ` (N)` suffix is ever minted by binding to
# another live community's name. Fixtures run in LF *and* CRLF variants — the
# vault is autocrlf and LF-only fixtures gave a false green before (SPO-346).

echo "--- J. rename must not steal another live community's stub name (SPO-355) ---"

RENAME_GRAPH='{"nodes":[
  {"id":"lg1","label":"lg1","community":9,"source_file":"brain/bin/label-guard.mjs"},
  {"id":"lg2","label":"lg2","community":9,"source_file":"brain/bin/label-guard.mjs"},
  {"id":"lg3","label":"lg3","community":9,"source_file":"brain/bin/label-guard.mjs"},
  {"id":"er1","label":"er1","community":10,"source_file":"brain/bin/eval-runner.mjs"},
  {"id":"er2","label":"er2","community":10,"source_file":"brain/bin/eval-runner.mjs"},
  {"id":"er3","label":"er3","community":10,"source_file":"brain/bin/eval-runner.mjs"}
],"links":[]}'

write_rename_mirror() { # box
  local dir="$1/vault/graphify/demo"
  mkdir -p "$dir/communities"
  printf '%s\n' "$RENAME_GRAPH" >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n'
    printf '## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_Label Guard|Label Guard]]\n'
    printf -- '- [[_COMMUNITY_Eval Runner|Eval Runner]]\n\n'
    printf '## Communities (2 total, 0 thin omitted)\n'
    printf '### Community 9 - "Label Guard"\nNodes (3): lg1, lg2, lg3\n\n'
    printf '### Community 10 - "Eval Runner"\nNodes (3): er1, er2, er3\n'
  } >"$dir/demo-GRAPH_REPORT.md"
}

# A prior stub exactly as bin/build-community-notes.mjs writes them.
write_prior_stub() { # box fileBase heading members...
  local box="$1" base="$2" heading="$3"
  shift 3
  local f="$box/vault/graphify/demo/communities/$base.md"
  {
    printf -- '---\ngenerated: true\ngenerator: bin/build-community-notes.mjs\n'
    printf 'repo: demo\ncommunity_ids: [9]\nnode_count: %s\n' "$#"
    printf 'members:\n'
    local m
    for m in "$@"; do printf '  - "%s"\n' "$m"; done
    printf -- '---\n\n# %s\n\nstub body\n' "$heading"
  } >"$f"
}

run_rename_suite() { # variant-tag [crlf]
  local tag="$1" crlf="${2:-}" box status
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_rename_mirror "$box"
  # Old id 9's occupant was "Eval Runner"; its stub still holds what are now
  # community 9's ("Label Guard"'s) members. Live community 10's real identity
  # is a separate prior stub with 10's members.
  write_prior_stub "$box" "_COMMUNITY_Eval Runner" "Eval Runner" lg1 lg2 lg3
  # (only one prior stub can carry the bare name on disk; community 10 has no
  # prior identity here and must still end up owning `_COMMUNITY_Eval Runner.md`)
  if [[ "$crlf" == crlf ]]; then
    sed -i 's/\r*$/\r/' "$box/vault/graphify/demo/communities/_COMMUNITY_Eval Runner.md"
    sed -i 's/\r*$/\r/' "$box/vault/graphify/demo/demo-GRAPH_REPORT.md"
  fi

  status="$(run_stubs "$box")"
  assert_eq "rename-$tag/stubs-exit-0" "0" "$status" "stderr: [$(cat "$box/stubs.err")]"
  local cdir="$box/vault/graphify/demo/communities"
  if [[ -f "$cdir/_COMMUNITY_Label Guard.md" ]]; then
    pass "rename-$tag/current-label-owns-the-filename"
  else
    fail "rename-$tag/current-label-owns-the-filename" \
      "expected _COMMUNITY_Label Guard.md" "dir: [$(ls "$cdir" 2>/dev/null | tr '\n' ' ')]"
  fi
  assert_grep "rename-$tag/label-guard-stub-is-community-9" 'community_ids: [9]' \
    "$cdir/_COMMUNITY_Label Guard.md"
  assert_grep "rename-$tag/old-name-survives-as-alias" '"_COMMUNITY_Eval Runner"' \
    "$cdir/_COMMUNITY_Label Guard.md" \
    "stub: [$(head -c 400 "$cdir/_COMMUNITY_Label Guard.md" 2>/dev/null)]"
  if [[ -f "$cdir/_COMMUNITY_Eval Runner.md" ]]; then
    pass "rename-$tag/live-eval-runner-keeps-its-own-filename"
  else
    fail "rename-$tag/live-eval-runner-keeps-its-own-filename" \
      "expected _COMMUNITY_Eval Runner.md for community 10" \
      "dir: [$(ls "$cdir" 2>/dev/null | tr '\n' ' ')]"
  fi
  assert_grep "rename-$tag/eval-runner-stub-is-community-10" 'community_ids: [10]' \
    "$cdir/_COMMUNITY_Eval Runner.md"
  local suffixed
  suffixed="$(find "$cdir" -maxdepth 1 -name '* ([0-9]*).md' 2>/dev/null | wc -l | tr -d ' ')"
  assert_eq "rename-$tag/no-collision-suffixed-stub" "0" "$suffixed" \
    "found: [$(find "$cdir" -maxdepth 1 -name '* ([0-9]*).md' 2>/dev/null | tr '\n' ' ')]"
}

run_rename_suite lf
run_rename_suite crlf crlf

# --- J2. an already-compounded vault heals: the ` (2)` artifact of the buggy --
# binding must not survive a rebuild just because no live community owns the
# suffixed name verbatim.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_rename_mirror "$box"
write_prior_stub "$box" "_COMMUNITY_Eval Runner (2)" "Label Guard" lg1 lg2 lg3
write_prior_stub "$box" "_COMMUNITY_Eval Runner" "Eval Runner" er1 er2 er3
status="$(run_stubs "$box")"
assert_eq "rename-heal/stubs-exit-0" "0" "$status" "stderr: [$(cat "$box/stubs.err")]"
cdir="$box/vault/graphify/demo/communities"
if [[ -f "$cdir/_COMMUNITY_Label Guard.md" ]]; then
  pass "rename-heal/suffixed-artifact-renamed-to-current-label"
else
  fail "rename-heal/suffixed-artifact-renamed-to-current-label" \
    "expected _COMMUNITY_Label Guard.md" "dir: [$(ls "$cdir" 2>/dev/null | tr '\n' ' ')]"
fi
assert_grep "rename-heal/eval-runner-still-community-10" 'community_ids: [10]' \
  "$cdir/_COMMUNITY_Eval Runner.md"
suffixed="$(find "$cdir" -maxdepth 1 -name '* ([0-9]*).md' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "rename-heal/no-suffixed-stub-survives" "0" "$suffixed" \
  "found: [$(find "$cdir" -maxdepth 1 -name '* ([0-9]*).md' 2>/dev/null | tr '\n' ' ')]"

# ================================================================= PART K ===
# INNOV-346: a kept name is re-checked against its cluster's CURRENT members on
# every digest. Three ways a name stopped describing its cluster while the old
# 12-member-sample containment rule kept calling it current:
#   K1 a path-derived name whose file is no longer in the cluster;
#   K2 a cluster that lost most of its members while its sample survived;
#   K3 a name remapped step by step (each step >= 0.5 of the last, refreshed
#      sample) until it sat on an unrelated cluster — the anchor recorded at
#      naming time is what stops that ratchet.
# K4 is the sync-time half: --reconcile moves names to re-minted ids and
# demotes the ones that describe nothing, before stubs are regenerated.

echo "--- K. kept names re-checked against current members (INNOV-346) ---"

crlf_if() { if [[ "${2:-}" == crlf ]]; then sed -i 's/\r*$/\r/' "$1"; fi; }

# n1..n$1 as a comma list
seq_list() { local i out=""; for ((i = 1; i <= $1; i++)); do out="$out${out:+, }$2$i"; done; printf '%s' "$out"; }
cnode() { printf '{"id":"%s","label":"%s","community":%d,"source_file":"%s"}' "$1" "$1" "$2" "$3"; }
seq_nodes() { # count prefix community file
  local i sep=""
  for ((i = 1; i <= $1; i++)); do
    printf '%s{"id":"%s%d","label":"%s%d","community":%d,"source_file":"%s"}' "$sep" "$2" "$i" "$2" "$i" "$3" "$4"
    sep=","
  done
}

run_recheck_suite() { # tag [crlf]
  local tag="$1" crlf="${2:-}" box dir status
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  dir="$box/vault/graphify/demo"
  mkdir -p "$dir"
  # 0: path name, its file gone (members now from app/help).
  # 1: path name, its file still present (control).
  # 2: 30 named nodes shrank to the 12 the report sampled.
  # 3: 30 named nodes, all still there (control).
  {
    printf '{"nodes":['
    printf '{"id":"p1","label":"p1","community":0,"source_file":"app/help/_components/a.tsx"},'
    printf '{"id":"p2","label":"p2","community":0,"source_file":"app/help/_components/b.tsx"},'
    printf '{"id":"l1","label":"l1","community":1,"source_file":"src/live/file.ts"},'
    printf '{"id":"l2","label":"l2","community":1,"source_file":"src/live/file.ts"},'
    seq_nodes 12 s 2 src/shrunk.ts; printf ','
    seq_nodes 30 k 3 src/kept.ts
    printf '],"links":[]}\n'
  } >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n## Communities\n'
    printf '### Community 0 - "docs/ARCHITECTURE_MAP.md"\nNodes (2): p1, p2\n\n'
    printf '### Community 1 - "src/live/file.ts"\nNodes (2): l1, l2\n\n'
    printf '### Community 2 - "Shrunk Cluster"\nNodes (30): %s (+18 more)\n\n' "$(seq_list 12 s)"
    printf '### Community 3 - "Kept Cluster"\nNodes (30): %s (+18 more)\n' "$(seq_list 12 k)"
  } >"$dir/demo-GRAPH_REPORT.md"
  crlf_if "$dir/demo-GRAPH_REPORT.md" "$crlf"

  status="$(run_label "$box" --digest demo)"
  assert_eq "recheck-$tag/digest-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  cp "$box/out.txt" "$box/d.json"
  assert_eq "recheck-$tag/path-name-without-its-file-goes-to-batches" "true|false" \
    "$(jexpr "$box/d.json" "('0' in d[0].labels_template)+'|'+('0' in d[0].preserved)")" \
    "digest: [$(head -c 900 "$box/d.json")]"
  # INNOV-397: a path label is graphify filler, not a name, so even with its
  # file still present it is offered for naming rather than preserved.
  assert_eq "recheck-$tag/path-name-with-its-file-goes-to-batches" "true|false" \
    "$(jexpr "$box/d.json" "('1' in d[0].labels_template)+'|'+('1' in d[0].preserved)")"
  assert_eq "recheck-$tag/shrunk-cluster-goes-to-batches" "true|false" \
    "$(jexpr "$box/d.json" "('2' in d[0].labels_template)+'|'+('2' in d[0].preserved)")"
  assert_eq "recheck-$tag/intact-cluster-kept" "Kept Cluster" \
    "$(jexpr "$box/d.json" "d[0].preserved['3']")"
}

run_recheck_suite lf
run_recheck_suite crlf crlf

# --- K3. the anchor: a name is checked against the members it was GIVEN for ---
anchor_graph() { # file c0-members-json-fragment
  printf '{"nodes":[%s],"links":[]}\n' "$2" >"$1"
}
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir"
anchor_graph "$dir/graph.json" "$(seq_nodes 4 a 0 src/alpha.ts)"
printf '# Graph Report - graphify/demo/graph.json\n\n## Communities\n### Community 0 - "Community 0"\nNodes (4): a1, a2, a3, a4\n' \
  >"$dir/demo-GRAPH_REPORT.md"
status="$(run_apply "$box" '{"0":"Alpha Cluster"}')"
assert_eq "anchor/apply-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "anchor/sidecar-records-members-for-the-name" "a1,a2,a3,a4" \
  "$(jexpr "$box/$SIDECAR_REL" "(d.anchors['alpha cluster']||[]).join(',')")" \
  "sidecar: [$(cat "$box/$SIDECAR_REL")]"
# Drift: only a1,a2 survive, joined by six strangers; and the report's sample
# line was refreshed to the new members (what a remap does to it), so the
# sample alone says "current".
anchor_graph "$dir/graph.json" "$(seq_nodes 2 a 0 src/alpha.ts),$(seq_nodes 6 z 0 src/zeta.ts)"
printf '# Graph Report - graphify/demo/graph.json\n\n## Communities\n### Community 0 - "Alpha Cluster"\nNodes (8): a1, a2, z1, z2, z3, z4, z5, z6\n' \
  >"$dir/demo-GRAPH_REPORT.md"
status="$(run_label "$box" --digest demo)"
cp "$box/out.txt" "$box/d.json"
assert_eq "anchor/drifted-name-goes-to-batches" "true|false" \
  "$(jexpr "$box/d.json" "('0' in d[0].labels_template)+'|'+('0' in d[0].preserved)")" \
  "digest: [$(head -c 900 "$box/d.json")]"
# Control: the same drift without the sidecar is invisible to the sample rule.
rm -f "$box/$SIDECAR_REL"
status="$(run_label "$box" --digest demo)"
assert_eq "anchor/control-without-anchor-sample-rule-keeps-it" "Alpha Cluster" \
  "$(jexpr "$box/out.txt" "d[0].preserved['0']")"

# --- K4. --reconcile: move names to re-minted ids, demote the rest ---------
write_reconcile_mirror() { # box [crlf]
  local dir="$1/vault/graphify/demo"
  mkdir -p "$dir"
  # Alpha's members now sit at id 2, Beta's at id 1; id 3 is all new members;
  # Delta's left id 7 (gone from graph.json) for id 4; id 9 is gone outright.
  printf '{"nodes":[%s,%s,%s,%s],"links":[]}\n' \
    "$(seq_nodes 3 b 1 src/beta.ts)" "$(seq_nodes 3 a 2 src/alpha.ts)" "$(seq_nodes 3 x 3 src/x.ts)" \
    "$(seq_nodes 3 d 4 src/delta.ts)" >"$dir/graph.json"
  {
    printf '# Graph Report - graphify/demo/graph.json\n\n'
    printf '## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_Alpha|Alpha]]\n- [[_COMMUNITY_Beta|Beta]]\n- [[_COMMUNITY_Gamma|Gamma]]\n\n'
    printf '## Communities\n'
    printf '### Community 1 - "Alpha"\nNodes (3): a1, a2, a3\n\n'
    printf '### Community 2 - "Beta"\nNodes (3): b1, b2, b3\n\n'
    printf '### Community 3 - "Gamma"\nNodes (3): g1, g2, g3\n\n'
    printf '### Community 7 - "Delta"\nNodes (3): d1, d2, d3\n\n'
    printf '### Community 9 - "Old Orphan"\nNodes (2): o1, o2\n'
  } >"$dir/demo-GRAPH_REPORT.md"
  crlf_if "$dir/demo-GRAPH_REPORT.md" "${2:-}"
}

run_reconcile_suite() { # tag [crlf]
  local tag="$1" box status
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_reconcile_mirror "$box" "${2:-}"
  status="$(run_label "$box" --reconcile demo)"
  assert_eq "reconcile-$tag/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "reconcile-$tag/alpha-follows-its-members-to-2" '### Community 2 - "Alpha"' "$box/$REPORT_REL" \
    "report: [$(cat "$box/$REPORT_REL")]"
  assert_grep "reconcile-$tag/beta-follows-its-members-to-1" '### Community 1 - "Beta"' "$box/$REPORT_REL"
  # Cleared to a DERIVED name, not `Community 3`: a placeholder would lower the
  # sync label guard's named-count floor (review finding).
  assert_grep "reconcile-$tag/gamma-replaced-by-derived-name" '### Community 3 - "x"' "$box/$REPORT_REL"
  assert_not_grep "reconcile-$tag/gamma-name-gone" 'Gamma' "$box/$REPORT_REL"
  assert_grep "reconcile-$tag/demotion-is-reported" 'Gamma' "$box/err.txt"
  assert_eq "reconcile-$tag/replacement-recorded-derived" "derived" \
    "$(jexpr "$box/$SIDECAR_REL" "d.labels['3'].provenance")" "sidecar: [$(cat "$box/$SIDECAR_REL" 2>/dev/null)]"
  # 4: "Old Orphan" is cruft and goes (INNOV-507), the same trade --apply makes.
  assert_eq "reconcile-$tag/named-count-kept" "4" \
    "$(node "$(to_native "$REPO_ROOT/brain/bin/label-guard.mjs")" --count "$(to_native "$box/$REPORT_REL")")"
  # The moved name's orphan heading goes, and so does an orphan whose members left
  # graph.json (INNOV-507: before, it stayed until /brain:label).
  assert_grep "reconcile-$tag/delta-follows-its-members-to-4" '### Community 4 - "Delta"' "$box/$REPORT_REL"
  assert_not_grep "reconcile-$tag/moved-orphan-heading-dropped" '### Community 7 - ' "$box/$REPORT_REL"
  assert_not_grep "reconcile-$tag/memberless-orphan-dropped" 'Old Orphan' "$box/$REPORT_REL"
  # Kept names get an anchor, so a sync-only mirror leaves the sample check.
  assert_eq "reconcile-$tag/kept-names-anchored" "a1,a2,a3|b1,b2,b3|d1,d2,d3" \
    "$(jexpr "$box/$SIDECAR_REL" "[d.anchors.alpha,d.anchors.beta,d.anchors.delta].map(String).join('|')")"
  status="$(run_stubs "$box")"
  cdir="$box/vault/graphify/demo/communities"
  assert_grep "reconcile-$tag/alpha-stub-holds-alpha-members" '"a1"' "$cdir/_COMMUNITY_Alpha.md" \
    "stub: [$(cat "$cdir/_COMMUNITY_Alpha.md" 2>/dev/null)]"
  assert_grep "reconcile-$tag/beta-stub-holds-beta-members" '"b1"' "$cdir/_COMMUNITY_Beta.md"
}

run_reconcile_suite lf
run_reconcile_suite crlf crlf

# A report that already matches graph.json is left byte-identical.
box="$(new_box)"
cp "$box/$REPORT_REL" "$box/report.before"
status="$(run_label "$box" --reconcile demo)"
assert_eq "reconcile/current-report-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_files_identical "reconcile/current-report-untouched" "$box/report.before" "$box/$REPORT_REL"

# Review round 2 cases.
# A derived replacement must not inherit the cleared name's stub filename.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_reconcile_mirror "$box"
mkdir -p "$box/vault/graphify/demo/communities"
write_prior_stub "$box" "_COMMUNITY_Gamma" "Gamma" x1 x2 x3
status="$(run_label "$box" --reconcile demo)"
status="$(run_stubs "$box")"
cdir="$box/vault/graphify/demo/communities"
if [[ -f "$cdir/_COMMUNITY_x.md" && ! -f "$cdir/_COMMUNITY_Gamma.md" ]]; then
  pass "reconcile/derived-replacement-does-not-inherit-cleared-filename"
else
  fail "reconcile/derived-replacement-does-not-inherit-cleared-filename" \
    "expected _COMMUNITY_x.md and no _COMMUNITY_Gamma.md" "dir: [$(ls "$cdir" 2>/dev/null | tr '\n' ' ')]"
fi

# An unreadable sidecar stops the reconcile before any write: its 'derived'
# records would be lost, and derived replacements could not be recorded.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_reconcile_mirror "$box"
printf '{"labels": {"3": {"name"' >"$box/$SIDECAR_REL"
cp "$box/$SIDECAR_REL" "$box/side.before"
cp "$box/$REPORT_REL" "$box/report.before"
status="$(run_label "$box" --reconcile demo)"
assert_eq "reconcile/corrupt-sidecar-exit-3" "3" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_files_identical "reconcile/corrupt-sidecar-left-alone" "$box/side.before" "$box/$SIDECAR_REL"
assert_files_identical "reconcile/corrupt-sidecar-report-not-written" "$box/report.before" "$box/$REPORT_REL"
assert_grep "reconcile/corrupt-sidecar-says-so" 'unreadable' "$box/err.txt"

# A move onto a live id whose own stale name went nowhere must not lower the
# named-heading count (the sync label guard's floor): Delta leaves absent id 7
# for id 4, displacing "Epsilon", whose members are gone.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir"
printf '{"nodes":[%s],"links":[]}\n' "$(seq_nodes 3 d 4 src/delta.ts)" >"$dir/graph.json"
printf '# R\n\n## Communities\n### Community 4 - "Epsilon"\nNodes (3): e1, e2, e3\n\n### Community 7 - "Delta"\nNodes (3): d1, d2, d3\n' \
  >"$dir/demo-GRAPH_REPORT.md"
status="$(run_label "$box" --reconcile demo)"
assert_grep "reconcile/floor-delta-moved-to-4" '### Community 4 - "Delta"' "$dir/demo-GRAPH_REPORT.md" \
  "report: [$(cat "$dir/demo-GRAPH_REPORT.md")]"
assert_eq "reconcile/floor-named-count-not-lowered" "2" \
  "$(node "$(to_native "$REPO_ROOT/brain/bin/label-guard.mjs")" --count "$(to_native "$dir/demo-GRAPH_REPORT.md")")"

# A kept heading with no member line is not anchored to its id's current members,
# and a name like HTTP/2.0 is not mistaken for a path.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir"
printf '{"nodes":[%s,%s],"links":[]}\n' "$(seq_nodes 2 u 1 src/u.ts)" "$(seq_nodes 2 h 2 src/h2.ts)" >"$dir/graph.json"
printf '# Graph Report\n\n## Communities\n### Community 1 - "Unchecked"\n\n### Community 2 - "HTTP/2.0"\nNodes (2): h1, h2\n' \
  >"$dir/demo-GRAPH_REPORT.md"
status="$(run_label "$box" --reconcile demo)"
assert_eq "reconcile/unchecked-heading-not-anchored|http2-anchored" "false|true" \
  "$(jexpr "$box/$SIDECAR_REL" "('unchecked' in (d.anchors||{}))+'|'+('http/2.0' in (d.anchors||{}))")" \
  "sidecar: [$(cat "$box/$SIDECAR_REL" 2>/dev/null)]"
assert_grep "reconcile/http2-name-kept" '### Community 2 - "HTTP/2.0"' "$dir/demo-GRAPH_REPORT.md"

# A placeholder must not inherit a named prior stub's filename: a prior stub
# `_COMMUNITY_Gamma` whose members overlap the cluster now called `Community 3`
# would keep resolving [[_COMMUNITY_Gamma]] to a cluster without that name.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir/communities"
printf '{"nodes":[%s],"links":[]}\n' "$(seq_nodes 3 x 3 src/x.ts)" >"$dir/graph.json"
printf '# Graph Report\n\n## Communities\n### Community 3 - "Community 3"\nNodes (3): x1, x2, x3\n' >"$dir/demo-GRAPH_REPORT.md"
write_prior_stub "$box" "_COMMUNITY_Gamma" "Gamma" x1 x2 x3
status="$(run_stubs "$box")"
cdir="$box/vault/graphify/demo/communities"
if [[ -f "$cdir/_COMMUNITY_Community 3.md" && ! -f "$cdir/_COMMUNITY_Gamma.md" ]]; then
  pass "reconcile/placeholder-does-not-inherit-named-filename"
else
  fail "reconcile/placeholder-does-not-inherit-named-filename" \
    "expected _COMMUNITY_Community 3.md and no _COMMUNITY_Gamma.md" \
    "dir: [$(ls "$cdir" 2>/dev/null | tr '\n' ' ')]"
fi

# ================================================================= PART L ===
# INNOV-395: a rerun on an unchanged graph must leave every stub byte-identical
# and untouched. The generator used to wipe the dir and rewrite each stub with
# LF; on an autocrlf checkout the stubs are CRLF, so git saw a size change
# (` M` with an empty diff) and reap-branches.sh refused to switch branches.

echo "--- L. unchanged stubs are not rewritten (INNOV-395) ---"

run_rewrite_suite() { # tag [crlf]
  local tag="$1" box cdir f touched
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_rename_mirror "$box"
  crlf_if "$box/vault/graphify/demo/demo-GRAPH_REPORT.md" "${2:-}"
  run_stubs "$box" >/dev/null
  cdir="$box/vault/graphify/demo/communities"
  for f in "$cdir"/*.md; do crlf_if "$f" "${2:-}"; done
  printf 'stale\n' >"$cdir/_COMMUNITY_Gone.md"
  touch -t 200001010000 "$cdir"/*.md
  touch -t 200101010000 "$box/marker"
  mkdir -p "$box/before"
  cp -p "$cdir"/*.md "$box/before/"
  rm -f "$box/before/_COMMUNITY_Gone.md"
  assert_eq "rewrite-$tag/rerun-exit-0" "0" "$(run_stubs "$box")" "stderr: [$(cat "$box/stubs.err")]"
  for f in "$box/before"/*.md; do
    assert_files_identical "rewrite-$tag/bytes-kept/$(basename "$f")" "$f" "$cdir/$(basename "$f")"
  done
  touched="$(find "$cdir" -name '*.md' -newer "$box/marker" | wc -l | tr -d ' ')"
  assert_eq "rewrite-$tag/no-stub-rewritten" "0" "$touched" \
    "rewritten: [$(find "$cdir" -name '*.md' -newer "$box/marker" | tr '\n' ' ')]"
  if [[ -f "$cdir/_COMMUNITY_Gone.md" ]]; then
    fail "rewrite-$tag/stale-stub-removed" "_COMMUNITY_Gone.md survived"
  else
    pass "rewrite-$tag/stale-stub-removed"
  fi
}

run_rewrite_suite lf
run_rewrite_suite crlf crlf

# A changed stub is still rewritten (the control for the skip above).
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_rename_mirror "$box"
run_stubs "$box" >/dev/null
cdir="$box/vault/graphify/demo/communities"
printf 'hand edit\n' >>"$cdir/_COMMUNITY_Label Guard.md"
run_stubs "$box" >/dev/null
assert_not_grep "rewrite/changed-stub-regenerated" 'hand edit' "$cdir/_COMMUNITY_Label Guard.md"

# A case-only rename lands under the new case. On a case-insensitive FS a
# write-then-prune order would write into the old file and then delete it.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_rename_mirror "$box"
write_prior_stub "$box" "_COMMUNITY_LABEL GUARD" "LABEL GUARD" zz1 zz2
run_stubs "$box" >/dev/null
cdir="$box/vault/graphify/demo/communities"
assert_eq "rewrite/case-rename-lands-new-case" "_COMMUNITY_Label Guard.md" \
  "$(ls "$cdir" | grep -i '^_COMMUNITY_label guard\.md$')" "dir: [$(ls "$cdir" | tr '\n' ' ')]"

# ================================================================= PART M ===
# INNOV-403 — graphify's keyless labeler names a community after its hub node
# (`Button`, `cn`, `map`). Such a label is filler, not a name: a whitespace-free
# label equal to a member node's label/name (trailing `()` stripped). Whitespace
# names that match a node (`Match Setup Flow`, a markdown heading) stay named.

echo "--- M. node-name filler labels are not names (INNOV-403) ---"

assert_eq "nodename/witness-unit" \
  "false false false false true true true" \
  "$(GUARD_URL="$(to_native "$GUARD")" node --input-type=module -e "
    const { pathToFileURL } = await import('node:url');
    const { isNamedLabel } = await import(pathToFileURL(process.env.GUARD_URL).href);
    console.log([
      ['Button', [{ label: 'Button' }]],
      ['cn', [{ label: 'cn()' }]],
      ['handle()', [{ label: 'handle()' }]],
      ['Button', [{ label: 'x', name: 'Button' }]],
      ['Match Setup Flow', [{ label: 'Match Setup Flow' }]],
      ['Button', []],
      ['Button', [{ label: 'Badge' }]],
    ].map(([l, n]) => isNamedLabel(l, n)).join(' '));
  ")"

# Graph emitters ship `community` as number OR string; headings parse as numbers.
for cid in 7 '"7"'; do
  assert_eq "nodename/community-id-$cid-normalized" "0" \
    "$(GUARD_URL="$(to_native "$GUARD")" CID="$cid" node --input-type=module -e "
      const { pathToFileURL } = await import('node:url');
      const { countNamedLabels, communityMembers } = await import(pathToFileURL(process.env.GUARD_URL).href);
      const g = '{\"nodes\":[{\"id\":\"b\",\"label\":\"Button\",\"community\":' + process.env.CID + '}]}';
      console.log(countNamedLabels('### Community 7 - \"Button\"\n', communityMembers(g)));
    ")"
done

m_graph() { # file
  cat >"$1" <<'EOF'
{"nodes":[
  {"id":"b","label":"Button","community":0,"source_file":"src/ui/button.tsx"},
  {"id":"b2","label":"ButtonProps","community":0,"source_file":"src/ui/button.tsx"},
  {"id":"m","label":"Match Setup Flow","community":1,"source_file":"docs/plan.md"},
  {"id":"m2","label":"Setup Steps","community":1,"source_file":"docs/plan.md"},
  {"id":"c","label":"cn()","community":2,"source_file":"src/lib/utils.ts"},
  {"id":"c2","label":"clsx","community":2,"source_file":"src/lib/utils.ts"}
],"links":[{"source":"b","target":"b2"},{"source":"c","target":"c2"}]}
EOF
}
m_report() { # file
  {
    printf '# Graph Report\n\n## Communities\n'
    printf '### Community 0 - "Button"\nNodes (2): Button, ButtonProps\n\n'
    printf '### Community 1 - "Match Setup Flow"\nNodes (2): Match Setup Flow, Setup Steps\n\n'
    printf '### Community 2 - "cn"\nNodes (2): cn(), clsx\n'
  } >"$1"
}

for eol in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  m_graph "$box/graph.json"
  m_report "$box/incoming.md"
  crlf_if "$box/incoming.md" "$eol"
  {
    printf '# Graph Report\n\n## Communities\n'
    printf '### Community 0 - "Checkout Flow"\nNodes (2): a, b\n\n'
    printf '### Community 1 - "Auth Middleware"\nNodes (2): c, d\n'
  } >"$box/existing.md"
  crlf_if "$box/existing.md" "$eol"
  g="$(to_native "$box/graph.json")"
  assert_eq "nodename/count-with-graph-$eol" "1" \
    "$(node "$(to_native "$GUARD")" --count "$(to_native "$box/incoming.md")" "$g" 2>&1)"
  # Negative control: without the graph the filler still counts (old rule).
  assert_eq "nodename/count-without-graph-$eol" "3" "$(guard_count "$box/incoming.md")"
  rc=0
  out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/existing.md")" "$(to_native "$box/incoming.md")" "$g")" || rc=$?
  assert_eq "nodename/filler-incoming-may-not-replace-names-$eol" "refuse 2 1 rc=10" "$out rc=$rc"
  rc=0
  out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/existing.md")" "$(to_native "$box/incoming.md")")" || rc=$?
  assert_eq "nodename/control-without-graph-allows-$eol" "allow 2 3 rc=0" "$out rc=$rc"
  # A keyless vault report must still refresh from the same keyless rebuild: the
  # filler it shares with the incoming report is discounted on both sides.
  cp "$box/incoming.md" "$box/keyless.md"
  rc=0
  out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/keyless.md")" "$(to_native "$box/incoming.md")" "$g")" || rc=$?
  assert_eq "nodename/keyless-refreshes-from-keyless-$eol" "allow 1 1 rc=0" "$out rc=$rc"
  # Shared filler is matched copy for copy: two vault `Button`s against one
  # incoming `Button` keep one in the floor (a set match would drop both).
  {
    printf '# Graph Report

## Communities
'
    printf '### Community 1 - "Match Setup Flow"
Nodes (1): x

'
    printf '### Community 8 - "Button"
Nodes (1): y

'
    printf '### Community 9 - "Button"
Nodes (1): z
'
  } >"$box/dupes.md"
  crlf_if "$box/dupes.md" "$eol"
  rc=0
  out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/dupes.md")" "$(to_native "$box/incoming.md")" "$g")" || rc=$?
  assert_eq "nodename/filler-matched-by-multiplicity-$eol" "refuse 2 1 rc=10" "$out rc=$rc"
done
# An incoming graph we were told to use but cannot read is "could not decide".
printf 'not json' >"$box/bad.json"
rc=0
out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/existing.md")" "$(to_native "$box/incoming.md")" "$(to_native "$box/bad.json")" 2>/dev/null)" || rc=$?
assert_eq "nodename/unparseable-incoming-graph-fails-closed" "rc=1 out=" "rc=$rc out=$out"
rc=0
out="$(node "$(to_native "$GUARD")" --may-replace "$(to_native "$box/existing.md")" "$(to_native "$box/incoming.md")" "$(to_native "$box/nope.json")" 2>/dev/null)" || rc=$?
assert_eq "nodename/missing-incoming-graph-fails-closed" "rc=1 out=" "rc=$rc out=$out"

# /brain:label: a sidecar `preserved` filler label (volleyball-stats today) is
# offered for naming again; a whitespace name and an agent-chosen label are kept.
m_mirror() { # box eol
  local dir="$1/vault/graphify/demo"
  mkdir -p "$dir"
  m_graph "$dir/graph.json"
  m_report "$dir/demo-GRAPH_REPORT.md"
  crlf_if "$dir/demo-GRAPH_REPORT.md" "$2"
  cat >"$dir/.community-labels.json" <<'EOF'
{"version":2,"repo":"demo","labels":{
  "0":{"name":"Button","provenance":"preserved"},
  "1":{"name":"Match Setup Flow","provenance":"preserved"},
  "2":{"name":"cn","provenance":"agent"}},"anchors":{}}
EOF
}
for eol in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  m_mirror "$box" "$eol"
  status="$(run_label "$box" --digest demo)"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "nodename/digest-$eol/filler-not-preserved" "false" \
    "$(jexpr "$box/digest.json" "'0' in d[0].preserved")" "digest: [$(head -c 600 "$box/digest.json")]"
  assert_eq "nodename/digest-$eol/filler-offered" "true" \
    "$(jexpr "$box/digest.json" "'0' in d[0].labels_template")"
  assert_eq "nodename/digest-$eol/whitespace-name-preserved" "Match Setup Flow" \
    "$(jexpr "$box/digest.json" "d[0].preserved['1']")"
  assert_eq "nodename/digest-$eol/agent-label-preserved" "cn" \
    "$(jexpr "$box/digest.json" "d[0].preserved['2']")"
  status="$(run_apply "$box" '{"0":"UI Primitives"}')"
  assert_eq "nodename/apply-$eol/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "nodename/apply-$eol/filler-renamed" '### Community 0 - "UI Primitives"' "$box/$REPORT_REL"
  assert_eq "nodename/apply-$eol/sidecar-healed" "agent" "$(jexpr "$box/$SIDECAR_REL" "d.labels['0'].provenance")"
  # The agent's own `cn` survives being kept: still `agent`, still preserved.
  assert_eq "nodename/apply-$eol/agent-provenance-kept" "agent" "$(jexpr "$box/$SIDECAR_REL" "d.labels['2'].provenance")"
  status="$(run_label "$box" --digest demo)"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "nodename/redigest-$eol/agent-label-still-preserved" "cn" \
    "$(jexpr "$box/digest.json" "d[0].preserved['2']")"
done

# The agent's `cn` was written at id 5; a rebuild re-minted its cluster as 2.
# Both remint paths (--reconcile on sync, --apply's remap) must carry the
# `agent` record to the new id, or the next run reads it as graphify filler.
m_remint_mirror() { # box eol
  m_mirror "$1" "$2"
  local dir="$1/vault/graphify/demo"
  sed -i 's/### Community 2 - "cn"/### Community 5 - "cn"/' "$dir/demo-GRAPH_REPORT.md"
  sed -i 's/"2":{"name":"cn"/"5":{"name":"cn"/' "$dir/.community-labels.json"
}
for eol in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  m_remint_mirror "$box" "$eol"
  status="$(run_label "$box" --reconcile demo)"
  assert_eq "nodename/remint-reconcile-$eol/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "nodename/remint-reconcile-$eol/moved" '### Community 2 - "cn"' "$box/$REPORT_REL"
  assert_eq "nodename/remint-reconcile-$eol/agent-carried" "agent" \
    "$(jexpr "$box/$SIDECAR_REL" "d.labels['2'] && d.labels['2'].provenance")"
  status="$(run_label "$box" --digest demo)"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "nodename/remint-reconcile-$eol/still-preserved" "cn" "$(jexpr "$box/digest.json" "d[0].preserved['2']")"

  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  m_remint_mirror "$box" "$eol"
  status="$(run_apply "$box" '{"0":"UI Primitives"}')"
  assert_eq "nodename/remint-apply-$eol/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_eq "nodename/remint-apply-$eol/agent-carried" "agent" "$(jexpr "$box/$SIDECAR_REL" "d.labels['2'].provenance")"
  status="$(run_label "$box" --digest demo)"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "nodename/remint-apply-$eol/still-preserved" "cn" "$(jexpr "$box/digest.json" "d[0].preserved['2']")"
done

# A sidecar-`preserved` filler heading on a re-minted id must not ride the
# remap back into preservation at its new id.
for eol in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  m_remint_mirror "$box" "$eol"
  sed -i 's/"5":{"name":"cn","provenance":"agent"}/"5":{"name":"cn","provenance":"preserved"}/' "$box/$SIDECAR_REL"
  status="$(run_label "$box" --digest demo)"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "nodename/remint-filler-$eol/not-preserved" "false"     "$(jexpr "$box/digest.json" "'2' in d[0].preserved")" "digest: [$(head -c 600 "$box/digest.json")]"
  assert_eq "nodename/remint-filler-$eol/offered" "true" "$(jexpr "$box/digest.json" "'2' in d[0].labels_template")"
done

# ================================================================== PART K5 ==
# INNOV-405: the vault's own wiki concept graph. Save 5c rebuilds graphify-out/
# and the graphify skill writes a fresh GRAPH_REPORT.md over the named one: all
# `Community N` when its Step 5 is skipped (the incident: `refuse 328 0`), or
# brand-new Step 5 names. `--reconcile graphify-out --existing <pre-build>`
# carries each old name to the cluster that holds its members now. The vault in
# these fixtures has no graphify/ dir at all, as a wiki-only vault would not.
echo "--- K5. --reconcile graphify-out (INNOV-405) ---"
GO_REPORT_REL="vault/graphify-out/GRAPH_REPORT.md"
GO_SIDECAR_REL="vault/graphify-out/.community-labels.json"
LABEL_GUARD="$REPO_ROOT/brain/bin/label-guard.mjs"

# box eol fresh(placeholder|named). Alpha's members now sit at id 2, Beta's at
# id 1; id 3 (Gamma's id) holds new members; id 5 is new; "tray-pos" left id 8
# for id 6 and is node-name filler there (a member is called tray-pos), which
# INNOV-403 never carries.
write_wiki_graph() {
  local box="$1" eol="$2" fresh="$3" dir="$1/vault/graphify-out"
  mkdir -p "$dir"
  printf '{"nodes":[%s,%s,%s,%s,%s,%s],"links":[]}\n' \
    "$(seq_nodes 3 b 1 wiki/bnotes.md)" "$(seq_nodes 3 a 2 wiki/anotes.md)" "$(seq_nodes 3 x 3 wiki/x.md)" \
    "$(seq_nodes 3 y 5 wiki/y.md)" "$(seq_nodes 2 t 6 wiki/t.md)" \
    '{"id":"tray-pos","label":"tray-pos","community":6,"source_file":"wiki/t.md"}' >"$dir/graph.json"
  {
    printf '# Graph Report - wiki  (2026-10-18)\n\n## Community Hubs (Navigation)\n'
    printf -- '- Alpha\n- Beta\n- Gamma\n- tray-pos\n\n'
    printf '## Communities (4 total, 0 thin omitted)\n\n'
    printf '### Community 1 - "Alpha"\nCohesion: 0.5\nNodes (3): a1, a2, a3\n\n'
    printf '### Community 2 - "Beta"\nCohesion: 0.5\nNodes (3): b1, b2, b3\n\n'
    printf '### Community 3 - "Gamma"\nCohesion: 0.5\nNodes (3): g1, g2, g3\n\n'
    printf '### Community 8 - "tray-pos"\nCohesion: 0.5\nNodes (3): t1, t2, tray-pos\n\n'
    printf '## Suggested Questions\n- What links Alpha and Beta?\n'
  } >"$box/prev.md"
  local n1="Community 1" n2="Community 2" n3="Community 3" n5="Community 5" n6="Community 6"
  if [[ "$fresh" == named ]]; then
    n1="Beta Things" n2="Alpha Things" n3="Xylophone Notes" n5="Alpha" n6="POS Integration"
  fi
  {
    printf '# Graph Report - wiki  (2026-10-19)\n\n## Community Hubs (Navigation)\n'
    printf -- '- %s\n' "$n1" "$n2" "$n3" "$n5" "$n6"
    printf '\n## Communities (5 total, 0 thin omitted)\n\n'
    printf '### Community 1 - "%s"\nCohesion: 0.5\nNodes (3): b1, b2, b3\n\n' "$n1"
    printf '### Community 2 - "%s"\nCohesion: 0.5\nNodes (3): a1, a2, a3\n\n' "$n2"
    printf '### Community 3 - "%s"\nCohesion: 0.5\nNodes (3): x1, x2, x3\n\n' "$n3"
    printf '### Community 5 - "%s"\nCohesion: 0.5\nNodes (3): y1, y2, y3\n\n' "$n5"
    printf '### Community 6 - "%s"\nCohesion: 0.5\nNodes (3): t1, t2, tray-pos\n\n' "$n6"
    printf '## Suggested Questions\n- What links %s and %s?\n' "$n2" "$n1"
  } >"$dir/GRAPH_REPORT.md"
  # graphify on Windows writes CRLF, and the vault checkout is autocrlf: both sides.
  crlf_if "$box/prev.md" "$eol"
  crlf_if "$dir/GRAPH_REPORT.md" "$eol"
}

run_wiki_reconcile() { # box
  run_label "$1" --reconcile graphify-out --existing "$(to_native "$1/prev.md")"
}

guard_verdict() { # existing incoming graph -> first word of --may-replace
  node "$(to_native "$LABEL_GUARD")" --may-replace "$(to_native "$1")" "$(to_native "$2")" "$(to_native "$3")" 2>/dev/null | cut -d' ' -f1
}

for eol in lf crlf; do
  # --- Step 5 skipped: the incident shape.
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_wiki_graph "$box" "$eol" placeholder
  rep="$box/$GO_REPORT_REL"
  graph="$box/vault/graphify-out/graph.json"
  assert_eq "wiki-$eol/guard-refuses-the-rebuilt-report" "refuse" "$(guard_verdict "$box/prev.md" "$rep" "$graph")"
  status="$(run_wiki_reconcile "$box")"
  assert_eq "wiki-$eol/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "wiki-$eol/alpha-follows-its-members-to-2" '### Community 2 - "Alpha"' "$rep" "report: [$(cat "$rep")]"
  assert_grep "wiki-$eol/beta-follows-its-members-to-1" '### Community 1 - "Beta"' "$rep"
  assert_grep "wiki-$eol/new-cluster-on-gammas-id-derived" '### Community 3 - "x"' "$rep"
  assert_grep "wiki-$eol/brand-new-id-derived" '### Community 5 - "y"' "$rep"
  assert_grep "wiki-$eol/filler-not-carried-derived-instead" '### Community 6 - "t"' "$rep"
  assert_not_grep "wiki-$eol/no-placeholder-left" '"Community ' "$rep"
  assert_not_grep "wiki-$eol/gamma-gone" 'Gamma' "$rep"
  assert_not_grep "wiki-$eol/no-orphan-heading" '### Community 8 ' "$rep"
  assert_grep "wiki-$eol/hub-list-renamed" '- Beta' "$rep"
  # Every line keeps its CR under crlf, and none gains one under lf.
  crs="$(tr -cd '\r' <"$rep" | wc -c | tr -d ' ')"
  lines="$(wc -l <"$rep" | tr -d ' ')"
  assert_eq "wiki-$eol/line-endings-kept" "$([[ $eol == crlf ]] && echo "$lines" || echo 0)" "$crs"
  assert_eq "wiki-$eol/derived-recorded" "derived|derived|derived" \
    "$(jexpr "$box/$GO_SIDECAR_REL" "[d.labels['3'],d.labels['5'],d.labels['6']].map(r=>r&&r.provenance).join('|')")" \
    "sidecar: [$(cat "$box/$GO_SIDECAR_REL" 2>/dev/null)]"
  assert_eq "wiki-$eol/carried-names-anchored" "a1,a2,a3|b1,b2,b3" \
    "$(jexpr "$box/$GO_SIDECAR_REL" "[d.anchors.alpha,d.anchors.beta].map(String).join('|')")"
  assert_eq "wiki-$eol/guard-now-allows-the-reconciled-report" "allow" "$(guard_verdict "$box/prev.md" "$rep" "$graph")"
  ( BRAIN_ROOT="$(to_native "$box/vault")" node "$(to_native "$STUBS_MJS")" graphify-out ) >"$box/stubs.out" 2>&1
  assert_grep "wiki-$eol/alpha-stub-holds-alpha-members" '"a1"' "$box/vault/graphify-out/communities/_COMMUNITY_Alpha.md" \
    "stubs: [$(ls "$box/vault/graphify-out/communities" 2>/dev/null | tr '\n' ' ')] [$(cat "$box/stubs.out")]"

  # --- Step 5 ran: carried names beat fresh ones, fresh ones fill the rest.
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_wiki_graph "$box" "$eol" named
  rep="$box/$GO_REPORT_REL"
  status="$(run_wiki_reconcile "$box")"
  assert_eq "wiki-named-$eol/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "wiki-named-$eol/carried-alpha-beats-fresh" '### Community 2 - "Alpha"' "$rep" "report: [$(cat "$rep")]"
  assert_grep "wiki-named-$eol/carried-beta-beats-fresh" '### Community 1 - "Beta"' "$rep"
  assert_grep "wiki-named-$eol/fresh-name-fills-new-cluster" '### Community 3 - "Xylophone Notes"' "$rep"
  assert_grep "wiki-named-$eol/fresh-name-fills-filler-cluster" '### Community 6 - "POS Integration"' "$rep"
  # Step 5 called id 5 "Alpha", a name now carried by id 2: derived, not a duplicate.
  assert_grep "wiki-named-$eol/fresh-name-colliding-with-carried-derived" '### Community 5 - "y"' "$rep"
  assert_eq "wiki-named-$eol/hub-list-one-pass" "1|1" \
    "$(printf '%s|%s' "$(grep -c '^- Alpha.\?$' "$rep")" "$(grep -c '^- y.\?$' "$rep")")"
  assert_eq "wiki-named-$eol/fresh-name-not-derived" "undefined" "$(jexpr "$box/$GO_SIDECAR_REL" "String(d.labels['3'])")"
done

for eol in lf crlf; do
  # graphify omitted Alpha's cluster (id 2) and the new id 5 as thin: the
  # carried name keeps a heading, the uncarried thin cluster stays omitted.
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_wiki_graph "$box" "$eol" placeholder
  rep="$box/$GO_REPORT_REL"
  awk '/^### Community (2|5) /{skip=1; next} /^### |^## /{skip=0} !skip' "$rep" >"$rep.tmp" && mv "$rep.tmp" "$rep"
  crlf_if "$rep" "$eol" # awk under Git Bash drops the CRs
  status="$(run_wiki_reconcile "$box")"
  assert_eq "wiki-thin-$eol/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_grep "wiki-thin-$eol/carried-thin-name-appended" '### Community 2 - "Alpha"' "$rep" "report: [$(cat "$rep")]"
  assert_grep "wiki-thin-$eol/beta-still-moved" '### Community 1 - "Beta"' "$rep"
  assert_not_grep "wiki-thin-$eol/uncarried-thin-stays-omitted" '### Community 5 ' "$rep"
  crs="$(tr -cd '\r' <"$rep" | wc -c | tr -d ' ')"
  lines="$(wc -l <"$rep" | tr -d ' ')"
  assert_eq "wiki-thin-$eol/line-endings-kept" "$([[ $eol == crlf ]] && echo "$lines" || echo 0)" "$crs"
done

# Step 5 gave ids 3 and 6 one name: id 3 keeps it, id 6 is derived, and each
# hub line follows its own id (heading order), not the first match.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_wiki_graph "$box" lf named
sed -i 's/POS Integration/Xylophone Notes/' "$box/$GO_REPORT_REL"
status="$(run_wiki_reconcile "$box")"
assert_eq "wiki-dup-fresh/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "wiki-dup-fresh/first-keeps-name" '### Community 3 - "Xylophone Notes"' "$box/$GO_REPORT_REL" \
  "report: [$(cat "$box/$GO_REPORT_REL")]"
assert_grep "wiki-dup-fresh/second-derived" '### Community 6 - "t"' "$box/$GO_REPORT_REL"
assert_eq "wiki-dup-fresh/hub-lines-one-each" "1|1" \
  "$(printf '%s|%s' "$(grep -c '^- Xylophone Notes$' "$box/$GO_REPORT_REL")" "$(grep -c '^- t$' "$box/$GO_REPORT_REL")")"

# Emitters ship `community` as a string too: provenance must still land.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_wiki_graph "$box" lf placeholder
sed -i 's/"community":\([0-9]*\)/"community":"\1"/g' "$box/vault/graphify-out/graph.json"
sed -i 's/"Community 3"/"Xylophone Notes"/' "$box/$GO_REPORT_REL" # a Step 5 name must still be found
status="$(run_wiki_reconcile "$box")"
assert_grep "wiki-string-ids/fresh-name-found" '### Community 3 - "Xylophone Notes"' "$box/$GO_REPORT_REL"
assert_eq "wiki-string-ids/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_grep "wiki-string-ids/alpha-follows-its-members-to-2" '### Community 2 - "Alpha"' "$box/$GO_REPORT_REL" \
  "report: [$(cat "$box/$GO_REPORT_REL")]"
assert_eq "wiki-string-ids/derived-recorded" "derived" "$(jexpr "$box/$GO_SIDECAR_REL" "d.labels['5']&&d.labels['5'].provenance")" \
  "sidecar: [$(cat "$box/$GO_SIDECAR_REL" 2>/dev/null)]"

# Failures write nothing: the fresh report stays, no sidecar appears.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_wiki_graph "$box" lf placeholder
cp "$box/$GO_REPORT_REL" "$box/report.before"
status="$(run_label "$box" --reconcile graphify-out)"
assert_eq "wiki-fail/no-existing-is-usage-error" "1" "$status"
status="$(run_label "$box" --reconcile graphify-out --existing "$(to_native "$box/missing.md")")"
assert_ne "wiki-fail/unreadable-existing-non-zero" "0" "$status"
printf '{"nodes":[' >"$box/vault/graphify-out/graph.json"
status="$(run_wiki_reconcile "$box")"
assert_ne "wiki-fail/corrupt-graph-non-zero" "0" "$status"
assert_files_identical "wiki-fail/report-untouched" "$box/report.before" "$box/$GO_REPORT_REL"
if [[ -e "$box/$GO_SIDECAR_REL" ]]; then fail "wiki-fail/no-sidecar-written" "found $GO_SIDECAR_REL"; else pass "wiki-fail/no-sidecar-written"; fi

# ================================================================== PART K6 ==
# INNOV-412: /brain:label had no path for graphify-out, so the note-slug names
# save 5c derives (18 of 39 on personal-brain) could never be replaced.
# --digest/--apply graphify-out now name them in place. Fixture: a wiki-only
# vault (no graphify/). id 1 "anotes" is a slug with NO sidecar record (hand-fed
# report), id 3 "x" a slug recorded derived, id 4 the parent-dir slug form, id 2
# a real name, id 5 thin (omitted by graphify), id 9 an orphan heading.
echo "--- K6. --digest/--apply graphify-out (INNOV-412) ---"
write_wiki_labelable() { # box eol
  local box="$1" eol="$2" dir="$1/vault/graphify-out"
  mkdir -p "$dir"
  printf '{"nodes":[%s,%s,%s,%s,%s],"links":[]}\n' \
    "$(seq_nodes 3 a 1 wiki/anotes.md)" "$(seq_nodes 3 b 2 wiki/bnotes.md)" "$(seq_nodes 3 x 3 wiki/x.md)" \
    "$(seq_nodes 3 c 4 sports-management/cnotes.md)" "$(seq_nodes 1 t 5 wiki/t.md)" >"$dir/graph.json"
  {
    printf '# Graph Report - wiki  (2026-10-30)\n\n## Community Hubs (Navigation)\n'
    printf -- '- anotes\n- Beta Things\n- x\n- sports-management cnotes\n- Old Orphan\n\n'
    printf '## Communities (5 total, 1 thin omitted)\n\n'
    printf '### Community 1 - "anotes"\nCohesion: 0.5\nNodes (3): a1, a2, a3\n\n'
    printf '### Community 2 - "Beta Things"\nCohesion: 0.5\nNodes (3): b1, b2, b3\n\n'
    printf '### Community 3 - "x"\nCohesion: 0.5\nNodes (3): x1, x2, x3\n\n'
    printf '### Community 4 - "sports-management cnotes"\nCohesion: 0.5\nNodes (3): c1, c2, c3\n\n'
    printf '### Community 9 - "Old Orphan"\nCohesion: 0.5\nNodes (2): o1, o2\n\n'
    printf '## Knowledge Gaps\n- anotes\n'
  } >"$dir/GRAPH_REPORT.md"
  printf '{"repo":"graphify-out","version":2,"labels":{"3":{"name":"x","provenance":"derived"}},"anchors":{}}\n' \
    >"$dir/.community-labels.json"
  crlf_if "$dir/GRAPH_REPORT.md" "$eol"
}

for eol in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_wiki_labelable "$box" "$eol"
  rep="$box/$GO_REPORT_REL"
  status="$(run_label "$box" --digest graphify-out)"
  cp "$box/out.txt" "$box/digest.json"
  assert_eq "wiki-label-$eol/digest-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_eq "wiki-label-$eol/digest-offers-slugs-only" "1,3,4" \
    "$(jexpr "$box/digest.json" "Object.keys(d[0].labels_template).sort().join(',')")" "digest: [$(cat "$box/digest.json")]"
  assert_eq "wiki-label-$eol/real-name-preserved" "Beta Things" "$(jexpr "$box/digest.json" "d[0].preserved['2']")"
  # Bare --digest covers the wiki graph too, as build-community-notes does.
  run_label "$box" --digest >/dev/null
  assert_eq "wiki-label-$eol/bare-digest-includes-wiki" "graphify-out" "$(jexpr "$box/out.txt" "d.map(r=>r.repo).join(',')")"

  printf '{"1":"Alpha Notes","3":"Xray Notes","4":"Charlie Notes"}' >"$box/labels.json"
  status="$(run_label "$box" --apply graphify-out --labels "$(to_native "$box/labels.json")")"
  assert_eq "wiki-label-$eol/apply-exit-0" "0" "$status" "out: [$(cat "$box/all.txt")]"
  assert_grep "wiki-label-$eol/slug-renamed" '### Community 1 - "Alpha Notes"' "$rep" "report: [$(cat "$rep")]"
  assert_grep "wiki-label-$eol/derived-renamed" '### Community 3 - "Xray Notes"' "$rep"
  assert_grep "wiki-label-$eol/parent-slug-renamed" '### Community 4 - "Charlie Notes"' "$rep"
  assert_grep "wiki-label-$eol/real-name-kept" '### Community 2 - "Beta Things"' "$rep"
  assert_eq "wiki-label-$eol/hub-list-follows" "1|1|0|0" \
    "$(printf '%s|%s|%s|%s' "$(grep -c '^- Alpha Notes.\?$' "$rep")" "$(grep -c '^- Charlie Notes.\?$' "$rep")" \
      "$(grep -c '^- sports-management cnotes' "$rep")" "$(grep -c '^- x.\?$' "$rep")")"
  assert_eq "wiki-label-$eol/only-hub-section-rewritten" "1" "$(grep -c '^- anotes' "$rep")"
  assert_not_grep "wiki-label-$eol/orphan-dropped" 'Old Orphan' "$rep"
  assert_not_grep "wiki-label-$eol/thin-stays-omitted" '### Community 5 ' "$rep"
  assert_eq "wiki-label-$eol/other-lines-kept" "4" "$(grep -c '^Cohesion: 0.5' "$rep")"
  crs="$(tr -cd '\r' <"$rep" | wc -c | tr -d ' ')"
  lines="$(wc -l <"$rep" | tr -d ' ')"
  assert_eq "wiki-label-$eol/line-endings-kept" "$([[ $eol == crlf ]] && echo "$lines" || echo 0)" "$crs"
  assert_eq "wiki-label-$eol/sidecar" "graphify-out|agent|agent|undefined" \
    "$(jexpr "$box/$GO_SIDECAR_REL" "[d.repo,d.labels['1'].provenance,d.labels['3'].provenance,String(d.labels['5'])].join('|')")" \
    "sidecar: [$(cat "$box/$GO_SIDECAR_REL")]"
  ( BRAIN_ROOT="$(to_native "$box/vault")" node "$(to_native "$STUBS_MJS")" graphify-out ) >"$box/stubs.out" 2>&1
  assert_grep "wiki-label-$eol/stub-regenerated" '"a1"' "$box/vault/graphify-out/communities/_COMMUNITY_Alpha Notes.md" \
    "stubs: [$(ls "$box/vault/graphify-out/communities" 2>/dev/null | tr '\n' ' ')] [$(cat "$box/stubs.out")]"
  run_label "$box" --digest graphify-out >/dev/null
  assert_eq "wiki-label-$eol/second-digest-empty" "0" "$(jexpr "$box/out.txt" "d[0].batches.length")"
  # The next save's 5c carries the agent names across an unchanged rebuild.
  cp "$rep" "$box/prev.md"
  status="$(run_wiki_reconcile "$box")"
  assert_eq "wiki-label-$eol/reconcile-carries" "0|Alpha Notes|agent" \
    "$status|$(grep -o 'Community 1 - "[^"]*"' "$rep" | cut -d'"' -f2)|$(jexpr "$box/$GO_SIDECAR_REL" "d.labels['1'].provenance")" \
    "stderr: [$(cat "$box/err.txt")]"
done

# String community ids: every heading used to read as an orphan to --apply.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_wiki_labelable "$box" lf
sed -i 's/"community":\([0-9]*\)/"community":"\1"/g' "$box/vault/graphify-out/graph.json"
printf '{"1":"Alpha Notes"}' >"$box/labels.json"
status="$(run_label "$box" --apply graphify-out --labels "$(to_native "$box/labels.json")")"
assert_eq "wiki-label-string-ids/exit-0" "0" "$status" "out: [$(cat "$box/all.txt")]"
assert_grep "wiki-label-string-ids/real-name-kept" '### Community 2 - "Beta Things"' "$box/$GO_REPORT_REL" "report: [$(cat "$box/$GO_REPORT_REL")]"
assert_grep "wiki-label-string-ids/renamed" '### Community 1 - "Alpha Notes"' "$box/$GO_REPORT_REL"

# No report: refuse rather than generate a mirror-shaped one.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_wiki_labelable "$box" lf
rm "$box/$GO_REPORT_REL"
printf '{"1":"Alpha Notes"}' >"$box/labels.json"
status="$(run_label "$box" --apply graphify-out --labels "$(to_native "$box/labels.json")")"
assert_eq "wiki-label-no-report/refused" "1" "$status"
if [[ -e "$box/$GO_REPORT_REL" ]]; then fail "wiki-label-no-report/nothing-written" "report appeared"; else pass "wiki-label-no-report/nothing-written"; fi

# Negative control: the slug rule is wiki-only. A mirror heading equal to its
# file's basename stays a name (label-guard counts deriveName output as named).
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
mkdir -p "$box/vault/graphify/demo"
printf '{"nodes":[%s],"links":[]}\n' "$(seq_nodes 3 a 1 src/anotes.ts)" >"$box/vault/graphify/demo/graph.json"
printf '## Communities\n\n### Community 1 - "anotes"\nNodes (3): a1, a2, a3\n' >"$box/vault/graphify/demo/demo-GRAPH_REPORT.md"
run_label "$box" --digest demo >/dev/null
assert_eq "wiki-label-mirror-scope/basename-still-preserved" "anotes" "$(jexpr "$box/out.txt" "d[0].preserved['1']")" \
  "digest: [$(cat "$box/out.txt")]"

# ================================================================= PART N ===
# INNOV-502 — a name reconcile demotes (or a rebuild drops) used to vanish with
# nothing pointing at its replacement, so every [[_COMMUNITY_<old>]] in the wiki
# went dead the same night. The old name now rides as an alias on the stub that
# holds most of the old members (containment |old∩new|/|old| >= 0.5, not
# Jaccard), earlier aliases carry forward, and the label guard's stale count is
# reconcile's own member-overlap test, not id existence.

echo "--- N. demoted names forward as aliases; guard counts by members (INNOV-502) ---"

FRESH_MJS="$REPO_ROOT/brain/bin/freshness.mjs"
dead_links() { # box -> freshness report lines naming _COMMUNITY_ targets
  ( cd "$1" && BRAIN_ROOT="$(to_native "$1/vault")" node "$(to_native "$FRESH_MJS")" --stdout ) 2>/dev/null | grep -F '`_COMMUNITY_' || true
}

# Absorbed: "TillController" (8 members) now sits inside a 132-member cluster —
# containment 1.0, Jaccard ~0.06. Reconcile demotes it to a derived name.
write_absorbed_mirror() { # box [crlf]
  local box="$1" dir="$1/vault/graphify/demo"
  mkdir -p "$dir/communities" "$box/vault/wiki"
  printf '{"nodes":[%s,%s,%s],"links":[]}\n' \
    "$(seq_nodes 8 t 1 src/till.ts)" "$(seq_nodes 124 o 1 src/orders.ts)" "$(seq_nodes 3 s 2 src/side.ts)" >"$dir/graph.json"
  {
    printf '# Graph Report\n\n## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_TillController|TillController]]\n- [[_COMMUNITY_Side Panel|Side Panel]]\n\n'
    printf '## Communities\n'
    printf '### Community 1 - "TillController"\nNodes (8): %s\n\n' "$(seq_list 8 t)"
    printf '### Community 2 - "Side Panel"\nNodes (3): s1, s2, s3\n'
  } >"$dir/demo-GRAPH_REPORT.md"
  crlf_if "$dir/demo-GRAPH_REPORT.md" "${2:-}"
  write_prior_stub "$box" "_COMMUNITY_TillController" "TillController" t1 t2 t3 t4 t5 t6 t7 t8
  crlf_if "$dir/communities/_COMMUNITY_TillController.md" "${2:-}"
  printf 'See [[_COMMUNITY_TillController]].\n' >"$box/vault/wiki/till-note.md"
}

run_forward_suite() { # tag [crlf]
  local tag="$1" box cdir
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_absorbed_mirror "$box" "${2:-}"
  status="$(run_label "$box" --reconcile demo)"
  assert_grep "forward-$tag/tillcontroller-demoted" 'TillController' "$box/err.txt"
  status="$(run_stubs "$box")"
  assert_eq "forward-$tag/stubs-exit-0" "0" "$status" "stderr: [$(cat "$box/stubs.err")]"
  cdir="$box/vault/graphify/demo/communities"
  # INNOV-346 still holds: the derived name never takes the old filename.
  if [[ ! -f "$cdir/_COMMUNITY_TillController.md" ]]; then
    pass "forward-$tag/old-filename-not-reused"
  else
    fail "forward-$tag/old-filename-not-reused" "dir: [$(ls "$cdir" | tr '\n' ' ')]"
  fi
  assert_eq "forward-$tag/old-name-aliased-on-absorbing-stub" "1" \
    "$(grep -l '"_COMMUNITY_TillController"' "$cdir"/*.md 2>/dev/null | xargs grep -l 'community_ids: \[1\]' 2>/dev/null | wc -l | tr -d ' ')" \
    "dir: [$(ls "$cdir" | tr '\n' ' ')]" "stubs: [$(cat "$cdir"/*.md)]"
  assert_eq "forward-$tag/freshness-link-resolves" "" "$(dead_links "$box")"
  # Idempotent: a rerun keeps the alias (carried from its own prior stub) and
  # rewrites nothing. The CRLF variant re-reads the forwarded alias from a
  # CRLF stub, as an autocrlf checkout hands it over.
  local f
  for f in "$cdir"/*.md; do crlf_if "$f" "${2:-}"; done
  cp -r "$cdir" "$box/stubs.before"
  run_stubs "$box" >/dev/null
  assert_eq "forward-$tag/rerun-byte-identical" "" "$(diff -r "$box/stubs.before" "$cdir" 2>&1)"
  assert_grep "forward-$tag/rerun-keeps-alias" '"_COMMUNITY_TillController"' "$(grep -l 'community_ids: \[1\]' "$cdir"/*.md)"
}
run_forward_suite lf
run_forward_suite crlf crlf

# Negative control: without the stub step the old name has no target, i.e.
# freshness can fail on this fixture (a suite that cannot fail proves nothing).
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_absorbed_mirror "$box"
rm -f "$box/vault/graphify/demo/communities/"*.md
assert_ne "forward/control-dead-without-target" "" "$(dead_links "$box")"

# Carry forward: night 1 forwards "Old" (with its own earlier alias "Older") to
# the stub holding its members; night 2 re-clusters again and both still resolve.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir/communities"
printf '{"nodes":[%s,%s],"links":[]}\n' "$(seq_nodes 4 m 1 src/m.ts)" "$(seq_nodes 6 n 1 src/n.ts)" >"$dir/graph.json"
printf '# R\n\n## Communities\n### Community 1 - "First Home"\nNodes (10): m1\n' >"$dir/demo-GRAPH_REPORT.md"
{
  printf -- '---\ngenerated: true\ncommunity_ids: [9]\nnode_count: 4\naliases:\n  - "_COMMUNITY_Older"\nmembers:\n'
  printf '  - "m%d"\n' 1 2 3 4
  printf -- '---\n\n# Old\n'
} >"$dir/communities/_COMMUNITY_Old.md"
run_stubs "$box" >/dev/null
f1="$dir/communities/_COMMUNITY_First Home.md"
assert_grep "carry/night1-old-forwarded" '"_COMMUNITY_Old"' "$f1" "stub: [$(cat "$f1" 2>/dev/null)]"
assert_grep "carry/night1-older-carried" '"_COMMUNITY_Older"' "$f1"
# Night 2: the same nodes now sit in community 7 under a new name. The night-1
# stub is read back CRLF, as an autocrlf vault checks it out.
for f in "$dir/communities/"*.md; do crlf_if "$f" crlf; done
# 15 new members keep Jaccard to the night-1 stub under 0.5, so nothing inherits
# its filename and every old name must travel as an alias.
printf '{"nodes":[%s,%s,%s,%s],"links":[]}\n' "$(seq_nodes 4 m 7 src/m.ts)" "$(seq_nodes 6 n 7 src/n.ts)" "$(seq_nodes 15 p 7 src/p.ts)" "$(seq_nodes 5 q 8 src/q.ts)" >"$dir/graph.json"
printf '# R\n\n## Communities\n### Community 7 - "Second Home"\nNodes (10): m1\n\n### Community 8 - "Unrelated"\nNodes (5): q1\n' >"$dir/demo-GRAPH_REPORT.md"
run_stubs "$box" >/dev/null
holder="$(grep -l 'community_ids: \[7\]' "$dir/communities/"*.md)"
assert_eq "carry/night2-all-old-names-on-one-stub" "3" \
  "$(grep -cE '"_COMMUNITY_(Old|Older|First Home)"' "$holder")" "stub: [$(cat "$holder")]"
assert_not_grep "carry/night2-unrelated-gets-none" '_COMMUNITY_Old' "$dir/communities/_COMMUNITY_Unrelated.md"

# No majority: the old members split three ways (1/3 each), so no alias is made.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir/communities"
printf '{"nodes":[%s,%s,%s],"links":[]}\n' "$(seq_nodes 2 a 1 src/a.ts)" "$(seq_nodes 2 b 2 src/b.ts)" "$(seq_nodes 2 c 3 src/c.ts)" >"$dir/graph.json"
printf '# R\n\n## Communities\n### Community 1 - "Part A"\nNodes (2): a1\n\n### Community 2 - "Part B"\nNodes (2): b1\n\n### Community 3 - "Part C"\nNodes (2): c1\n' >"$dir/demo-GRAPH_REPORT.md"
write_prior_stub "$box" "_COMMUNITY_Split Up" "Split Up" a1 a2 b1 b2 c1 c2
run_stubs "$box" >/dev/null
assert_eq "split/no-alias-without-majority" "0" "$(cat "$dir/communities/"*.md | grep -c 'Split Up')"

# A forwarded name never shadows a live one: "Part A" is live again, so the
# prior stub's alias of that spelling must not land on another stub.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir/communities"
printf '{"nodes":[%s,%s],"links":[]}\n' "$(seq_nodes 2 a 1 src/a.ts)" "$(seq_nodes 10 z 2 src/z.ts)" >"$dir/graph.json"
printf '# R\n\n## Communities\n### Community 1 - "Part A"\nNodes (2): a1\n\n### Community 2 - "Zed"\nNodes (10): z1\n' >"$dir/demo-GRAPH_REPORT.md"
{
  printf -- '---\ngenerated: true\ncommunity_ids: [9]\nnode_count: 4\naliases:\n  - "_COMMUNITY_part a"\nmembers:\n'
  printf '  - "z%d"\n' 1 2 3 4
  printf -- '---\n\n# Gone Name\n'
} >"$dir/communities/_COMMUNITY_Gone Name.md"
run_stubs "$box" >/dev/null
assert_grep "shadow/dead-name-forwarded" '"_COMMUNITY_Gone Name"' "$dir/communities/_COMMUNITY_Zed.md"
assert_not_grep "shadow/live-name-not-forwarded" '_COMMUNITY_part a' "$dir/communities/_COMMUNITY_Zed.md"

# Label guard count == reconcile's demoted count on a full reshuffle: every id
# survives, every member moved (split three ways, so no cluster fits a name).
# The id-only count said 0 stale here.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
mkdir -p "$dir"
printf '{"nodes":[%s,%s,%s,%s,%s,%s,%s,%s,%s],"links":[]}\n' \
  "$(cnode a1 1 src/x.ts)" "$(cnode b1 1 src/x.ts)" "$(cnode g1 1 src/x.ts)" \
  "$(cnode a2 2 src/y.ts)" "$(cnode b2 2 src/y.ts)" "$(cnode g2 2 src/y.ts)" \
  "$(cnode a3 3 src/z.ts)" "$(cnode b3 3 src/z.ts)" "$(cnode g3 3 src/z.ts)" >"$dir/graph.json"
printf '# R\n\n## Communities\n### Community 1 - "Alpha"\nNodes (3): a1, a2, a3\n\n### Community 2 - "Beta"\nNodes (3): b1, b2, b3\n\n### Community 3 - "Gamma"\nNodes (3): g1, g2, g3\n' \
  >"$dir/demo-GRAPH_REPORT.md"
crlf_if "$dir/demo-GRAPH_REPORT.md" crlf
status="$(run_label "$box" --stale demo)"
assert_eq "guard-stale/exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
assert_eq "guard-stale/counts-member-reshuffle" "3 3" "$(cat "$box/out.txt")"
run_label "$box" --reconcile demo >/dev/null
assert_grep "guard-stale/matches-reconcile-demoted" '3 name(s) no longer describe' "$box/err.txt" "stderr: [$(cat "$box/err.txt")]"
# A report that matches its graph counts nothing stale. Reconcile replaced all three
# names with derived filler, which can never be lost, so none count (INNOV-506).
status="$(run_label "$box" --stale demo)"
assert_eq "guard-stale/current-report-zero" "0 0" "$(cat "$box/out.txt")"
# Nothing to conclude: no graph → `unknown`, still exit 0.
rm -f "$dir/graph.json"
status="$(run_label "$box" --stale demo)"
assert_eq "guard-stale/unknown-exit-0" "0|unknown" "$status|$(cat "$box/out.txt")"

# INNOV-506: an unchanged graph whose community ids were re-minted (graphify numbers
# them by size, from scratch, every nightly). Same members, new ids. The human name
# travels by member overlap; the script-derived filler is not a name reconcile keeps
# (remapNames skips it), so it is not a lost name either. Counting it made every
# nightly mirror read "684 of 689 stale" (POS) and file a label-count-regression.
for variant in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  dir="$box/vault/graphify/demo"
  mkdir -p "$dir"
  printf '{"nodes":[%s,%s,%s],"links":[]}\n' "$(seq_nodes 3 x 2 src/x.ts)" "$(seq_nodes 3 y 3 src/y.ts)" "$(seq_nodes 3 z 1 src/z.ts)" >"$dir/graph.json"
  printf '# R\n\n## Communities\n### Community 1 - "x-filler"\nNodes (3): x1, x2, x3\n\n### Community 2 - "y-filler"\nNodes (3): y1, y2, y3\n\n### Community 3 - "Hand Named"\nNodes (3): z1, z2, z3\n\n### Community 4 - "y-hand-edited"\nNodes (3): x1, y1, z1\n' \
    >"$dir/demo-GRAPH_REPORT.md"
  crlf_if "$dir/demo-GRAPH_REPORT.md" "$variant"
  printf '{"version":1,"repo":"demo","labels":{"1":{"name":"x-filler","provenance":"derived"},"2":{"name":"y-filler","provenance":"derived"},"4":{"name":"y-derived","provenance":"derived"}}}\n' \
    >"$dir/.community-labels.json"
  run_label "$box" --stale demo >/dev/null
  # Negative control: before the fix this read "3 4" (both fillers + the gone id).
  # "y-hand-edited" no longer matches its derived record, so it is a human name, and
  # its members are still in the graph, split so no cluster fits: that one IS lost
  # and must still count. (Members gone from the graph would be cruft, INNOV-507.)
  assert_eq "guard-stale/remint-derived-not-counted-$variant" "1 2" "$(cat "$box/out.txt")" "stderr: [$(cat "$box/err.txt")]"
done
# Generic headings only: no name at all, so still nothing to conclude.
printf '# R\n\n## Communities\n### Community 1 - "Community 1"\nNodes (3): z1, z2, z3\n' >"$dir/demo-GRAPH_REPORT.md"
rm -f "$dir/.community-labels.json"
run_label "$box" --stale demo >/dev/null
assert_eq "guard-stale/generic-only-unknown" "unknown" "$(cat "$box/out.txt")"

# INNOV-507: cruft headings. A kept report carries orphan headings (no node for
# their members is left in graph.json) and duplicate headings (the same name and
# members as a heading that survives elsewhere). Neither is a name reconcile can
# lose, so --stale must not count them, and reconcile drops them on absent ids.
# Fixture: 10 orphan, 11 moves to id 2, 12 duplicates 11, 13 real lost (members
# split three ways, no cluster fits), 1 still fits. $1 = id holding the orphan.
write_cruft_mirror() { # box orphan-id [crlf] [id-offset]
  local dir="$1/vault/graphify/demo" o="${4:-0}"
  mkdir -p "$dir"
  printf '{"nodes":[%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s],"links":[]}\n' \
    "$(seq_nodes 3 f $((1 + o)) src/fits.ts)" "$(seq_nodes 3 m $((2 + o)) src/moved.ts)" \
    "$(cnode l1 $((3 + o)) src/p.ts)" "$(cnode p1 $((3 + o)) src/p.ts)" "$(cnode p2 $((3 + o)) src/p.ts)" \
    "$(cnode l2 $((4 + o)) src/q.ts)" "$(cnode q1 $((4 + o)) src/q.ts)" "$(cnode q2 $((4 + o)) src/q.ts)" \
    "$(cnode l3 $((5 + o)) src/r.ts)" "$(cnode r1 $((5 + o)) src/r.ts)" "$(cnode r2 $((5 + o)) src/r.ts)" \
    "$(cnode s1 $((6 + o)) src/s.ts)" "$(cnode s2 $((6 + o)) src/s.ts)" >"$dir/graph.json"
  {
    printf '# R\n\n## Community Hubs (Navigation)\n'
    printf -- '- [[_COMMUNITY_Fits Name|Fits Name]]\n- [[_COMMUNITY_Orphan Name|Orphan Name]]\n'
    printf -- '- [[_COMMUNITY_Moved Name|Moved Name]]\n- [[_COMMUNITY_Lost Name|Lost Name]]\n\n'
    printf '## Communities\n### Community 1 - "Fits Name"\nNodes (3): f1, f2, f3\n\n'
    printf '### Community %d - "Orphan Name"\nNodes (1): gone1\n\n' "$2"
    printf '### Community 11 - "Moved Name"\nNodes (3): m1, m2, m3\n\n'
    printf '### Community 12 - "Moved Name"\nNodes (3): m1, m2, m3\n\n'
    printf '### Community 13 - "Lost Name"\nNodes (3): l1, l2, l3\n'
  } >"$dir/demo-GRAPH_REPORT.md"
  crlf_if "$dir/demo-GRAPH_REPORT.md" "${3:-}"
}
for variant in lf crlf; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  dir="$box/vault/graphify/demo"
  write_cruft_mirror "$box" 10 "$variant"
  run_label "$box" --stale demo >/dev/null
  # Negative control: before the fix this read "3 5" (orphan, duplicate, lost).
  assert_eq "cruft-$variant/stale-skips-orphan-and-duplicate" "1 3" "$(cat "$box/out.txt")" "stderr: [$(cat "$box/err.txt")]"
  status="$(run_label "$box" --reconcile demo)"
  assert_eq "cruft-$variant/reconcile-exit-0" "0" "$status" "stderr: [$(cat "$box/err.txt")]"
  assert_not_grep "cruft-$variant/orphan-heading-dropped" 'Orphan Name' "$dir/demo-GRAPH_REPORT.md" \
    "report: [$(cat "$dir/demo-GRAPH_REPORT.md")]"
  assert_not_grep "cruft-$variant/duplicate-heading-dropped" '### Community 12 - ' "$dir/demo-GRAPH_REPORT.md"
  assert_grep "cruft-$variant/moved-name-at-2" '### Community 2 - "Moved Name"' "$dir/demo-GRAPH_REPORT.md"
  assert_grep "cruft-$variant/moved-name-link-kept" '[[_COMMUNITY_Moved Name|Moved Name]]' "$dir/demo-GRAPH_REPORT.md"
  assert_grep "cruft-$variant/real-lost-heading-kept" '### Community 13 - "Lost Name"' "$dir/demo-GRAPH_REPORT.md"
  assert_eq "cruft-$variant/one-moved-name-heading" "1" "$(grep -c '"Moved Name"' "$dir/demo-GRAPH_REPORT.md")"
  # Next nightly: every id re-minted. The real lost name still counts until /brain:label.
  write_cruft_mirror "$TMPROOT/next-$variant" 10 "" 20
  cp "$TMPROOT/next-$variant/vault/graphify/demo/graph.json" "$dir/graph.json"
  run_label "$box" --stale demo >/dev/null
  assert_eq "cruft-$variant/next-nightly-lost-still-counts" "1 3" "$(cat "$box/out.txt")" "report: [$(cat "$dir/demo-GRAPH_REPORT.md")]"
done
# The orphan on a re-minted live id (fit 0): not counted, and reconcile keeps the
# heading under a derived name, because that id holds a live cluster.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
dir="$box/vault/graphify/demo"
write_cruft_mirror "$box" 6
run_label "$box" --stale demo >/dev/null
assert_eq "cruft/live-orphan-not-counted" "1 3" "$(cat "$box/out.txt")" "stderr: [$(cat "$box/err.txt")]"
run_label "$box" --reconcile demo >/dev/null
assert_grep "cruft/live-orphan-demoted-to-derived" '### Community 6 - "s"' "$dir/demo-GRAPH_REPORT.md" \
  "report: [$(cat "$dir/demo-GRAPH_REPORT.md")]"

# ================================================================= PART O ===
# INNOV-524 — a linked community that splits with no majority leaves a link-only
# "split into" stub under its old name, listing the top 3 successors. It stays
# while a wiki note links it, and is never read as a live community.

echo "--- O. split communities keep linked names alive (INNOV-524) ---"

SPLIT_OLD='_COMMUNITY_Big Cluster'
write_split_report() { # dir name...  (communities 1..n)
  local dir="$1" i=0 n
  shift
  {
    printf '# R\n\n## Communities\n'
    for n in "$@"; do i=$((i + 1)); printf '### Community %d - "%s"\nNodes (1): x\n\n' "$i" "$n"; done
  } >"$dir/demo-GRAPH_REPORT.md"
}
# 100 old members land 40/35/25 in three communities; a fourth holds none.
write_split_mirror() { # box [crlf]
  local box="$1" dir="$1/vault/graphify/demo"
  mkdir -p "$dir/communities" "$box/vault/wiki"
  printf '{"nodes":[%s,%s,%s,%s],"links":[]}\n' "$(seq_nodes 25 c 1 src/c.ts)" "$(seq_nodes 40 a 2 src/a.ts)" \
    "$(seq_nodes 35 b 3 src/b.ts)" "$(seq_nodes 9 z 4 src/z.ts)" >"$dir/graph.json"
  write_split_report "$dir" "Part C" "Part A" "Part B" "Bystander"
  # One member needs JSON escaping: read back wrong, it would grow every night.
  write_prior_stub "$box" "$SPLIT_OLD" "Big Cluster" 'say \"hi\"' \
    $(seq_list 40 a | tr -d ,) $(seq_list 35 b | tr -d ,) $(seq_list 24 c | tr -d ,)
  crlf_if "$dir/communities/$SPLIT_OLD.md" "${2:-}"
  printf 'Code: [[%s|the cluster]]\n' "$SPLIT_OLD" >"$box/vault/wiki/split-note.md"
  crlf_if "$box/vault/wiki/split-note.md" "${2:-}"
}

run_split_suite() { # tag [crlf]
  local tag="$1" box dir f
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_split_mirror "$box" "${2:-}"
  dir="$box/vault/graphify/demo"
  f="$dir/communities/$SPLIT_OLD.md"
  assert_eq "split-$tag/stubs-exit-0" "0" "$(run_stubs "$box")" "stderr: [$(cat "$box/stubs.err")]"
  assert_eq "split-$tag/top-3-successors-with-counts" \
    "- [[_COMMUNITY_Part A|Part A]] — 40 of 100 members
- [[_COMMUNITY_Part B|Part B]] — 35 of 100 members
- [[_COMMUNITY_Part C|Part C]] — 24 of 100 members" "$(grep '^- \[\[' "$f" 2>/dev/null)" "stub: [$(cat "$f" 2>/dev/null)]"
  assert_eq "split-$tag/not-a-live-community" "0" "$(grep -cE '^members:|^community_ids: \[[0-9]' "$f")"
  assert_eq "split-$tag/freshness-no-dead-link" "" "$(dead_links "$box")"
  # Night 2, same graph: kept, byte for byte.
  local s
  for s in "$dir/communities/"*.md; do crlf_if "$s" "${2:-}"; done
  cp -r "$dir/communities" "$box/stubs.before"
  run_stubs "$box" >/dev/null
  assert_eq "split-$tag/rerun-byte-identical" "" "$(diff -r "$box/stubs.before" "$dir/communities" 2>&1)"
  # Night 3: Part A itself breaks up. The successors follow the old members.
  printf '{"nodes":[%s,%s,%s],"links":[]}\n' "$(seq_nodes 25 c 1 src/c.ts)" "$(seq_nodes 10 a 2 src/a.ts)" \
    "$(seq_nodes 35 b 3 src/b.ts)" >"$dir/graph.json"
  write_split_report "$dir" "Part C" "Part A" "Part B"
  run_stubs "$box" >/dev/null
  assert_eq "split-$tag/successors-refreshed" "Part B 35,Part C 24,Part A 10," \
    "$(sed -n 's/^- \[\[.*|\(.*\)\]\] — \([0-9]*\) of 100 members.*/\1 \2/p' "$f" | tr '\n' ',')" "stub: [$(cat "$f" 2>/dev/null)]"
  # A live community takes the name: the stub is that community's.
  write_split_report "$dir" "Part C" "Part A" "Big Cluster"
  cp -r "$box/vault" "$box/vault.split"
  run_stubs "$box" >/dev/null
  assert_not_grep "split-$tag/live-name-replaces-stub" 'split_members' "$f"
  assert_eq "split-$tag/live-name-resolves" "" "$(dead_links "$box")"
  # Nothing links it any more: removed.
  rm -rf "$box/vault"
  mv "$box/vault.split" "$box/vault"
  write_split_report "$dir" "Part C" "Part A" "Part B"
  printf 'no link, only `[[%s]]` as code\n' "$SPLIT_OLD" >"$box/vault/wiki/split-note.md"
  run_stubs "$box" >/dev/null
  assert_eq "split-$tag/unlinked-stub-removed" "gone" "$([[ -f "$f" ]] && echo there || echo gone)"
}
run_split_suite lf
run_split_suite crlf crlf

# Negative controls: no wiki link, or no surviving member, writes no stub.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_split_mirror "$box"
rm "$box/vault/wiki/split-note.md"
run_stubs "$box" >/dev/null
assert_eq "split/no-link-no-stub" "0" "$(cat "$box/vault/graphify/demo/communities/"*.md | grep -c 'Big Cluster')"
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_split_mirror "$box"
printf '{"nodes":[%s],"links":[]}\n' "$(seq_nodes 9 z 4 src/z.ts)" >"$box/vault/graphify/demo/graph.json"
run_stubs "$box" >/dev/null
assert_eq "split/no-survivor-no-stub" "0" "$(cat "$box/vault/graphify/demo/communities/"*.md | grep -c 'Big Cluster')"
assert_ne "split/no-survivor-link-is-dead" "" "$(dead_links "$box")"

# A linked alias of the split stub gets its own stub; a name Windows cannot
# store is folded in the filename and answered by an alias.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_split_mirror "$box"
cdir="$box/vault/graphify/demo/communities"
sed -i 's/^members:/aliases:\n  - "_COMMUNITY_ADR: Tabs"\n  - "_COMMUNITY_Unlinked Alias"\nmembers:/' "$cdir/$SPLIT_OLD.md"
printf 'See [[_COMMUNITY_ADR: Tabs]].\n' >"$box/vault/wiki/split-note.md"
run_stubs "$box" >/dev/null
assert_grep "split/linked-alias-gets-a-stub" '"_COMMUNITY_ADR: Tabs"' "$cdir/_COMMUNITY_ADR- Tabs.md" "dir: [$(ls "$cdir" | tr '\n' ' ')]"
assert_eq "split/linked-alias-resolves" "" "$(dead_links "$box")"
assert_eq "split/unlinked-names-get-none" "0" "$(ls "$cdir" | grep -c 'Big Cluster\|Unlinked Alias')"

# The name is live in another mirror, or in the wiki's own graph: the link
# resolves there, and a second file by that name would make it ambiguous
# (INNOV-519 refuses shared names).
for other in graphify/other graphify-out; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  write_split_mirror "$box"
  mkdir -p "$box/vault/$other/communities"
  printf -- '---\naliases:\n  - "%s"\nmembers:\n  - "q"\n---\n\n# Q\n' "$SPLIT_OLD" >"$box/vault/$other/communities/_COMMUNITY_Q.md"
  run_stubs "$box" >/dev/null
  assert_eq "split/live-in-$other-no-stub" "0" "$(ls "$box/vault/graphify/demo/communities" | grep -c 'Big Cluster')"
done
# A split stub there is not a live answer: this graph still says where its own went.
write_prior_stub "$box" "$SPLIT_OLD" "Big Cluster" $(seq_list 40 a | tr -d ,) $(seq_list 35 b | tr -d ,) $(seq_list 25 c | tr -d ,)
sed -i 's/^members:/split_members:/' "$box/vault/graphify-out/communities/_COMMUNITY_Q.md"
run_stubs "$box" >/dev/null
assert_grep "split/split-elsewhere-does-not-block" 'split_members:' "$box/vault/graphify/demo/communities/$SPLIT_OLD.md"

# The old members regroup: the name becomes an alias of the one holding them.
box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
write_split_mirror "$box"
dir="$box/vault/graphify/demo"
run_stubs "$box" >/dev/null
printf '{"nodes":[%s,%s,%s],"links":[]}\n' "$(seq_nodes 40 a 1 src/a.ts)" "$(seq_nodes 35 b 1 src/b.ts)" "$(seq_nodes 90 y 1 src/y.ts)" >"$dir/graph.json"
write_split_report "$dir" "Regrouped"
run_stubs "$box" >/dev/null
assert_grep "split/regrouped-becomes-alias" "\"$SPLIT_OLD\"" "$dir/communities/_COMMUNITY_Regrouped.md"
assert_eq "split/regrouped-stub-gone" "gone" "$([[ -f "$dir/communities/$SPLIT_OLD.md" ]] && echo there || echo gone)"

# Why 22 majority names still died: a file-shaped name (`x.dto`) was never
# forwarded. It is now when a note links it; unlinked it is still left out, and
# so is a `Community N` placeholder.
for want in 1 0; do
  box="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  dir="$box/vault/graphify/demo"
  mkdir -p "$dir/communities" "$box/vault/wiki"
  printf '{"nodes":[%s,%s],"links":[]}\n' "$(seq_nodes 4 m 1 src/m.ts)" "$(seq_nodes 20 n 1 src/n.ts)" >"$dir/graph.json"
  write_split_report "$dir" "Home"
  write_prior_stub "$box" "_COMMUNITY_discount-mappings.dto" "discount-mappings.dto" m1 m2 m3 m4
  write_prior_stub "$box" "_COMMUNITY_Community 9" "Community 9" m1 m2 m3 m4
  [[ "$want" == 1 ]] && printf '[[_COMMUNITY_discount-mappings.dto]] [[_COMMUNITY_Community 9]]\n' >"$box/vault/wiki/n.md"
  run_stubs "$box" >/dev/null
  assert_eq "file-shaped/forwarded-when-linked-$want" "$want" "$(grep -c '"_COMMUNITY_discount-mappings.dto"' "$dir/communities/_COMMUNITY_Home.md")"
  assert_not_grep "file-shaped/placeholder-never-$want" '_COMMUNITY_Community 9' "$dir/communities/_COMMUNITY_Home.md"
done

# ================================================================= SUMMARY ==
echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]] || exit 1
exit 0
