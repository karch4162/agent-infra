#!/usr/bin/env bash
# test-confirm-notes.sh — gate for brain/bin/confirm-notes.mjs (INNOV-523).
#
# Contract under test:
#   - still-true bumps last_verified, raises low → medium, records who and when
#   - no-longer-true sets the status the person picked plus their one-line reason,
#     and does not bump; unsure changes nothing
#   - a note code can check, or whose source needs a repair, is REFUSED: this is
#     the one bump with no code read, so it must not reach any other note
#   - BRAIN_UNATTENDED=1, a missing --by, or a --by outside `people` refuses
#   - any refusal writes nothing, for the whole batch
#   - a confirmed note leaves the scan and the queue
#   - CRLF, trailing comments and the body are preserved
#
# Run:  bash tests/test-confirm-notes.sh   (from anywhere; needs node)
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR BRAIN_UNATTENDED  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
BIN="$REPO_ROOT/brain/bin"

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT
check() { # check <name> <cond-exit> <detail>
  if [[ "$2" -eq 0 ]]; then PASSED=$((PASSED + 1)); echo "PASS $1"
  else FAILED=$((FAILED + 1)); echo "FAIL $1"; echo "     $3"; fi
}
TODAY="$(date +%F)"
A="$TMPROOT/a.jsonl"

fresh_vault() { # rebuilds $VAULT, so every case starts from the same notes
  VAULT="$TMPROOT/vault"
  rm -rf "$VAULT"; mkdir -p "$VAULT/wiki/_drafts" "$VAULT/code" "$VAULT/graphify/gone-repo"
  echo x >"$VAULT/code/x.ts"
  printf '{"people":["octocat","hubot"]}\n' >"$VAULT/brain.json"
  local nl f
  for f in crlf lf; do
    nl='\n'; [[ $f == crlf ]] && nl='\r\n'
    printf -- "---${nl}id: $f${nl}last_verified: 2020-01-01   # by hand${nl}confidence: low${nl}source: https://example.com/a${nl}---${nl}# T${nl}Body last_verified: 2020-01-01${nl}" >"$VAULT/wiki/$f.md"
  done
  printf -- '---\nid: code\nlast_verified: 2020-01-01\nsource: code/x.ts\n---\n# C\n' >"$VAULT/wiki/code.md"
  printf -- '---\nid: noclone\nlast_verified: 2020-01-01\nsource: gone-repo/a.ts\n---\n# N\n' >"$VAULT/wiki/noclone.md"
  printf -- '---\nid: broken\nlast_verified: 2020-01-01\nsource: code/y.ts; graphify/z.ts\n---\n# B\n' >"$VAULT/wiki/broken.md"
  printf -- '---\nid: bare\nlast_verified: 2020-01-01\nsource: README.md\n---\n# R\n' >"$VAULT/wiki/bare.md"; echo r >"$VAULT/README.md"
  printf -- '---\nid: quoted\nlast_verified: 2020-01-01\nsource: "README.md"\n---\n# Q\n' >"$VAULT/wiki/quoted.md"
  printf -- '---\nid: list\nlast_verified: 2020-01-01\nsource:\n  - code/x.ts\n---\n# L\n' >"$VAULT/wiki/list.md"
  printf -- '---\nid: old\nlast_verified: 2020-01-01\nstatus: superseded\n---\n# O\n' >"$VAULT/wiki/old.md"
  printf -- '---\nid: d\nlast_verified: 2020-01-01\n---\n# D\n' >"$VAULT/wiki/_drafts/d.md"
  printf -- '---\nid: cur\nlast_verified: 2020-01-01\nstatus: current  # c\n---\n# Cur\n' >"$VAULT/wiki/cur.md"
  BEFORE="$(sum)"
}
sum() { find "$VAULT/wiki" -type f | sort | xargs cat | cksum; }
confirm() { BRAIN_ROOT="$VAULT" node "$BIN/confirm-notes.mjs" "$@" >"$TMPROOT/out.txt" 2>&1; }
out() { cat "$TMPROOT/out.txt" 2>/dev/null; }
yes_line() { printf '{"note":"%s","answer":"still-true"}\n' "$1"; }

# --- 1. still true -----------------------------------------------------------
fresh_vault
{ yes_line wiki/crlf.md; yes_line wiki/lf.md; } >"$A"
confirm "$A" --by octocat --dry-run; rc=$?
check "dry-run/writes-nothing" "$([[ $rc -eq 0 && "$(sum)" == "$BEFORE" ]]; echo $?)" "rc $rc: $(out)"
confirm "$A" --by octocat; rc=$?
want_lf="$(printf -- "---\nid: lf\nlast_verified: $TODAY   # by hand\nconfirmed_by: octocat\nconfirmed_on: $TODAY\nconfidence: medium\nsource: https://example.com/a\n---\n# T\nBody last_verified: 2020-01-01\n")"
check "still-true/lf-exact" "$([[ $rc -eq 0 && "$(cat "$VAULT/wiki/lf.md")" == "$want_lf" ]]; echo $?)" "rc $rc: $(out) got: $(cat "$VAULT/wiki/lf.md")"
want_crlf="$(printf '%s\n' "${want_lf/id: lf/id: crlf}" | sed 's/$/\r/' | cksum)"
check "still-true/crlf-exact" "$([[ "$(cksum <"$VAULT/wiki/crlf.md")" == "$want_crlf" ]]; echo $?)" "got: $(od -c "$VAULT/wiki/crlf.md" | head -20)"
BRAIN_ROOT="$VAULT" node "$BIN/freshness.mjs" --json >"$TMPROOT/scan.json"
BRAIN_ROOT="$VAULT" node "$BIN/verify-findings.mjs" queue "$TMPROOT/scan.json" >"$TMPROOT/q.txt"
check "still-true/leaves-the-queue" "$([[ -s "$TMPROOT/q.txt" ]] && ! grep -qE 'wiki/(lf|crlf)\.md' "$TMPROOT/q.txt"; echo $?)" "q: $(cat "$TMPROOT/q.txt")"
confirm "$A" --by hubot
check "still-true/reconfirm-replaces" "$([[ "$(grep -c '^confirmed_by: hubot' "$VAULT/wiki/lf.md")" == 1 && "$(grep -c '^confirmed_' "$VAULT/wiki/lf.md")" == 2 ]]; echo $?)" "got: $(cat "$VAULT/wiki/lf.md")"

# --- 2. no longer true / unsure ----------------------------------------------
fresh_vault
printf '%s\n' '{"note":"wiki/crlf.md","answer":"no-longer-true","status":"falsified","reason":"we never paid $& for it"}' \
  '{"note":"wiki/cur.md","answer":"no-longer-true","status":"superseded","reason":"replaced in May"}' \
  '{"note":"wiki/lf.md","answer":"unsure"}' >"$A"
LF="$(cksum <"$VAULT/wiki/lf.md")"
confirm "$A" --by octocat; rc=$?
N="$(tr -d '\r' <"$VAULT/wiki/crlf.md")"
check "no-longer-true/status-and-reason" "$([[ $rc -eq 0 && "$N" == *$'\nstatus: falsified\n'* && "$N" == *$'\n---\n> **Status ('"$TODAY"$', /brain:verify):** falsified: we never paid $& for it\n# T'* ]]; echo $?)" "rc $rc: $(out) got: $N"
check "no-longer-true/not-bumped" "$([[ "$N" == *$'\nlast_verified: 2020-01-01'* && "$N" != *confirmed_* && "$N" == *'confidence: low'* ]]; echo $?)" "got: $N"
check "no-longer-true/keeps-crlf" "$([[ "$(grep -c $'\r$' "$VAULT/wiki/crlf.md")" == "$(wc -l <"$VAULT/wiki/crlf.md" | tr -d ' ')" ]]; echo $?)" "mixed line endings"
check "no-longer-true/replaces-current" "$([[ "$(grep '^status:' "$VAULT/wiki/cur.md")" == 'status: superseded  # c' ]]; echo $?)" "got: $(cat "$VAULT/wiki/cur.md")"
check "unsure/untouched" "$([[ "$(cksum <"$VAULT/wiki/lf.md")" == "$LF" ]]; echo $?)" "got: $(cat "$VAULT/wiki/lf.md")"

# --- 3. refusals: each batch also holds a valid answer, which must not land ---
refused() { # refused <name> <expected text> <second answer line or empty> <args...>
  local name="$1" text="$2" line="$3" rc; shift 3
  { yes_line wiki/lf.md; [[ -n "$line" ]] && printf '%s\n' "$line"; } >"$A"
  confirm "$A" "$@"; rc=$?
  check "refuse/$name" "$([[ $rc -ne 0 && "$(sum)" == "$BEFORE" && "$(out)" == *"$text"* ]]; echo $?)" "rc $rc, wrote? $([[ "$(sum)" == "$BEFORE" ]] && echo no || echo YES): $(out)"
}
fresh_vault
refused code-checkable 'code can check' "$(yes_line wiki/code.md)" --by octocat
refused no-checkout 'no-checkout' "$(yes_line wiki/noclone.md)" --by octocat
refused broken-source 'source needs a repair' "$(yes_line wiki/broken.md)" --by octocat
refused bare-file-name 'no-repo' "$(yes_line wiki/bare.md)" --by octocat
refused quoted-file-name 'no-repo' "$(yes_line wiki/quoted.md)" --by octocat
refused list-source 'not-one-line' "$(yes_line wiki/list.md)" --by octocat
refused status-marked 'status: superseded' "$(yes_line wiki/old.md)" --by octocat
refused draft 'draft' "$(yes_line wiki/_drafts/d.md)" --by octocat
refused path-escape 'note path' "$(yes_line wiki/../brain.md)" --by octocat
refused dot-segment-draft 'resolves elsewhere' "$(yes_line wiki/./_drafts/d.md)" --by octocat
refused dot-segment-duplicate 'resolves elsewhere' "$(yes_line wiki/./lf.md)" --by octocat
# A linked folder leading out of the vault (a junction: no privilege needed on Windows).
mkdir -p "$TMPROOT/outside"; cp "$VAULT/wiki/lf.md" "$TMPROOT/outside/o.md"; OUT_BEFORE="$(cksum <"$TMPROOT/outside/o.md")"
node -e 'require("fs").symlinkSync(process.argv[1],process.argv[2],"junction")' "$TMPROOT/outside" "$VAULT/wiki/linked"
BEFORE="$(sum)"
refused symlink-escape 'resolves elsewhere' "$(yes_line wiki/linked/o.md)" --by octocat
check "refuse/symlink-target-untouched" "$([[ "$(cksum <"$TMPROOT/outside/o.md")" == "$OUT_BEFORE" ]]; echo $?)" "the file outside the vault changed"
node -e 'require("fs").unlinkSync(process.argv[1])' "$VAULT/wiki/linked"; BEFORE="$(sum)"
refused missing-note 'no such note' "$(yes_line wiki/nope.md)" --by octocat
refused duplicate 'answered twice' "$(yes_line wiki/lf.md)" --by octocat
refused unknown-answer 'answer' '{"note":"wiki/cur.md","answer":"yes"}' --by octocat
refused no-reason 'reason' '{"note":"wiki/cur.md","answer":"no-longer-true","status":"falsified"}' --by octocat
refused multiline-reason 'reason' '{"note":"wiki/cur.md","answer":"no-longer-true","status":"falsified","reason":"a\nb"}' --by octocat
refused no-status 'status' '{"note":"wiki/cur.md","answer":"no-longer-true","reason":"x"}' --by octocat
refused not-json 'not JSON' 'nope' --by octocat
refused no-by '--by' ''
refused unknown-person 'people' '' --by mallory
BRAIN_UNATTENDED=1; export BRAIN_UNATTENDED
refused unattended 'BRAIN_UNATTENDED' '' --by octocat
unset BRAIN_UNATTENDED
rm "$VAULT/brain.json"
refused bad-handle '--by' '' --by 'x y'
yes_line wiki/lf.md >"$A"; confirm "$A" --by octocat; rc=$?
check "no-people-list/handle-accepted" "$([[ $rc -eq 0 && "$(sum)" != "$BEFORE" ]]; echo $?)" "rc $rc: $(out)"

# --- 4. the skill says when the exception applies -----------------------------
SKILL="$(tr -d '\r' <"$REPO_ROOT/brain/skills/verify/SKILL.md")"
check "skill/confirm-mode" "$([[ "$SKILL" == *'--confirm'* && "$SKILL" == *'confirm-notes.mjs'* && "$SKILL" == *'never covers'* ]]; echo $?)" "verify/SKILL.md must document --confirm and that a general go-ahead never covers it"
# Held notes are not work items, so the empty-queue stop must not end a --confirm run.
check "skill/confirm-survives-empty-queue" "$(grep 'no work items left' <<<"$SKILL" | grep -q 'With `--confirm`.*whether or not work items are left'; echo $?)" "step 1's empty-queue stop must exempt --confirm"

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]] || exit 1
exit 0
