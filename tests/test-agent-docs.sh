#!/usr/bin/env bash
# test-agent-docs.sh — gate for brain/bin/agent-docs.sh (INNOV-433).
#
# Contract under test: given a covered repo checkout, print the agent guidance
# files /brain:save step 5b link-notes, one repo-relative path per line, sorted:
#   - nested CLAUDE.md / AGENTS.md (any depth below the root; the root ones are
#     not new 5b scope; a subfolder's own root files are, see case 4)
#   - .claude/skills/**/SKILL.md at any depth
# Paths are relative to the folder given, so a subPath row gets its subtree only.
# Tracked files only (git ls-files), so node_modules / build output never count.
# A repo with none prints nothing and exits 0; a non-repo exits 2.
#
# Run:  bash tests/test-agent-docs.sh
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
AD="$REPO_ROOT/brain/bin/agent-docs.sh"

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
trap 'rm -rf "$TMPROOT" 2>/dev/null || true' EXIT

pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
fail() { FAILED=$((FAILED + 1)); echo "FAIL $1"; echo "     expected: [$2]"; echo "     actual:   [$3]"; }
assert_eq() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "$2" "$3"; fi; }

mkrepo() { # dir files...
  local d="$1"; shift
  mkdir -p "$d"
  git -C "$d" init -q
  local f
  for f in "$@"; do
    mkdir -p "$d/$(dirname "$f")"
    printf 'guidance\r\n' > "$d/$f"   # CRLF: the content is never parsed, but keep the fixture honest
  done
  git -C "$d" add -A >/dev/null 2>&1
  git -C "$d" -c user.email=t@t -c user.name=t commit -qm init >/dev/null 2>&1
}

echo "--- 1. repo with nested agent files ---"
R1="$TMPROOT/android"
mkrepo "$R1" \
  README.md docs/design.md CLAUDE.md AGENTS.md \
  app/CLAUDE.md feature/pay/AGENTS.md \
  .claude/skills/x/SKILL.md .claude/skills/x/notes.md \
  kds/.claude/skills/deploy/SKILL.md kds/CLAUDE.md \
  app/src/Main.kt
# Untracked noise must never be listed.
mkdir -p "$R1/node_modules/pkg" && printf 'x\n' > "$R1/node_modules/pkg/CLAUDE.md"
expected=".claude/skills/x/SKILL.md
app/CLAUDE.md
feature/pay/AGENTS.md
kds/.claude/skills/deploy/SKILL.md
kds/CLAUDE.md"
out="$(bash "$AD" "$R1")"; rc=$?
assert_eq "nested CLAUDE.md/AGENTS.md and skills SKILL.md listed" "$expected" "$out"
assert_eq "exit 0" "0" "$rc"

echo "--- 2. negative control: repo without such files prints nothing ---"
R2="$TMPROOT/plain"
mkrepo "$R2" README.md docs/a.md CLAUDE.md AGENTS.md src/claude.md skills/x/SKILL.md
out="$(bash "$AD" "$R2")"; rc=$?
assert_eq "no agent files -> empty output" "" "$out"
assert_eq "no agent files -> exit 0" "0" "$rc"

echo "--- 3. path with a space is printed verbatim ---"
R3="$TMPROOT/space repo"
mkrepo "$R3" "My Module/CLAUDE.md"
out="$(bash "$AD" "$R3")"
assert_eq "space path verbatim" "My Module/CLAUDE.md" "$out"

echo "--- 4. subPath row: a subfolder lists only its own subtree, relative to it ---"
out="$(bash "$AD" "$R1/kds")"
assert_eq "subfolder scoped, its own root CLAUDE.md included" ".claude/skills/deploy/SKILL.md
CLAUDE.md" "$out"

echo "--- 5. a tracked file deleted but not committed is not listed ---"
rm "$R1/app/CLAUDE.md"
out="$(bash "$AD" "$R1")"
assert_eq "uncommitted deletion dropped" ".claude/skills/x/SKILL.md
feature/pay/AGENTS.md
kds/.claude/skills/deploy/SKILL.md
kds/CLAUDE.md" "$out"

echo "--- 6. not a git repo -> exit 2 ---"
mkdir -p "$TMPROOT/notgit"
bash "$AD" "$TMPROOT/notgit" >/dev/null 2>&1; rc=$?
assert_eq "non-repo exit 2" "2" "$rc"
bash "$AD" >/dev/null 2>&1; rc=$?
assert_eq "missing arg exit 2" "2" "$rc"

echo
echo "agent-docs: $PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
