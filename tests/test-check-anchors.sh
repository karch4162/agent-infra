#!/usr/bin/env bash
# test-check-anchors.sh — deterministic quality gate for brain/bin/check-anchors.mjs
#
# /brain:promote turns a draft into a TRUSTED note, and the note's only claim to
# trust is its `source:` anchor. Nine notes were promoted with anchors that could
# not resolve on the promoting machine because "verify the anchor resolves" was
# prose in a skill file. check-anchors.mjs is the mechanical form of that rule,
# and this is its gate.
#
# Contract under test:
#   exit 0 => ANCHORS: OK          (stdout)  — every anchor verified
#   exit 1 => ANCHORS: BROKEN      (stderr)  — repo IS here, file is NOT (rot)
#   exit 2 => ANCHORS: UNVERIFIABLE(stderr)  — could not check here; advisory only
#   the first line ALWAYS carries all four counts (verified / broken /
#   unverifiable / no-source), on every path
#   unverifiable NEVER escalates to exit 1 — it is a conscious-choice prompt,
#   not a block
#   the script mutates nothing: no note edited, no file written, no repo touched
#
# Run:  bash tests/test-check-anchors.sh   (from anywhere)
# No network: the "remote" is a bogus URL that is never contacted; resolution is
# by git-config string match only. No real vault is touched. Every case gets its
# own fresh mktemp -d sandbox.
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
CHECK="$REPO_ROOT/brain/bin/check-anchors.mjs"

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

assert_prefix() { # name prefix actual [evidence...]
  local name="$1" pre="$2" act="$3"
  shift 3
  if [[ "$act" == "$pre"* ]]; then
    pass "$name"
  else
    fail "$name" "expected line starting with: [$pre]" "actual line:                [$act]" "$@"
  fi
}

assert_out_has() { # name substring [evidence...]
  local name="$1" pat="$2"
  shift 2
  if cat "$BOX/out.txt" "$BOX/err.txt" 2>/dev/null | grep -qF -- "$pat"; then
    pass "$name"
  else
    fail "$name" "expected output to contain: [$pat]" "$@"
  fi
}

assert_out_lacks() { # name substring [evidence...]
  local name="$1" pat="$2"
  shift 2
  if cat "$BOX/out.txt" "$BOX/err.txt" 2>/dev/null | grep -qF -- "$pat"; then
    fail "$name" "expected output NOT to contain: [$pat]" "$@"
  else
    pass "$name"
  fi
}

# First line of a file, with any trailing CR stripped (Git Bash / CRLF safety).
first_line() { head -n 1 "$1" 2>/dev/null | tr -d '\r'; }

evidence() {
  echo "stdout: [$(tr '\n' '|' <"$BOX/out.txt" 2>/dev/null)]"
  echo "stderr: [$(tr '\n' '|' <"$BOX/err.txt" 2>/dev/null)]"
}

# Node is a native Windows binary under Git Bash: MSYS rewrites path-shaped
# ARGUMENTS but env vars are less reliable, so convert explicitly.
to_native() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

if ! command -v node >/dev/null 2>&1; then
  fail "harness/node-available" "node is required to run check-anchors.mjs but was not found on PATH"
  echo
  echo "$PASSED passed, $FAILED failed"
  exit 1
fi

if [[ ! -f "$CHECK" ]]; then
  echo "note: $CHECK does not exist yet — every case below is expected to FAIL until it lands."
fi

# ------------------------------------------------------------- sandboxing ---
#
# Layout per sandbox:
#   box/vault/wiki/_drafts/*.md      the notes under test
#   box/vault/graphify/demo/         mirror  => `demo` is CLAIMED by the vault
#   box/vault/graphify/ghost/        mirror  => `ghost` is CLAIMED but never cloned
#   box/vault/repos.json             identity: demo -> the bogus remote below
#   box/repos/demo/                  the only real checkout (git, one committed file)
#
# `ghost` deliberately has a mirror and NO checkout: that is the exact shape of
# the "unresolvable, not rot" case the whole three-state split exists for.
REMOTE="https://example.invalid/acme/demo.git"

BOX=""
VAULT=""
REPOS=""
sb_new() {
  BOX="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  VAULT="$BOX/vault"
  REPOS="$BOX/repos"

  mkdir -p "$VAULT/wiki/_drafts" "$VAULT/graphify/demo" "$VAULT/graphify/ghost" "$REPOS/demo/src"

  printf '{\n  "repos": {\n    "demo": { "remote": "%s" }\n  }\n}\n' "$REMOTE" >"$VAULT/repos.json"

  git init --quiet -b main "$REPOS/demo"
  git -C "$REPOS/demo" config user.email "anchors-test@example.invalid"
  git -C "$REPOS/demo" config user.name "Anchors Test"
  git -C "$REPOS/demo" config commit.gpgsign false
  git -C "$REPOS/demo" config core.autocrlf false
  git -C "$REPOS/demo" remote add origin "$REMOTE"
  printf 'console.log("a");\n' >"$REPOS/demo/src/a.js"
  git -C "$REPOS/demo" add -A
  git -C "$REPOS/demo" commit --quiet -m "seed"
}

# mknote <name> <source-line-or-empty> [extra frontmatter line]
mknote() {
  local name="$1" src="${2:-}" extra="${3:-}"
  {
    printf -- '---\n'
    printf 'id: %s\n' "$name"
    printf 'last_verified: 2026-08-05\n'
    [[ -n "$src" ]] && printf 'source: %s\n' "$src"
    [[ -n "$extra" ]] && printf '%s\n' "$extra"
    printf -- '---\n\n# %s\n\nA fact.\n' "$name"
  } >"$VAULT/wiki/_drafts/$name.md"
}

STATUS=""
run_check() { # [args...]
  (
    unset CLAUDE_PROJECT_DIR
    BRAIN_ROOT="$(to_native "$VAULT")" REPOS_DIR="$(to_native "$REPOS")" \
      node "$(to_native "$CHECK")" "$@"
  ) >"$BOX/out.txt" 2>"$BOX/err.txt"
  STATUS=$?
}

# A content fingerprint of everything the script can see, excluding .git
# internals (git's own bookkeeping is not this script's doing).
snapshot() { # outfile
  (
    cd "$BOX" || exit 0
    find . -type f -not -path '*/.git/*' 2>/dev/null | sort | xargs cksum 2>/dev/null
  ) >"$1"
}

# ================================================================== CASES ===

# --- 1. verified anchor => exit 0, OK, counts on the CLEAN path -----------
echo "--- 1. verified anchor ---"
sb_new
mknote good "demo/src/a.js"
run_check
assert_eq "verified/exit-0" "0" "$STATUS" "$(evidence)"
assert_prefix "verified/stdout-first-line-OK" "ANCHORS: OK" "$(first_line "$BOX/out.txt")" "$(evidence)"
assert_out_has "verified/counts-on-clean-path" "1 verified, 0 broken, 0 unverifiable" "$(evidence)"
assert_out_has "verified/note-count-on-clean-path" "1 note(s), 1 anchor(s)" "$(evidence)"

# --- 2. broken anchor: repo resolves, file missing => exit 1 --------------
echo "--- 2. broken anchor ---"
sb_new
mknote gone "demo/src/gone.js"
run_check
assert_eq "broken/exit-1" "1" "$STATUS" "$(evidence)"
assert_prefix "broken/stderr-first-line-BROKEN" "ANCHORS: BROKEN" "$(first_line "$BOX/err.txt")" "$(evidence)"
assert_out_has "broken/counts-on-dirty-path" "0 verified, 1 broken, 0 unverifiable" "$(evidence)"
assert_out_has "broken/names-the-note" "wiki/_drafts/gone.md" "$(evidence)"
assert_out_has "broken/names-the-anchor" "demo/src/gone.js" "$(evidence)"

# --- 3. unresolvable: repo CLAIMED by the vault, never checked out => exit 2
echo "--- 3. unresolvable (no checkout) ---"
sb_new
mknote hub "ghost/docs/design.md"
run_check
assert_eq "no-checkout/exit-2-not-1" "2" "$STATUS" \
  "an anchor we merely could not check must never hard-block promotion" "$(evidence)"
assert_prefix "no-checkout/stderr-first-line-UNVERIFIABLE" "ANCHORS: UNVERIFIABLE" \
  "$(first_line "$BOX/err.txt")" "$(evidence)"
assert_out_has "no-checkout/counts" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
assert_out_has "no-checkout/names-the-note" "wiki/_drafts/hub.md" "$(evidence)"
assert_out_has "no-checkout/names-the-repo-needed" "repo(s) needed: ghost" "$(evidence)"
assert_out_lacks "no-checkout/never-called-rot" "BROKEN" "$(evidence)"

# --- 4. unknown repo prefix (no mirror, no repos.json entry) => exit 2 ----
echo "--- 4. unknown repo prefix ---"
sb_new
mknote stranger "nowhere/docs/x.md"
run_check
assert_eq "unknown-prefix/exit-2" "2" "$STATUS" "$(evidence)"
assert_prefix "unknown-prefix/stderr-first-line-UNVERIFIABLE" "ANCHORS: UNVERIFIABLE" \
  "$(first_line "$BOX/err.txt")" "$(evidence)"
assert_out_has "unknown-prefix/counts" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
assert_out_has "unknown-prefix/says-unknown" "unknown" "$(evidence)"
assert_out_has "unknown-prefix/names-the-note" "wiki/_drafts/stranger.md" "$(evidence)"

# --- 5. pinned revision not available locally => exit 2, NOT broken -------
echo "--- 5. pinned rev not fetched ---"
sb_new
mknote pinned "demo/src/a.js@0123456789abcdef0123456789abcdef01234567"
run_check
assert_eq "unfetched-rev/exit-2-not-1" "2" "$STATUS" \
  "'I don't have that commit' must never be reported as 'that file is missing'" "$(evidence)"
assert_out_has "unfetched-rev/counts" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
assert_out_has "unfetched-rev/says-rev" "rev" "$(evidence)"

# --- 5b. pinned revision that IS present => verified ----------------------
echo "--- 5b. pinned rev present ---"
sb_new
HEADSHA="$(git -C "$REPOS/demo" rev-parse HEAD)"
mknote pinnedok "demo/src/a.js@$HEADSHA"
run_check
assert_eq "fetched-rev/exit-0" "0" "$STATUS" "$(evidence)"
assert_out_has "fetched-rev/counts" "1 verified, 0 broken, 0 unverifiable" "$(evidence)"

# --- 6. a note with no source: at all => exit 2, reported, not "verified" -
echo "--- 6. no source: anchor ---"
sb_new
mknote anchorless ""
run_check
assert_eq "no-source/exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "no-source/counts" "0 verified, 0 broken, 0 unverifiable, 1 note(s) with no source:" "$(evidence)"
assert_out_has "no-source/names-the-note" "wiki/_drafts/anchorless.md" "$(evidence)"

# --- 6b. source_untracked: true is a documented absence, not a finding ----
echo "--- 6b. source_untracked ---"
sb_new
mknote scratch "demo/scratch/local-only.env" "source_untracked: true"
run_check
assert_eq "untracked/exit-0" "0" "$STATUS" \
  "a note that DECLARES its source is not in git must not be flagged for it" "$(evidence)"
assert_out_has "untracked/counted-separately" "declared source_untracked" "$(evidence)"

# --- 7. multiple notes mixing every state => BROKEN wins, counts are exact -
echo "--- 7. mixed batch ---"
sb_new
mknote m-good "demo/src/a.js"
mknote m-gone "demo/src/gone.js"
mknote m-hub "ghost/docs/design.md"
mknote m-stranger "nowhere/docs/x.md"
mknote m-pinned "demo/src/a.js@0123456789abcdef0123456789abcdef01234567"
mknote m-none ""
run_check
assert_eq "mixed/exit-1-broken-wins" "1" "$STATUS" "$(evidence)"
assert_prefix "mixed/stderr-first-line-BROKEN" "ANCHORS: BROKEN" "$(first_line "$BOX/err.txt")" "$(evidence)"
assert_out_has "mixed/all-four-counts" \
  "6 note(s), 5 anchor(s): 1 verified, 1 broken, 3 unverifiable, 1 note(s) with no source:" "$(evidence)"
assert_out_has "mixed/still-names-unverifiable-notes" "wiki/_drafts/m-hub.md" "$(evidence)"
assert_out_has "mixed/still-names-the-broken-note" "wiki/_drafts/m-gone.md" "$(evidence)"
assert_out_has "mixed/still-names-the-anchorless-note" "wiki/_drafts/m-none.md" "$(evidence)"

# --- 8. explicit note paths + a directory both work -----------------------
echo "--- 8. explicit paths ---"
sb_new
mknote p-good "demo/src/a.js"
mknote p-gone "demo/src/gone.js"
run_check "wiki/_drafts/p-good.md"
assert_eq "explicit-path/only-named-note-checked/exit-0" "0" "$STATUS" "$(evidence)"
assert_out_has "explicit-path/only-named-note-checked/counts" "1 note(s), 1 anchor(s)" "$(evidence)"
assert_out_lacks "explicit-path/other-note-untouched" "p-gone" "$(evidence)"
run_check "wiki/_drafts"
assert_eq "explicit-dir/exit-1" "1" "$STATUS" "$(evidence)"
assert_out_has "explicit-dir/both-notes-counted" "2 note(s), 2 anchor(s)" "$(evidence)"

# --- 9. missing preconditions never fail ---------------------------------
echo "--- 9. nothing to check ---"
sb_new
rm -rf "$VAULT/wiki/_drafts"
run_check
assert_eq "empty/exit-0" "0" "$STATUS" \
  "a vault with no drafts is not a failure" "$(evidence)"
assert_prefix "empty/stdout-first-line-OK" "ANCHORS: OK" "$(first_line "$BOX/out.txt")" "$(evidence)"
assert_out_has "empty/counts-still-printed" "0 verified, 0 broken, 0 unverifiable" "$(evidence)"

# --- 10. the script mutates NOTHING, on every verdict path ---------------
echo "--- 10. never mutates ---"
for scenario in clean broken unverifiable; do
  sb_new
  case "$scenario" in
    clean)        mknote x "demo/src/a.js" ;;
    broken)       mknote x "demo/src/gone.js" ;;
    unverifiable) mknote x "ghost/docs/design.md" ;;
  esac
  snapshot "$BOX/before.txt"
  run_check
  snapshot "$BOX/after.txt"
  # The captured out/err files live in $BOX and are written between snapshots,
  # so compare only the vault + repos subtrees.
  grep -E '\./(vault|repos)/' "$BOX/before.txt" >"$BOX/before.f" 2>/dev/null
  grep -E '\./(vault|repos)/' "$BOX/after.txt" >"$BOX/after.f" 2>/dev/null
  if cmp -s "$BOX/before.f" "$BOX/after.f"; then
    pass "no-mutation/$scenario/vault-and-repos-byte-identical"
  else
    fail "no-mutation/$scenario/vault-and-repos-byte-identical" \
      "the script changed something under vault/ or repos/" \
      "diff: [$(diff "$BOX/before.f" "$BOX/after.f" 2>/dev/null | head -n 6 | tr '\n' '|')]" \
      "$(evidence)"
  fi
  if [[ -e "$VAULT/repos.local.json" ]]; then
    fail "no-mutation/$scenario/no-repos-local-json-written" \
      "the script wrote $VAULT/repos.local.json — resolution here must be read-only" "$(evidence)"
  else
    pass "no-mutation/$scenario/no-repos-local-json-written"
  fi
done

# --- 11. colon-form anchors `repo:path[#anchor]` (SPO-354) ----------------
# The dominant anchor form in real vaults. A colon anchor with no `/` used to
# fall through the prose skip and the note was reported as carrying NO anchor
# at all — parseable-but-unresolvable must be UNVERIFIABLE, never no-source.
echo "--- 11. colon-form anchors (SPO-354) ---"
sb_new
mknote colon-root "ghost:HANDOVER.md#locked-decisions--frozen-contracts-do-not-re-litigate"
run_check
assert_eq "colon-no-slash/exit-2-not-missing" "2" "$STATUS" \
  "a parseable anchor that cannot be resolved here is unverifiable, never 'no source at all'" "$(evidence)"
assert_out_has "colon-no-slash/counts" "0 verified, 0 broken, 1 unverifiable, 0 note(s) with no source:" "$(evidence)"
assert_out_lacks "colon-no-slash/never-called-no-source" "no source: anchor at all" "$(evidence)"
assert_out_has "colon-no-slash/names-the-repo-needed" "repo(s) needed: ghost" "$(evidence)"

sb_new
mknote colon-deep "ghost:docs/design.md"
run_check
assert_eq "colon-deep-path/exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "colon-deep-path/counts" "0 verified, 0 broken, 1 unverifiable, 0 note(s) with no source:" "$(evidence)"

sb_new
mknote colon-good "demo:src/a.js#some-section"
run_check
assert_eq "colon-verified/exit-0" "0" "$STATUS" \
  "a colon anchor must resolve exactly like its repo/path slash form" "$(evidence)"
assert_out_has "colon-verified/counts" "1 verified, 0 broken, 0 unverifiable" "$(evidence)"

# CRLF variant (SPO-346 lesson: the vault is autocrlf; LF-only fixtures once
# gave a false green). Same colon note, \r\n line endings throughout.
sb_new
mknote colon-crlf "ghost:HANDOVER.md#locked-decisions"
sed -i 's/$/\r/' "$VAULT/wiki/_drafts/colon-crlf.md"
run_check
assert_eq "colon-crlf/exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "colon-crlf/counts" "0 verified, 0 broken, 1 unverifiable, 0 note(s) with no source:" "$(evidence)"
assert_out_lacks "colon-crlf/never-called-no-source" "no source: anchor at all" "$(evidence)"

# --- 11b. free-text suffix after an em dash is annotation, not filename ----
echo "--- 11b. em-dash free-text suffix ---"
sb_new
mknote dash-suffix "demo/src/a.js — measured 2026-08-19 against plugin 0.2.33"
run_check
assert_eq "dash-suffix/exit-0" "0" "$STATUS" \
  "prose after ' — ' must be stripped before resolution" "$(evidence)"
assert_out_has "dash-suffix/counts" "1 verified, 0 broken, 0 unverifiable" "$(evidence)"

# ...and slash-form / semicolon-multiple behavior is unchanged alongside it.
sb_new
mknote multi "demo/src/a.js; ghost:docs/design.md"
run_check
assert_eq "colon-mixed-multi/exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "colon-mixed-multi/counts" "1 verified, 0 broken, 1 unverifiable, 0 note(s) with no source:" "$(evidence)"

# --- 12. a git-IGNORED anchor is not verified (INNOV-304 / AIP-301) --------
# wiki-ingest used to write `source: chats/<repo>/<digest>.md` (INNOV-327
# stopped it), and `chats/` is in the vault's .gitignore: the file exists only
# on the machine that ran the harvest. A note written the old way must still
# read as unverifiable — "exists on my disk" is a false green for every
# teammate who pulls the vault.
echo "--- 12. git-ignored vault-local anchor ---"
sb_new
git init --quiet -b main "$VAULT"
git -C "$VAULT" config user.email "anchors-test@example.invalid"
git -C "$VAULT" config user.name "Anchors Test"
git -C "$VAULT" config commit.gpgsign false
git -C "$VAULT" config core.autocrlf false
printf 'chats/\n' >"$VAULT/.gitignore"
mkdir -p "$VAULT/chats/demo" "$VAULT/notes"
printf 'digest\n' >"$VAULT/chats/demo/d1.md"
printf 'tracked\n' >"$VAULT/notes/tracked.md"
git -C "$VAULT" add .gitignore notes/tracked.md
git -C "$VAULT" commit --quiet -m "seed"
mknote from-chat "chats/demo/d1.md"
run_check
assert_eq "gitignored/exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "gitignored/counts" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
assert_out_has "gitignored/names-the-note" "wiki/_drafts/from-chat.md" "$(evidence)"
assert_out_has "gitignored/says-why" "git-ignored" "$(evidence)"
assert_out_lacks "gitignored/never-called-rot" "BROKEN" "$(evidence)"
assert_out_lacks "gitignored/no-clone-advice" "repo(s) needed" "$(evidence)"

# Positive control: a TRACKED vault-local file still verifies, so the guard is
# "ignored by git", not "vault-local".
rm -f "$VAULT/wiki/_drafts/from-chat.md"
mknote from-tracked "notes/tracked.md"
run_check
assert_eq "tracked-vault-local/exit-0" "0" "$STATUS" "$(evidence)"
assert_out_has "tracked-vault-local/counts" "1 verified, 0 broken, 0 unverifiable" "$(evidence)"

# --- 12b. a git-IGNORED file inside a covered repo checkout (INNOV-328) ----
# The same false green one scope out: a repo's build output or `.env` exists on
# the machine that built it and on no teammate's clone. It must read as
# gitignored, and the scan must ask git once per repo, not once per anchor.
echo "--- 12b. git-ignored repo anchor ---"
sb_new
printf 'dist/\n.env\n' >"$REPOS/demo/.gitignore"
git -C "$REPOS/demo" add .gitignore
git -C "$REPOS/demo" commit --quiet -m "ignore build output"
mkdir -p "$REPOS/demo/dist"
printf 'built\n' >"$REPOS/demo/dist/out.js"
printf 'SECRET=1\n' >"$REPOS/demo/.env"
mknote from-dist "demo/dist/out.js"
run_check
assert_eq "repo-gitignored/exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "repo-gitignored/counts" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
assert_out_has "repo-gitignored/says-why" "git-ignored" "$(evidence)"
assert_out_lacks "repo-gitignored/never-called-rot" "BROKEN" "$(evidence)"
assert_out_lacks "repo-gitignored/no-clone-advice" "repo(s) needed" "$(evidence)"

# Positive control alongside, an ignored file at the repo root, and a CRLF
# note (the vault is autocrlf). Three ignored anchors + one tracked, across
# three notes: GIT_TRACE must show exactly one ls-files for the demo checkout.
printf -- '---\r\nid: from-env\r\nsource: demo/.env\r\n---\r\n# e\r\n' >"$VAULT/wiki/_drafts/from-env.md"
mknote mixed "demo/src/a.js; demo/dist/out.js"
(
  unset CLAUDE_PROJECT_DIR
  GIT_TRACE="$(to_native "$BOX/git.trace")" BRAIN_ROOT="$(to_native "$VAULT")" REPOS_DIR="$(to_native "$REPOS")" \
    node "$(to_native "$CHECK")"
) >"$BOX/out.txt" 2>"$BOX/err.txt"
STATUS=$?
assert_eq "repo-gitignored/mixed-exit-2" "2" "$STATUS" "$(evidence)"
assert_out_has "repo-gitignored/tracked-still-verifies" "1 verified, 0 broken, 3 unverifiable" "$(evidence)"
assert_out_has "repo-gitignored/crlf-note" "wiki/_drafts/from-env.md — source: demo/.env" "$(evidence)"
LSF="$(grep -c 'ls-files' "$BOX/git.trace" 2>/dev/null || true)"
assert_eq "repo-gitignored/one-git-call-per-repo" "1" "$LSF" "trace: [$(grep 'ls-files' "$BOX/git.trace" 2>/dev/null | tr '\n' '|')]"

# Spellings that reach the same ignored file must not slip past the lookup:
# a dot segment everywhere, and a case variant where the filesystem is
# case-insensitive (existsSync resolves it there, so it would verify).
rm -f "$VAULT/wiki/_drafts/"*.md
mknote dot-seg "demo/./dist/out.js"
run_check
assert_out_has "repo-gitignored/dot-segment" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
mknote dot-seg "demo/dist"
run_check
assert_out_has "repo-gitignored/ignored-dir-itself" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"

# A MISSING file under an ignored dir is dead on every machine, this one too:
# it stays broken (exit 1), never softened to unverifiable.
mknote dot-seg "demo/dist/missing.js"
run_check
assert_eq "repo-gitignored/missing-stays-broken" "1" "$STATUS" "$(evidence)"
assert_out_has "repo-gitignored/missing-counts" "0 verified, 1 broken, 0 unverifiable" "$(evidence)"
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN* | Darwin)
  mknote dot-seg "demo/DIST/out.js"
  run_check
  assert_out_has "repo-gitignored/case-folded" "0 verified, 0 broken, 1 unverifiable" "$(evidence)"
  ;;
esac

# --- 13. frontmatter enums are gated, not just described (INNOV-341) ------
# INNOV-334 fixed the prose; this is the exit code. A keeper whose
# `confidence:` or `status:` is outside the INNOV-294 enums is a stop, with a
# perfectly good anchor or with none at all.
echo "--- 13. frontmatter enums ---"
sb_new
mknote trusted "demo/src/a.js" "status: trusted"
run_check
assert_eq "enum/status-trusted-exit-1" "1" "$STATUS" "$(evidence)"
assert_prefix "enum/first-line-BROKEN" "ANCHORS: BROKEN" "$(first_line "$BOX/err.txt")" "$(evidence)"
assert_out_has "enum/names-note-and-value" 'wiki/_drafts/trusted.md — `status: trusted`' "$(evidence)"
assert_out_has "enum/anchor-still-counted-verified" "1 verified, 0 broken, 0 unverifiable" "$(evidence)"
assert_out_has "enum/count-on-first-line" "1 malformed enum(s)" "$(evidence)"
assert_out_lacks "enum/no-rot-claim-for-a-good-anchor" "These anchors are rot" "$(evidence)"

# Negative control: the same note with a value inside the enum is clean, and
# its first line carries no enum suffix at all.
sb_new
mknote superseded "demo/src/a.js" "status: superseded"
run_check
assert_eq "enum/valid-status-exit-0" "0" "$STATUS" "$(evidence)"
assert_out_lacks "enum/clean-path-has-no-suffix" "malformed enum" "$(evidence)"

# CRLF: the vault is autocrlf, so `status: trusted\r` must still be read as
# `trusted` (flagged) and `status: current\r` as `current` (clean).
sb_new
printf -- '---\r\nid: crlf-bad\r\nsource: demo/src/a.js\r\nconfidence: medium\r\nstatus: trusted\r\n---\r\n# c\r\n' >"$VAULT/wiki/_drafts/crlf-bad.md"
run_check
assert_eq "enum/crlf-bad-exit-1" "1" "$STATUS" "$(evidence)"
assert_out_has "enum/crlf-names-value" '`status: trusted`' "$(evidence)"
sb_new
printf -- '---\r\nid: crlf-ok\r\nsource: demo/src/a.js\r\nconfidence: medium\r\nstatus: current\r\n---\r\n# c\r\n' >"$VAULT/wiki/_drafts/crlf-ok.md"
run_check
assert_eq "enum/crlf-ok-exit-0" "0" "$STATUS" "$(evidence)"

# `confidence:` is gated too, and a trailing YAML comment is not part of the
# value — wiki-ingest's own template writes one.
sb_new
mknote conf-bad "demo/src/a.js" "confidence: high (decision)"
mknote conf-comment "demo/src/a.js" "confidence: low      # drafts start low; review bumps it"
run_check
assert_eq "enum/bad-confidence-exit-1" "1" "$STATUS" "$(evidence)"
assert_out_has "enum/names-bad-confidence" 'wiki/_drafts/conf-bad.md — `confidence: high (decision)`' "$(evidence)"
assert_out_lacks "enum/commented-value-is-clean" "conf-comment.md" "$(evidence)"

# A quoted YAML scalar is the same value (INNOV-365): one pair of matching
# quotes is stripped. A quoted value outside the enum is still flagged, and
# mismatched quotes are not a pair. CRLF variant included.
sb_new
mknote q-double "demo/src/a.js" 'status: "current"'
mknote q-single "demo/src/a.js" "confidence: 'high'   # reviewed"
printf -- '---
id: q-crlf
source: demo/src/a.js
confidence: "medium"
---
# c
' >"$VAULT/wiki/_drafts/q-crlf.md"
run_check
assert_eq "enum/quoted-valid-exit-0" "0" "$STATUS" "$(evidence)"
assert_out_lacks "enum/quoted-valid-no-suffix" "malformed enum" "$(evidence)"
sb_new
mknote q-bad "demo/src/a.js" 'status: "trusted"'
mknote q-mismatch "demo/src/a.js" "status: \"current'"
printf -- '---
id: q-crlf-bad
source: demo/src/a.js
confidence: "certain"
---
# c
' >"$VAULT/wiki/_drafts/q-crlf-bad.md"
run_check
assert_eq "enum/quoted-bad-exit-1" "1" "$STATUS" "$(evidence)"
assert_out_has "enum/quoted-bad-count" "3 malformed enum(s)" "$(evidence)"
assert_out_has "enum/quoted-bad-named" 'wiki/_drafts/q-bad.md' "$(evidence)"
assert_out_has "enum/mismatched-quotes-named" 'wiki/_drafts/q-mismatch.md' "$(evidence)"
assert_out_has "enum/quoted-crlf-bad-named" 'wiki/_drafts/q-crlf-bad.md' "$(evidence)"

# A bad enum outranks an advisory: a note with NO source: would otherwise exit
# 2 and be promotable on the user's say-so.
sb_new
mknote bare "" "status: trusted"
run_check
assert_eq "enum/no-source-still-exit-1" "1" "$STATUS" "$(evidence)"
assert_out_has "enum/no-source-named" 'wiki/_drafts/bare.md — `status: trusted`' "$(evidence)"

# --- 14. a checkout's FOLDER name gets its repo's remote (INNOV-376) ------
# The REPOS_DIR fallback scan registers every folder by name. A folder name
# had no remote, so an anchor written with it skipped the wrong-repo cross-check
# and verified: same file, same checkout, opposite verdict to the repos.json name.
echo "--- 14. folder-name anchor, wrong area ---"
sb_new
mv "$REPOS/demo" "$REPOS/demo-clone"
printf '{\n  "repos": {\n    "demo": { "remote": "%s" },\n    "other": { "remote": "https://example.invalid/acme/other.git" }\n  }\n}\n' "$REMOTE" >"$VAULT/repos.json"
mkdir -p "$VAULT/wiki/other" "$VAULT/wiki/demo"
mkarea() { # area name source
  printf -- '---\nid: %s\nsource: %s\n---\n# %s\n' "$2" "$3" "$2" >"$VAULT/wiki/$1/$2.md"
}
mkarea other byname "demo/src/a.js"
run_check "wiki/other/byname.md"
assert_eq "folder-name/baseline-repo-name-mismatch" "1" "$STATUS" "$(evidence)"
mkarea other byfolder "demo-clone/src/a.js"
run_check "wiki/other/byfolder.md"
assert_eq "folder-name/wrong-area-exit-1" "1" "$STATUS" \
  "a folder-name anchor into another area's repo is a false green" "$(evidence)"
assert_out_has "folder-name/wrong-area-counts" "0 verified, 1 broken" "$(evidence)"
# CRLF variant of the same note.
sed -i 's/$/\r/' "$VAULT/wiki/other/byfolder.md"
run_check "wiki/other/byfolder.md"
assert_eq "folder-name/crlf-wrong-area-exit-1" "1" "$STATUS" "$(evidence)"
# Positive control: the folder name in its OWN area still verifies.
mkarea demo own "demo-clone/src/a.js"
run_check "wiki/demo/own.md"
assert_eq "folder-name/own-area-exit-0" "0" "$STATUS" "$(evidence)"

# ============================================ promote never writes status: ==
# INNOV-334: promote runs wrote `status: trusted` into 14 notes. `status:` is
# reserved for current|superseded|falsified (INNOV-294) and freshness flags
# anything else. Trust is the note's location, so the skill must say so.
SKILL="$REPO_ROOT/brain/skills/promote/SKILL.md"
for want in \
  'Never write `status:`' \
  '`status:` — optional; if present, exactly `current`, `superseded` or `falsified`' \
  'and the gate below refuses it' \
  'Stripping `draft: true` **is** the promotion'; do
  if grep -qF -- "$want" "$SKILL"; then
    pass "promote-skill/has:$want"
  else
    fail "promote-skill/has:$want" "brain/skills/promote/SKILL.md must keep this sentence"
  fi
done

# ================================= wiki-ingest never anchors to chats/ ==
# INNOV-327: case 12 makes a `chats/` anchor unverifiable, but wiki-ingest's
# draft template kept writing one, so every ingested draft arrived
# unverifiable. The transcript belongs in `digest:`; `source:` is the tracked
# fact or absent. Scoped to the step-3 yaml template, so prose that forbids
# the old anchor cannot trip the negative check.
SKILL="$REPO_ROOT/brain/skills/wiki-ingest/SKILL.md"
# ingest_template_ok <file> — 0 iff the yaml template carries the transcript in
# digest: and never anchors source: to chats/.
ingest_template_ok() {
  local t
  t="$(tr -d '\r' <"$1" | awk '/^   ```yaml/{on=1; next} on && /^   ```/{exit} on')"
  [[ -n "$t" ]] &&
    printf '%s\n' "$t" | grep -qE '^ *digest: chats/<repo>/<digest>\.md' &&
    ! printf '%s\n' "$t" | grep -qE '^ *source: *chats/'
}
ingest_template_ok "$SKILL" && pass "ingest-template/digest-not-chats-source" ||
  fail "ingest-template/digest-not-chats-source" "brain/skills/wiki-ingest/SKILL.md step-3 template must put the transcript in digest: chats/<repo>/<digest>.md and never write source: chats/"
sb_new
sed 's/$/\r/' "$SKILL" >"$BOX/crlf.md"
ingest_template_ok "$BOX/crlf.md" && pass "ingest-template/crlf-still-matches" ||
  fail "ingest-template/crlf-still-matches" "a CRLF copy of the skill lost the match"
# Negative control: the pre-INNOV-327 anchor put back must fail the check.
sed 's#^   digest: chats/#   source: chats/#' "$SKILL" >"$BOX/old.md"
ingest_template_ok "$BOX/old.md" && fail "ingest-template/negative-control" "check passed with source: chats/ restored" ||
  pass "ingest-template/negative-control"

# ================================================================= SUMMARY ==
echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]] || exit 1
exit 0
