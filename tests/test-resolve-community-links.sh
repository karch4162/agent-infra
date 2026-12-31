#!/usr/bin/env bash
# test-resolve-community-links.sh — gate for brain/bin/resolve-community-links.mjs (INNOV-519).
#
# Contract under test:
#   - a relabelled community resolves to the stub holding most of its members
#     (name with a space, & and '), with no subagent; exactly half is NOT enough
#   - a stub git records as a rename is still found (INNOV-517)
#   - a name that only ever was an `aliases:` entry is found
#   - past versions that point at different stubs give none
#   - a split community is relinked to the stubs the note cites AND that hold
#     old members; a stub the note cites that holds none is never linked
#   - old members concentrated in two stubs relink to both when nothing is cited
#   - a community with no surviving member and no cited file in a graph is
#     removed; the note citing a file in the graph keeps it (none)
#   - a split stub (`split_members:`, INNOV-524) is never a successor, by resolve or
#     by apply; once it is gone itself, its old members still find the successor
#   - guards: a name two mirrors share, an old name with history in two mirrors,
#     a link followed by a parenthesised note, a split link outside the Code: line
#   - apply edits only the Code: line (found: the link text), keeps CRLF, does
#     not repeat a link already on the line, writes the `Code: none (...)` form
#     for a sole removed link, and refuses the whole batch on one bad verdict
#   - verify-findings.mjs record takes the script's verdicts as they are
#
# Run:  bash tests/test-resolve-community-links.sh   (from anywhere; needs node, git)
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
FRESH="$REPO_ROOT/brain/bin/freshness.mjs"
VF="$REPO_ROOT/brain/bin/verify-findings.mjs"
RCL="$REPO_ROOT/brain/bin/resolve-community-links.mjs"

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT
pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
fail() {
  FAILED=$((FAILED + 1)); echo "FAIL $1"; shift
  local line; for line in "$@"; do echo "     $line"; done
}
check() { # check <name> <cond-exit> <detail>
  if [[ "$2" -eq 0 ]]; then pass "$1"; else fail "$1" "$3"; fi
}

VAULT="$TMPROOT/vault"
C="$VAULT/graphify/r/communities"
mkdir -p "$VAULT/wiki/a" "$C" "$VAULT/graphify/r2/communities"
git init -q "$VAULT"
vgit() { git -C "$VAULT" -c user.name=t -c user.email=t@example.com -c core.autocrlf=false -c core.safecrlf=false "$@"; }
commit() { vgit add -A >/dev/null 2>&1 && vgit commit -qm "$1" >/dev/null 2>&1 || { echo "setup: commit '$1' failed"; exit 1; }; }

stub() { # stub <dir> <name> <crlf:0|1> <ids> <alias-or-empty> <member>...
  local dir="$1" name="$2" nl='\n' ids="$4" alias="$5" m body
  [[ "$3" == 1 ]] && nl='\r\n'
  shift 5
  body="---${nl}generated: true${nl}community_ids: [${ids}]${nl}node_count: $#${nl}aliases:${nl}"
  [[ -n "$alias" ]] && body="${body}  - \"${alias}\"${nl}"
  body="${body}members:${nl}"
  for m in "$@"; do body="${body}  - \"${m}\"${nl}"; done
  printf -- "${body}---${nl}${nl}# ${name}${nl}" >"$dir/_COMMUNITY_${name}.md"
}
split_stub() { # split_stub <name> <crlf:0|1> <member>...  (what build-community-notes.mjs step 5 writes)
  stub "$C" "$1" "$2" '' '' "${@:3}"
  sed -i 's/^members:/split_members:/' "$C/_COMMUNITY_$1.md"
}
note() { # note <name> <crlf:0|1> <source-or-empty> <body-line> <code-line-or-empty>
  local nl='\n' src=''
  [[ "$2" == 1 ]] && nl='\r\n'
  [[ -n "$3" ]] && src="source: $3${nl}"
  printf -- "---${nl}id: $1${nl}tags: [x, y]${nl}${src}last_verified: 2099-01-01${nl}confidence: medium${nl}---${nl}# $1${nl}${nl}%s${nl}" "$4" >"$VAULT/wiki/a/$1.md"
  [[ -n "$5" ]] && printf -- "${nl}%s${nl}" "$5" >>"$VAULT/wiki/a/$1.md"
  return 0
}

# --- history: commit 1 is the old clustering ----------------------------------
stub "$C" "Old & Co's Name" 0 1 '' a1 a2 a3 a4
stub "$C" 'Renamed Stub' 0 2 '' b1 b2 b3 b4
stub "$C" 'Carrier' 0 3 '_COMMUNITY_Alias Only' c1 c2 c3 c4
stub "$C" 'Reused' 0 4 '' d1 d2 d3 d4
stub "$C" 'Twice' 0 5 '' d1 d2 d3 d4
stub "$C" 'Older' 0 14 '' x1 y1 y2 y3
stub "$C" 'Half' 0 5 '' h1 h2 h3 h4
stub "$C" 'Split Cited' 0 6 '' s1 s2 s3 s4 s5 s6
stub "$C" 'Split Conc' 0 7 '' k1 k2 k3 k4 k5 k6 k7 k8 k9 k10
stub "$C" 'Gone' 0 8 '' g1 g2 g3
stub "$C" 'Twin Old' 0 9 '' t1 t2 t3 t4
stub "$C" 'Both Old' 0 10 '' o1 o2
split_stub 'Was Split' 1 b1 b2 b3 b4
stub "$VAULT/graphify/r2/communities" 'Both Old' 0 10 '' o1 o2

note relabel 1 '' 'Relabelled.' "Code: [[_COMMUNITY_Old & Co's Name|the old one]] · [[_COMMUNITY_Part One]]"
note rename 0 '' 'Renamed.' 'Code: [[_COMMUNITY_Renamed Stub]]'
note wassplit 0 '' 'Linked a split stub.' 'Code: [[_COMMUNITY_Was Split]]'
note alias 0 '' 'Alias only.' 'Code: [[_COMMUNITY_Alias Only]]'
note reused 0 '' 'Members drift while the name lives.' 'Code: [[_COMMUNITY_Reused]]'
note twice 0 '' 'Name dies, comes back for other code, dies again.' 'Code: [[_COMMUNITY_Twice]]'
note olderc 0 '' 'Cites `src/stranger.ts`.' 'Code: [[_COMMUNITY_Older]]'
note oldern 0 '' 'Cites nothing.' 'Code: [[_COMMUNITY_Older]]'
note half 0 '' 'Exactly half.' 'Code: [[_COMMUNITY_Half]]'
note split 1 'r/src/one.ts' 'Cites `src/two.ts:14` and runs `npm run build`.' 'Code: [[_COMMUNITY_Split Cited]], [[_COMMUNITY_Part Two]]'
note stranger 0 '' 'Cites `src/stranger.ts` only.' 'Code: [[_COMMUNITY_Split Cited]]'
note conc 0 '' 'Cites nothing.' 'Code: [[_COMMUNITY_Split Conc]]'
note gonesole 1 '' 'The code left the graph.' 'Code: [[_COMMUNITY_Gone]]'
note gonegroup 0 '' 'Two groups.' 'Code: POS [[_COMMUNITY_Part One]] · KDS [[_COMMUNITY_Gone]]'
note goneveto 0 '' 'Cites `src/one.ts`.' 'Code: [[_COMMUNITY_Gone]]'
note twin 0 '' 'Two mirrors share the new name.' 'Code: [[_COMMUNITY_Twin Old]]'
note both 0 '' 'Two mirrors had the old name.' 'Code: [[_COMMUNITY_Both Old]]'
note annot 0 '' 'Annotated.' "Code: [[_COMMUNITY_Old & Co's Name]] (\`Foo\`)"
note body 0 '' 'See [[_COMMUNITY_Split Conc]] for more.' 'Code: [[_COMMUNITY_Part One]]'
note bodyfound 0 '' 'See [[_COMMUNITY_Renamed Stub]] for more.' ''
note dedupe 0 '' 'Both names.' 'Code: [[_COMMUNITY_Renamed Stub]] [[_COMMUNITY_Renamed New]]'
note never 0 '' 'See [[Gone Note]].' 'Code: [[_COMMUNITY_Never Was]]'
commit old

# --- commit 2: the rebuild. Every old name is gone; "Reused" gets new members --
rm -f "$C"/*.md "$VAULT/graphify/r2/communities"/*.md
stub "$C" 'New Name' 1 21 '' a1 a2 a3 z9
stub "$C" 'Renamed New' 0 2 '' b1 b2 b3 b4
stub "$C" 'Alias Heir' 0 23 '' c1 c2 c3
stub "$C" 'Reused' 0 4 '' e1 e2 e3 e4
stub "$C" 'D Home' 0 24 '' d1 d2 d3
stub "$C" 'E Home' 0 25 '' e1 e2 e3
stub "$C" 'Half Heir' 0 26 '' h1 h2
split_stub 'Half Shell' 1 h1 h2 h3 h4 # read as live, it would be Half's one successor
stub "$C" 'Part One' 0 11 '' s1 s2 s3
stub "$C" 'Part Two' 0 12 '' s4 s5
stub "$C" 'Stranger' 0 13 '' x1
stub "$C" 'Conc A' 0 27 '' k1 k2 k3 k4 k5
stub "$C" 'Conc B' 0 28 '' k6 k7 k8 k9 k10
stub "$C" 'Twin' 0 29 '' t1 t2 t3
stub "$VAULT/graphify/r2/communities" 'Twin' 0 1 '' q1
cat >"$VAULT/graphify/r/graph.json" <<'EOF'
{"nodes":[
 {"id":"1","label":"one.ts","source_file":"src/one.ts","community":11},
 {"id":"2","label":"One","source_file":"src/one.ts","community":11},
 {"id":"3","label":"two.ts","source_file":"src/two.ts","community":12},
 {"id":"4","label":"Two","source_file":"src/two.ts","community":12},
 {"id":"5","label":"stranger.ts","source_file":"src/stranger.ts","community":13},
 {"id":"6","label":"Stranger","source_file":"src/stranger.ts","community":13}]}
EOF
commit rebuild
# The fixture must exercise the INNOV-517 case: with rename detection, plain
# `git log --diff-filter=D` does not list the renamed stub as deleted.
vgit -c diff.renames=true log --diff-filter=D --format= --name-only -- graphify >"$TMPROOT/deleted.txt" 2>/dev/null
check "fixture/rename-hidden-from-plain-log" "$(! grep -q 'Renamed Stub' "$TMPROOT/deleted.txt" && grep -q 'Carrier' "$TMPROOT/deleted.txt"; echo $?)" "deleted: [$(cat "$TMPROOT/deleted.txt")]"

# --- commits 3, 4: "Twice" comes back for other code, then both names die -------
stub "$C" 'Twice' 0 5 '' e1 e2 e3 e4
stub "$C" 'Older' 0 14 '' n1 n2 n3 n4
commit twice-returns
rm -f "$C/_COMMUNITY_Reused.md" "$C/_COMMUNITY_Twice.md" "$C/_COMMUNITY_Older.md"
commit drop-reused

# --- resolve -------------------------------------------------------------------
BRAIN_ROOT="$VAULT" node "$FRESH" --json >"$TMPROOT/scan.json" 2>/dev/null
BRAIN_ROOT="$VAULT" node "$VF" queue "$TMPROOT/scan.json" --max 99 >"$TMPROOT/q.jsonl" 2>"$TMPROOT/q.err"
BRAIN_ROOT="$VAULT" node "$RCL" resolve "$TMPROOT/q.jsonl" >"$TMPROOT/v.jsonl" 2>"$TMPROOT/v.err"; rc=$?
check "resolve/runs" "$([[ $rc -eq 0 && -s "$TMPROOT/v.jsonl" ]]; echo $?)" "rc=$rc err: [$(cat "$TMPROOT/v.err" "$TMPROOT/q.err")]"
# One line per verdict: note|target|verdict|replacement(s)|tier|reason
node -e 'for (const l of require("fs").readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean)) { const v=JSON.parse(l);
  console.log([v.note.replace(/^wiki\/a\/|\.md$/g,""),v.target,v.verdict,v.replacement||(v.replacements||[]).join("+"),v.evidence&&v.evidence.tier||"",v.reason].join("|")) }' \
  "$TMPROOT/v.jsonl" >"$TMPROOT/v.txt" 2>/dev/null
has() { grep -qF -- "$1" "$TMPROOT/v.txt"; echo $?; }
ALL="$(cat "$TMPROOT/v.txt")"

check "tier1/relabel-special-chars" "$(has "relabel|_COMMUNITY_Old & Co's Name|found|_COMMUNITY_New Name|1|")" "$ALL"
check "tier1/git-rename-still-found" "$(has 'rename|_COMMUNITY_Renamed Stub|found|_COMMUNITY_Renamed New|1|')" "$ALL"
check "tier1/alias-only-name" "$(has 'alias|_COMMUNITY_Alias Only|found|_COMMUNITY_Alias Heir|1|')" "$ALL"
check "tier1/old-split-stub-finds-successor" "$(has 'wassplit|_COMMUNITY_Was Split|found|_COMMUNITY_Renamed New|1|')" "$ALL"
check "guard/split-stub-is-never-a-successor" "$(! grep -q 'Half Shell' "$TMPROOT/v.jsonl"; echo $?)" "$(grep 'Half Shell' "$TMPROOT/v.jsonl")"
check "tier1/found-outside-code-line" "$(has 'bodyfound|_COMMUNITY_Renamed Stub|found|_COMMUNITY_Renamed New|1|')" "$ALL"
check "tier1/versions-disagree-none" "$([[ "$(has 'twice|_COMMUNITY_Twice|none||')" == 0 ]] && grep -F 'twice|' "$TMPROOT/v.txt" | grep -q 'different communities'; echo $?)" "$ALL"
# Negative control: the same two member sets on a name that never died in between
# are drift, not a reused label. Only the set it died with counts.
check "tier1/drift-while-alive-is-one-version" "$(has 'reused|_COMMUNITY_Reused|found|_COMMUNITY_E Home|1')" "$ALL"
check "tier1/exactly-half-is-not-a-majority" "$([[ "$(has 'half|_COMMUNITY_Half|none||')" == 0 ]] && grep -F 'half|' "$TMPROOT/v.txt" | grep -q 'no majority'; echo $?)" "$ALL"
check "tier2/cited-and-overlap-relinks-both" "$(has 'split|_COMMUNITY_Split Cited|split|_COMMUNITY_Part One+_COMMUNITY_Part Two|2|')" "$ALL"
check "tier2/cited-without-overlap-none" "$(has 'stranger|_COMMUNITY_Split Cited|none||')" "$ALL"
check "tier2/never-links-the-stranger" "$(! grep -q 'split|.*_COMMUNITY_Stranger' "$TMPROOT/v.txt"; echo $?)" "$ALL"
# "Older" last died holding n1..n4, which are in no stub; an earlier use of the
# name held x1, now in Stranger. That is not overlap with the community the link
# meant (tier 2), but it does mean the name's code is not all gone (tier 3).
check "tier2/older-version-member-is-not-overlap" "$(has 'olderc|_COMMUNITY_Older|none||')" "$ALL"
check "tier3/older-version-still-in-a-stub-keeps-link" "$(has 'oldern|_COMMUNITY_Older|none||')" "$ALL"
check "tier2/concentrated-members" "$(has 'conc|_COMMUNITY_Split Conc|split|_COMMUNITY_Conc A+_COMMUNITY_Conc B|2|')" "$ALL"
check "tier3/gone-removed" "$([[ "$(has 'gonesole|_COMMUNITY_Gone|removed||3|')" == 0 && "$(has 'gonegroup|_COMMUNITY_Gone|removed||3|')" == 0 ]]; echo $?)" "$ALL"
check "tier3/cited-in-graph-keeps-link" "$([[ "$(has 'goneveto|_COMMUNITY_Gone|none||')" == 0 ]] && grep -F 'goneveto|' "$TMPROOT/v.txt" | grep -q 'cites code in the r graph'; echo $?)" "$ALL"
check "guard/replacement-name-in-two-mirrors" "$([[ "$(has 'twin|_COMMUNITY_Twin Old|none||')" == 0 ]] && grep -F 'twin|' "$TMPROOT/v.txt" | grep -q 'r and r2 both'; echo $?)" "$ALL"
check "guard/old-name-in-two-mirrors" "$([[ "$(has 'both|_COMMUNITY_Both Old|none||')" == 0 ]] && grep -F 'both|' "$TMPROOT/v.txt" | grep -q 'existed in 2 mirrors'; echo $?)" "$ALL"
check "guard/annotated-link-none" "$([[ "$(has "annot|_COMMUNITY_Old & Co's Name|none||")" == 0 ]] && grep -F 'annot|' "$TMPROOT/v.txt" | grep -q 'parentheses'; echo $?)" "$ALL"
check "guard/split-outside-code-line-none" "$([[ "$(has 'body|_COMMUNITY_Split Conc|none||')" == 0 ]] && grep -F 'body|' "$TMPROOT/v.txt" | grep -q 'outside the Code: line'; echo $?)" "$ALL"
check "guard/no-history-none" "$(has 'never|_COMMUNITY_Never Was|none||')" "$ALL"
check "resolve/ignores-note-links" "$(! grep -q 'Gone Note' "$TMPROOT/v.txt"; echo $?)" "$ALL"

# --- apply ---------------------------------------------------------------------
sums() { (cd "$VAULT/wiki/a" && cksum ./*.md); }
sums >"$TMPROOT/before.sum"
BRAIN_ROOT="$VAULT" node "$RCL" apply "$TMPROOT/v.jsonl" --dry-run >"$TMPROOT/dry.txt" 2>&1; rc=$?
check "apply/dry-run-writes-nothing" "$([[ $rc -eq 0 ]] && grep -q '^PROPOSED ' "$TMPROOT/dry.txt" && sums | cmp -s - "$TMPROOT/before.sum"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/dry.txt")]"

# One bad verdict refuses the batch: nothing is written, the good ones included.
{ cat "$TMPROOT/v.jsonl"; echo '{"note":"wiki/a/half.md","kind":"dead-link","target":"_COMMUNITY_Half","verdict":"found","replacement":"_COMMUNITY_No Such Stub","reason":"typo"}'; } >"$TMPROOT/bad.jsonl"
BRAIN_ROOT="$VAULT" node "$RCL" apply "$TMPROOT/bad.jsonl" >"$TMPROOT/bad.txt" 2>&1; rc=$?
check "apply/refuses-unknown-replacement" "$([[ $rc -ne 0 ]] && grep -q '^REFUSED wiki/a/half.md' "$TMPROOT/bad.txt" && sums | cmp -s - "$TMPROOT/before.sum"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/bad.txt")]"
echo '{"note":"wiki/a/twin.md","kind":"dead-link","target":"_COMMUNITY_Twin Old","verdict":"found","replacement":"_COMMUNITY_Twin","reason":"forced"}' >"$TMPROOT/twin.jsonl"
BRAIN_ROOT="$VAULT" node "$RCL" apply "$TMPROOT/twin.jsonl" >"$TMPROOT/bad.txt" 2>&1; rc=$?
check "apply/refuses-name-two-mirrors-share" "$([[ $rc -ne 0 ]] && sums | cmp -s - "$TMPROOT/before.sum"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/bad.txt")]"

echo '{"note":"wiki/a/half.md","kind":"dead-link","target":"_COMMUNITY_Half","verdict":"found","replacement":"_COMMUNITY_Half Shell","reason":"forced"}' >"$TMPROOT/shell.jsonl"
BRAIN_ROOT="$VAULT" node "$RCL" apply "$TMPROOT/shell.jsonl" >"$TMPROOT/bad.txt" 2>&1; rc=$?
check "apply/refuses-split-stub" "$([[ $rc -ne 0 ]] && grep -q 'is a split stub' "$TMPROOT/bad.txt" && sums | cmp -s - "$TMPROOT/before.sum"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/bad.txt")]"

BRAIN_ROOT="$VAULT" node "$RCL" apply "$TMPROOT/v.jsonl" >"$TMPROOT/apply.txt" 2>&1; rc=$?
check "apply/runs" "$([[ $rc -eq 0 ]] && grep -q '^APPLIED ' "$TMPROOT/apply.txt"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/apply.txt")]"
line() { grep -F -- "$2" "$VAULT/wiki/a/$1.md" | tr -d '\r'; } # line <note> <needle>
is() { # is <name> <note> <needle> <expected whole line>
  check "$1" "$([[ "$(line "$2" "$3")" == "$4" ]]; echo $?)" "got: [$(line "$2" "$3")] file: [$(tr -d '\r' <"$VAULT/wiki/a/$2.md" | tail -3)]"
}
is "apply/found-keeps-display-text" relabel 'Code:' 'Code: [[_COMMUNITY_New Name|the old one]] · [[_COMMUNITY_Part One]]'
is "apply/found-in-body-text" bodyfound 'See' 'See [[_COMMUNITY_Renamed New]] for more.'
is "apply/found-does-not-repeat-a-link" dedupe 'Code:' 'Code: [[_COMMUNITY_Renamed New]]'
is "apply/split-does-not-repeat-a-link" split 'Code:' 'Code: [[_COMMUNITY_Part One]], [[_COMMUNITY_Part Two]]'
is "apply/split-to-two" conc 'Code:' 'Code: [[_COMMUNITY_Conc A]] [[_COMMUNITY_Conc B]]'
is "apply/sole-removed-link-says-none" gonesole 'Code:' 'Code: none (the code this note cites is outside the graph)'
is "apply/removed-link-drops-its-empty-group" gonegroup 'Code:' 'Code: POS [[_COMMUNITY_Part One]]'
is "apply/none-verdict-untouched" half 'Code:' 'Code: [[_COMMUNITY_Half]]'
# CRLF notes stay CRLF on every line, the edited one included.
crs() { tr -cd '\r' <"$VAULT/wiki/a/$1.md" | wc -c | tr -d ' '; }
lfs() { tr -cd '\n' <"$VAULT/wiki/a/$1.md" | wc -c | tr -d ' '; }
crlf_ok() { [[ "$(crs "$1")" -gt 0 && "$(crs "$1")" == "$(lfs "$1")" ]]; }
check "apply/crlf-kept" "$(crlf_ok relabel && crlf_ok split && crlf_ok gonesole; echo $?)" "relabel: $(crs relabel) CR / $(lfs relabel) LF"
check "apply/lf-note-gains-no-cr" "$([[ "$(crs rename)" == 0 && "$(crs conc)" == 0 ]]; echo $?)" "rename.md: $(crs rename) CR"
# Nothing but the one line changes: every touched note is a 1-line diff, and no other file moved.
vgit diff --numstat >"$TMPROOT/numstat.txt" 2>/dev/null
check "apply/one-line-per-note" "$([[ "$(grep -c '' "$TMPROOT/numstat.txt")" == 11 && "$(grep -vc '^1	1	wiki/a/' "$TMPROOT/numstat.txt")" == 0 ]]; echo $?)" "numstat: [$(cat "$TMPROOT/numstat.txt")]"

# --- the verdicts are what verify-findings.mjs record takes --------------------
BRAIN_ROOT="$VAULT" node "$FRESH" --json >"$TMPROOT/scan2.json" 2>/dev/null
BRAIN_ROOT="$VAULT" node "$VF" record "$TMPROOT/scan2.json" "$TMPROOT/v.jsonl" --pr 7 >"$TMPROOT/r.txt" 2>&1; rc=$?
check "record/takes-script-verdicts" "$([[ $rc -eq 0 ]] && grep -q '"verdict": "split"' "$VAULT/logs/verify-findings.json" && grep -q '"verdict": "removed"' "$VAULT/logs/verify-findings.json" && grep -q '"_COMMUNITY_Conc B"' "$VAULT/logs/verify-findings.json"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"
# Applied links are gone from the queue; the could-not-tell ones are carried, not re-queued.
BRAIN_ROOT="$VAULT" node "$VF" queue "$TMPROOT/scan2.json" >"$TMPROOT/q2.jsonl" 2>/dev/null
check "queue/applied-links-left" "$(! grep -q 'Renamed Stub\|wiki/a/conc.md\|gonesole' "$TMPROOT/q2.jsonl" && grep -F '"note":"wiki/a/half.md"' "$TMPROOT/q2.jsonl" | grep -q '"carried"'; echo $?)" "q2: [$(cat "$TMPROOT/q2.jsonl")]"

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]] || exit 1
exit 0
