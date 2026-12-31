#!/usr/bin/env bash
# test-verify-findings.sh — gate for brain/bin/verify-findings.mjs (INNOV-371).
#
# Contract under test:
#   - record writes one record per judged item (blob, date, pr, subtype, drift)
#   - queue carries a recorded item whose note is unchanged: not counted
#     against --max, flagged "carried"
#   - an edited note is re-queued (negative control for the carry-over)
#   - CRLF→LF re-encoding alone does not invalidate (blob is LF-normalized)
#   - a record past --ttl-days is re-queued
#   - invalid verdicts refuse the whole batch and write nothing
#   - prior records whose item left the queue are pruned; this run's are kept
#   - logs/ (where the file lives) is on the template .saveinclude
#   - the dead-link brief searches community stubs by old members (INNOV-402)
#
# Run:  bash tests/test-verify-findings.sh   (from anywhere; needs node)
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
FRESH="$REPO_ROOT/brain/bin/freshness.mjs"
VF="$REPO_ROOT/brain/bin/verify-findings.mjs"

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
mkdir -p "$VAULT/wiki" "$VAULT/code"
echo x >"$VAULT/code/x.ts"  # the anchor every note() carries: checkable by code
FIND="$VAULT/logs/verify-findings.json"
note() { # note <name> <crlf:0|1> <last_verified> <confidence> <body>
  local nl='\n'; [[ "$2" == 1 ]] && nl='\r\n'
  printf -- "---${nl}id: $1${nl}tags: [x, y]${nl}last_verified: $3${nl}confidence: $4${nl}source: code/x.ts${nl}---${nl}# $1${nl}$5${nl}" >"$VAULT/wiki/$1.md"
}
note a 0 2020-01-01 medium 'Retry limit is 3.'
note b 1 2020-06-01 medium 'CRLF claim.'
note c 0 2099-01-01 low 'Low confidence only.'
note d 0 2099-01-01 medium 'See [[Gone Target]].'

scan() { BRAIN_ROOT="$VAULT" node "$FRESH" --json >"$TMPROOT/scan.json" 2>/dev/null; }
queue() { BRAIN_ROOT="$VAULT" node "$VF" queue "$TMPROOT/scan.json" "$@" >"$TMPROOT/q.txt" 2>"$TMPROOT/q.err"; }
# qcount <carried|work> [note] → number of queue lines
qcount() {
  node -e 'const [f,want,note]=process.argv.slice(1);
    const l=require("fs").readFileSync(f,"utf8").split("\n").filter(Boolean).map(JSON.parse)
      .filter(x=>(want==="carried")===!!x.carried).filter(x=>!note||x.note===note);
    process.stdout.write(String(l.length))' "$TMPROOT/q.txt" "$1" "${2:-}" 2>/dev/null || echo ERR
}
record() { BRAIN_ROOT="$VAULT" node "$VF" record "$TMPROOT/scan.json" "$TMPROOT/v.jsonl" "$@" >"$TMPROOT/r.txt" 2>&1; }
field() { # field <note> <expr on record r> → value
  node -e 'const [f,n,e]=process.argv.slice(1);
    const r=JSON.parse(require("fs").readFileSync(f,"utf8")).find(x=>x.note===n);
    process.stdout.write(String(r===undefined?"MISSING":eval(e)))' "$FIND" "$1" "$2" 2>/dev/null || echo ERR
}

# --- 1. empty store: nothing carried, --max slices work ----------------------
scan; queue --max 2
check "queue/no-store-work" "$([[ "$(qcount work)" == 2 && "$(qcount carried)" == 0 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt" "$TMPROOT/q.err")]"
queue
check "queue/dead-link-first" "$([[ "$(head -1 "$TMPROOT/q.txt")" == *'"kind":"dead-link"'* ]]; echo $?)" "first: [$(head -1 "$TMPROOT/q.txt")]"

# --- 2. invalid verdicts refuse the batch -------------------------------------
printf '%s\n' '{"note":"wiki/a.md","kind":"claim","verdict":"cannot-tell","reason":"no subtype"}' >"$TMPROOT/v.jsonl"
record; rc=$?
check "record/refuses-missing-subtype" "$([[ $rc -ne 0 && ! -e "$FIND" ]]; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"
printf '%s\n' '{"note":"wiki/a.md","kind":"claim","verdict":"cannot-tell","subtype":"line-drift","reason":"moved"}' >"$TMPROOT/v.jsonl"
record; rc=$?
check "record/refuses-drift-without-pairs" "$([[ $rc -ne 0 && ! -e "$FIND" ]]; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"

printf '%s
' '{"note":"wiki/../../outside.md","kind":"dead-link","target":"x","verdict":"none","reason":"escape"}' >"$TMPROOT/v.jsonl"
printf 'x
' >"$TMPROOT/outside.md"
record; rc=$?
check "record/refuses-path-escape" "$([[ $rc -ne 0 && ! -e "$FIND" ]]; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"

printf '%s
' '{"note":"wiki/d.md","kind":"dead-link","target":"Gone Target","verdict":"draft","reason":"no replacement named"}' >"$TMPROOT/v.jsonl"
record; rc=$?
check "record/refuses-draft-without-replacement" "$([[ $rc -ne 0 && ! -e "$FIND" ]]; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"

# --- 3. record one per judged item --------------------------------------------
cat >"$TMPROOT/v.jsonl" <<'EOF'
{"note":"wiki/a.md","kind":"claim","verdict":"cannot-tell","subtype":"line-drift","drift":[{"old":"src/x.ts:10","new":"src/x.ts:14"}],"reason":"LINE DRIFT: moved","evidence":{"refs":["repo/src/x.ts:14"],"branch":"main","sha":"abc1234"}}
{"note":"wiki/b.md","kind":"claim","verdict":"cannot-tell","subtype":"anchor-unverifiable","reason":"repo foo not checked out"}
{"note":"wiki/d.md","kind":"dead-link","target":"Gone Target","verdict":"none","reason":"no candidate"}
EOF
record --pr 42; rc=$?
check "record/writes" "$([[ $rc -eq 0 && "$(node -e 'process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).length))' "$FIND")" == 3 ]]; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"
check "record/fields" "$([[ "$(field wiki/a.md 'r.pr+"|"+r.subtype+"|"+r.drift[0].new+"|"+r.evidence.sha+"|"+r.blob.length')" == '42|line-drift|src/x.ts:14|abc1234|40' ]]; echo $?)" "got: [$(field wiki/a.md 'JSON.stringify(r)')]"
check "record/dead-link-target" "$([[ "$(field wiki/d.md 'r.target+"|"+r.verdict')" == 'Gone Target|none' ]]; echo $?)" "got: [$(field wiki/d.md 'JSON.stringify(r)')]"

cp "$FIND" "$TMPROOT/before.json"
printf '%s
' '{"note":"wiki/c.md","kind":"claim","verdict":"holds","reason":"ok"}' '{"note":"wiki/a.md","kind":"claim","verdict":"maybe","reason":"bad"}' >"$TMPROOT/v.jsonl"
record; rc=$?
check "record/refusal-keeps-store" "$([[ $rc -ne 0 ]] && cmp -s "$FIND" "$TMPROOT/before.json"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"

# --- 4. second run: judged items carried, --max spent on new ones only --------
scan; queue --max 1
check "queue/carries-judged" "$([[ "$(qcount carried)" == 3 && "$(qcount work)" == 1 && "$(qcount work wiki/c.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
check "queue/carried-verdict" "$(grep -q '"carried":{"verdict":"cannot-tell","subtype":"anchor-unverifiable"' "$TMPROOT/q.txt"; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"

# --- 5. CRLF→LF alone keeps the verdict; a real edit drops it -----------------
node -e 'const f=process.argv[1],fs=require("fs");fs.writeFileSync(f,fs.readFileSync(f,"utf8").replace(/\r\n/g,"\n"))' "$VAULT/wiki/b.md"
scan; queue
check "queue/crlf-reencode-still-carried" "$([[ "$(qcount carried wiki/b.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
note b 1 2020-06-01 medium 'CRLF claim, edited.'
scan; queue
check "queue/edited-note-requeued" "$([[ "$(qcount work wiki/b.md)" == 1 && "$(qcount carried wiki/b.md)" == 0 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"

# --- 6. TTL ------------------------------------------------------------------
node -e 'const f=process.argv[1],fs=require("fs");const a=JSON.parse(fs.readFileSync(f,"utf8"));
  a.find(r=>r.note==="wiki/d.md").date="2000-01-01";fs.writeFileSync(f,JSON.stringify(a))' "$FIND"
queue
check "queue/expired-requeued" "$([[ "$(qcount work wiki/d.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
queue --ttl-days 100000
check "queue/ttl-flag" "$([[ "$(qcount carried wiki/d.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"

# --- 7. prune: an item that left the queue loses its prior record -------------
note a 0 2099-01-01 medium 'Retry limit is 3.'   # "bumped": no longer stale
scan
printf '%s\n' '{"note":"wiki/c.md","kind":"claim","verdict":"holds","reason":"repo/src/y.ts:3","evidence":{"refs":["repo/src/y.ts:3"],"branch":"main","sha":"def5678"}}' >"$TMPROOT/v.jsonl"
note c 0 2099-01-01 medium 'Low confidence only.'  # applied: low → medium
scan; record; rc=$?
check "record/prunes-applied" "$([[ $rc -eq 0 && "$(field wiki/a.md 'r')" == MISSING ]]; echo $?)" "a: [$(field wiki/a.md 'JSON.stringify(r)')]"
check "record/keeps-this-run" "$([[ "$(field wiki/c.md 'r.verdict+"|"+r.pr')" == 'holds|null' ]]; echo $?)" "c: [$(field wiki/c.md 'JSON.stringify(r)')]"
check "record/keeps-still-queued" "$([[ "$(field wiki/d.md 'r.verdict')" == none ]]; echo $?)" "d: [$(field wiki/d.md 'JSON.stringify(r)')]"

printf '%s
' '{"note":"wiki/d.md","kind":"dead-link","target":"Gone Target","verdict":"draft","replacement":"gone-target-draft","reason":"only a draft"}' >"$TMPROOT/v.jsonl"
record
check "record/keeps-replacement" "$([[ "$(field wiki/d.md 'r.verdict+"|"+r.replacement')" == 'draft|gone-target-draft' ]]; echo $?)" "d: [$(field wiki/d.md 'JSON.stringify(r)')]"

# --- 7b. a dead-link verdict is keyed on the target side too (INNOV-398) ------
# A relabel regenerates community stubs without touching the linking note; a
# stored `none` must be re-judged, not carried. Stub written CRLF (vault is autocrlf).
printf '%s\n' '{"note":"wiki/d.md","kind":"dead-link","target":"Gone Target","verdict":"none","reason":"no candidate"}' \
  '{"note":"wiki/b.md","kind":"claim","verdict":"cannot-tell","subtype":"anchor-unverifiable","reason":"repo foo not checked out"}' >"$TMPROOT/v.jsonl"
record
scan; queue
check "queue/dead-link-carried-unchanged" "$([[ "$(qcount carried wiki/d.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
mkdir -p "$VAULT/graphify/r/communities"
printf -- '---\r\naliases:\r\n  - _COMMUNITY_Gone Target\r\n---\r\n# stub\r\n' >"$VAULT/graphify/r/communities/_COMMUNITY_Old Name.md"
queue
check "queue/relabel-requeues-dead-link" "$([[ "$(qcount work wiki/d.md)" == 1 && "$(qcount carried wiki/d.md)" == 0 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
check "queue/relabel-keeps-claims-carried" "$([[ "$(qcount carried wiki/b.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
record
queue
check "queue/rejudged-dead-link-carried" "$([[ "$(qcount carried wiki/d.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
# An alias-only change (rename-protected stub, same filename) also re-queues.
printf -- '---\r\naliases:\r\n  - _COMMUNITY_Other Label\r\n---\r\n# stub\r\n' >"$VAULT/graphify/r/communities/_COMMUNITY_Old Name.md"
queue
check "queue/alias-change-requeues-dead-link" "$([[ "$(qcount work wiki/d.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"

# --- 7c. community links go to the resolver, not a subagent (INNOV-519) -------
# A dead [[_COMMUNITY_*]] link has no stub by name or alias, so only the old
# stub's members can point at its successor. INNOV-402 put that member count in
# the subagent brief; INNOV-519 moved it to resolve-community-links.mjs
# (tests/test-resolve-community-links.sh). The skill must send them there, and
# the brief must no longer tell a subagent to do the count.
SKILL7="$(tr -d '\r' <"$REPO_ROOT/brain/skills/verify/SKILL.md")"
BRIEF="$(grep -F '**Dead link:**' <<<"$SKILL7")"
for want in 'resolve-community-links.mjs" resolve' 'resolve-community-links.mjs apply' '`split`' '`removed`'; do
  check "skill/community-links-scripted:$want" "$([[ "$SKILL7" == *"$want"* ]]; echo $?)" "verify/SKILL.md must carry: $want"
done
check "skill/dead-link-brief-no-member-count" "$([[ -n "$BRIEF" && "$BRIEF" != *'members:'* && "$BRIEF" != *'diff-filter'* ]]; echo $?)" "verify/SKILL.md dead-link brief still tells a subagent to count stub members"

# --- 7d. --path narrows work items only; record keeps the rest (INNOV-484) ---
mkdir -p "$VAULT/wiki/kds" "$VAULT/wiki/kds-legacy" "$VAULT/wiki/pos"
note kds/k1 1 2019-01-01 medium 'KDS claim one.'
note kds/k2 0 2019-06-01 medium 'KDS claim two.'
note kds-legacy/l1 0 2018-01-01 medium 'Not under wiki/kds/.'
note pos/p1 1 2018-06-01 medium 'POS claim.'
# under <prefix> → "work count under prefix|work count outside it"
split() {
  node -e 'const [f,p]=process.argv.slice(1);
    const w=require("fs").readFileSync(f,"utf8").split("\n").filter(Boolean).map(JSON.parse).filter(x=>!x.carried);
    const n=w.filter(x=>x.note.startsWith(p)).length; process.stdout.write(n+"|"+(w.length-n))' "$TMPROOT/q.txt" "$1" 2>/dev/null || echo ERR
}
scan; queue
check "path/control-unfiltered-has-others" "$([[ "$(split wiki/kds/)" == 2\|* && "$(split wiki/kds/)" != '2|0' ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
queue --path wiki/kds/
check "path/only-prefix" "$([[ "$(split wiki/kds/)" == '2|0' ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt" "$TMPROOT/q.err")]"
queue --path wiki/kds
check "path/folder-boundary" "$([[ "$(split wiki/kds/)" == '2|0' ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
queue --path wiki/kds/ --max 1
check "path/max-after-filter" "$([[ "$(split wiki/kds/)" == '1|0' && "$(qcount work wiki/kds/k1.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
queue --path wiki/kds/ --path wiki/pos
check "path/repeatable" "$([[ "$(split wiki/kds/)" == '2|1' && "$(qcount work wiki/pos/p1.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
check "path/carried-unfiltered" "$([[ "$(qcount carried wiki/b.md)" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"

# A --path run records against the full scan: verdicts outside the prefix stay.
printf '%s\n' '{"note":"wiki/pos/p1.md","kind":"claim","verdict":"cannot-tell","subtype":"anchor-unverifiable","reason":"pos repo not checked out"}' >"$TMPROOT/v.jsonl"
record
printf '%s\n' '{"note":"wiki/kds/k1.md","kind":"claim","verdict":"cannot-tell","subtype":"anchor-unverifiable","reason":"kds repo not checked out"}' >"$TMPROOT/v.jsonl"
scan; queue --path wiki/kds/; record; rc=$?
check "path/record-keeps-outside" "$([[ $rc -eq 0 && "$(field wiki/pos/p1.md 'r.verdict')" == cannot-tell && "$(field wiki/kds/k1.md 'r.verdict')" == cannot-tell ]]; echo $?)" "p1: [$(field wiki/pos/p1.md 'JSON.stringify(r)')] out: [$(cat "$TMPROOT/r.txt")]"
# Why the skill forbids trimming the scan: a trimmed scan prunes p1's verdict.
node -e 'const fs=require("fs"),f=process.argv[1];
  fs.writeFileSync(f,JSON.stringify(JSON.parse(fs.readFileSync(f,"utf8")).filter(x=>(x.note||"").startsWith("wiki/kds/"))))' "$TMPROOT/scan.json"
record
check "path/trimmed-scan-prunes" "$([[ "$(field wiki/pos/p1.md 'r')" == MISSING ]]; echo $?)" "p1: [$(field wiki/pos/p1.md 'JSON.stringify(r)')]"
SKILL1="$(tr -d '\r' <"$REPO_ROOT/brain/skills/verify/SKILL.md")"
check "skill/documents-path" "$([[ "$SKILL1" == *'--path'* && "$SKILL1" == *'never filter'* ]]; echo $?)" "verify/SKILL.md must document --path and that record's scan is never filtered"

# --- 7e. community links are not counted against --max (INNOV-519) ------------
mkdir -p "$VAULT/wiki/mx"
note mx/m1 0 2099-01-01 medium 'Code: [[_COMMUNITY_Dead One]] [[_COMMUNITY_Dead Two]]'
note mx/m2 1 2099-01-01 medium 'See [[Missing Note A]].'
note mx/m3 0 2099-01-01 medium 'See [[Missing Note B]].'
scan; queue --path wiki/mx/ --max 1
check "max/community-links-exempt" "$([[ "$(qcount work wiki/mx/m1.md)" == 2 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
# Negative control: the two ordinary dead links still share the budget of 1.
check "max/other-dead-links-still-capped" "$([[ "$(( $(qcount work wiki/mx/m2.md) + $(qcount work wiki/mx/m3.md) ))" == 1 ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
# record takes the resolver's verdicts, and refuses a split that names no stub.
cp "$FIND" "$TMPROOT/before.json"
printf '%s\n' '{"note":"wiki/mx/m1.md","kind":"dead-link","target":"_COMMUNITY_Dead One","verdict":"split","reason":"no replacements named"}' >"$TMPROOT/v.jsonl"
record; rc=$?
check "record/refuses-split-without-replacements" "$([[ $rc -ne 0 ]] && cmp -s "$FIND" "$TMPROOT/before.json"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"
printf '%s\n' '{"note":"wiki/mx/m1.md","kind":"dead-link","target":"_COMMUNITY_Dead One","verdict":"split","replacements":["_COMMUNITY_A","_COMMUNITY_B"],"reason":"cited"}' \
  '{"note":"wiki/mx/m1.md","kind":"dead-link","target":"_COMMUNITY_Dead Two","verdict":"removed","reason":"gone"}' >"$TMPROOT/v.jsonl"
record; rc=$?
check "record/stores-split-and-removed" "$([[ $rc -eq 0 ]] && node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).filter(x=>x.note==="wiki/mx/m1.md");
  process.exit(r.length===2&&r.some(x=>x.verdict==="split"&&x.replacements.length===2)&&r.some(x=>x.verdict==="removed")?0:1)' "$FIND"; echo $?)" "rc=$rc out: [$(cat "$TMPROOT/r.txt")]"

# --- 7e. notes code cannot check are held, never worked (INNOV-523) ---------
# `held.by: person` = no machine could check the source; `held.by: fix` = the
# source needs a repair first. Neither spends a --max slot. CRLF fixtures.
VAULT="$TMPROOT/held"; FIND="$VAULT/logs/verify-findings.json"
mkdir -p "$VAULT/wiki/kds" "$VAULT/code" "$VAULT/graphify/gone-repo"
echo x >"$VAULT/code/x.ts"
hnote() { # hnote <name> <last_verified> <confidence> <source line or empty>
  printf -- "---\r\nid: $1\r\ntags: [x, y]\r\nlast_verified: $2\r\nconfidence: $3\r\n${4:+$4\r\n}---\r\n# $1\r\n" >"$VAULT/wiki/$1.md"
}
hnote url 2020-01-01 medium 'source: https://example.com/a'
hnote prose 2020-01-02 medium 'source: decided in a meeting'
hnote kds/lowurl 2099-01-01 low 'source: https://example.com/b'
hnote noclone 2020-01-03 medium 'source: gone-repo/a.ts'
hnote broken 2020-01-04 medium 'source: code/x.ts; code/y.ts'
hnote ok 2020-02-01 medium 'source: code/x.ts'
hnote oklow 2099-01-01 low 'source: code/x.ts'
# held <note> → "<by>|<subtype>|<reason>", or NONE
held() {
  node -e 'const [f,n]=process.argv.slice(1);
    const x=require("fs").readFileSync(f,"utf8").split("\n").filter(Boolean).map(JSON.parse).find(x=>x.note===n);
    process.stdout.write(x&&x.held?[x.held.by,x.held.subtype,x.held.reason||""].join("|"):"NONE")' "$TMPROOT/q.txt" "$1"
}
worked() { node -e 'process.stdout.write(require("fs").readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).map(JSON.parse).filter(x=>!x.held&&!x.carried).map(x=>x.note).join())' "$TMPROOT/q.txt"; }
scan; queue --max 2
check "held/max-goes-to-checkable" "$([[ "$(worked)" == 'wiki/broken.md,wiki/ok.md' ]]; echo $?)" "worked [$(worked)]; the oldest notes are uncheckable and must not take a slot"
queue
check "held/url-person" "$([[ "$(held wiki/url.md)" == 'person|anchor-unverifiable|' ]]; echo $?)" "got [$(held wiki/url.md)]"
check "held/prose-person" "$([[ "$(held wiki/prose.md)" == 'person|anchor-missing|' ]]; echo $?)" "got [$(held wiki/prose.md)]"
check "held/low-confidence-person" "$([[ "$(held wiki/kds/lowurl.md)" == 'person|anchor-unverifiable|' ]]; echo $?)" "got [$(held wiki/kds/lowurl.md)]"
check "held/no-checkout-fix" "$([[ "$(held wiki/noclone.md)" == 'fix|anchor-unverifiable|no-checkout' ]]; echo $?)" "got [$(held wiki/noclone.md)]"
check "held/one-good-anchor-is-work" "$([[ "$(held wiki/broken.md)" == NONE ]]; echo $?)" "got [$(held wiki/broken.md)]"
check "held/control-checkable-low-is-work" "$([[ "$(worked)" == *wiki/oklow.md* ]]; echo $?)" "worked [$(worked)]"
queue --path wiki/kds
check "held/path-filters" "$([[ "$(held wiki/kds/lowurl.md)" == person* && "$(held wiki/url.md)" == NONE ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"
# A repo missing on THIS machine must not erase the verdict a teammate recorded.
printf '%s\n' '{"note":"wiki/noclone.md","kind":"claim","verdict":"cannot-tell","subtype":"side-claim","reason":"judged where the repo is cloned"}' >"$TMPROOT/v.jsonl"
record; : >"$TMPROOT/v.jsonl"; record
check "held/record-kept" "$([[ "$(field wiki/noclone.md 'r.subtype')" == side-claim ]]; echo $?)" "got [$(field wiki/noclone.md 'JSON.stringify(r)')]"
queue
check "held/never-carried" "$([[ "$(qcount carried wiki/noclone.md)" == 0 && "$(held wiki/noclone.md)" == fix* ]]; echo $?)" "q: [$(cat "$TMPROOT/q.txt")]"

# --- 8. the file is on the save path ------------------------------------------
check "saveinclude/logs" "$(grep -qx 'logs/' "$REPO_ROOT/brain/templates/saveinclude"; echo $?)" "logs/ missing from brain/templates/saveinclude"

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]] || exit 1
exit 0
