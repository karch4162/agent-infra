#!/usr/bin/env bash
# test-ci-plugin-pin.sh: the rolling plugin-pin PR (INNOV-470).
#
# A vault's CI pins the brain plugin to one release commit in .github/brain-plugin-ref.
# brain/bin/ci-plugin-pin.sh (run by templates/github/workflows/brain-plugin-pin.yml)
# finds the newest brain--vX.Y.Z tag and keeps ONE open PR on brain-ci/plugin-pin that
# moves the pin there. A human merges it; nothing here may. What this suite pins:
#   - a newer tag gives an updated pin file and a PR body naming both versions, the
#     releases in between and the brain/ commit subjects;
#   - the same tag gives no PR; an open PR already at the newest tag is left alone;
#   - an open PR at an older tag is updated in place (force-push + edit), never a second PR;
#   - a malformed or missing pin fails closed, before any tag lookup or PR call;
#   - versions compare numerically (0.10 > 0.9), annotated tags resolve to their commit,
#     and non-release tags (rc, other plugins) are ignored;
#   - both workflows read the pin through the same fail-closed step, and the pin
#     workflow never merges; ci-mirrors.mjs --gate says NO for a pin change.
#
# Run:  bash tests/test-ci-plugin-pin.sh   (from anywhere)
# No network: the plugin repo is a local bare repo reached through url.insteadOf in a
# scratch GIT_CONFIG_GLOBAL, and gh is a bash fake on PATH.
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
PIN="$REPO_ROOT/brain/bin/ci-plugin-pin.sh"
WF_PIN="$REPO_ROOT/brain/templates/github/workflows/brain-plugin-pin.yml"
WF_MIR="$REPO_ROOT/brain/templates/github/workflows/brain-mirrors.yml"

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT

pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
fail() {
  FAILED=$((FAILED + 1))
  echo "FAIL $1"
  shift
  local l
  for l in "$@"; do echo "     $l"; done
}
assert_eq() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "expected: [$2]" "actual:   [$3]"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1" "expected to contain: [$3]" "actual: [$2]"; fi; }
assert_not_contains() { if [[ "$2" == *"$3"* ]]; then fail "$1" "expected NOT to contain: [$3]" "actual: [$2]"; else pass "$1"; fi; }

T="$TMPROOT"
SHA_A=3d3c42e5aac5ba805825da76410c181273ba90b1

# --- static checks on both workflows -------------------------------------------
# The "Require an immutable plugin pin" step's run block, as the runner would execute it.
pin_step() {
  tr -d '\r' < "$1" | awk '
    /name: Require an immutable plugin pin/ { f = 1; next }
    f && /run: \|/ { r = 1; match($0, /^ */); ind = RLENGTH + 2; next }
    r { if ($0 !~ /^ *$/ && match($0, /^ */) && RLENGTH < ind) exit; print substr($0, ind + 1) }'
}
run_pin_step() {  # <workflow> <dir holding the vault checkout>; prints PLUGIN_REF it exported
  local d="$2" step
  step=$(pin_step "$1")
  : > "$d.env"
  ( cd "$d" && GITHUB_ENV="$d.env" bash -e -c "$step" ) >/dev/null 2>&1 || { echo "EXIT"; return; }
  sed -n 's/^PLUGIN_REF=//p' "$d.env"
}
for wf in "$WF_MIR" "$WF_PIN"; do
  n=$(basename "$wf")
  if [[ ! -f "$wf" ]]; then fail "$n: exists"; continue; fi
  w=$(tr -d '\r' < "$wf")
  uses=$(printf '%s\n' "$w" | grep -E '^ *(- )?uses: ' | sed -E 's/^ *(- )?uses: *//; s/ .*//')
  if [[ -n "$uses" ]] && ! printf '%s\n' "$uses" | grep -vqE '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@[0-9a-f]{40}$'; then
    pass "$n: every action is pinned to a commit SHA"
  else
    fail "$n: every action must be pinned to a 40-hex commit SHA" "$uses"
  fi
  assert_eq "$n: no inline PLUGIN_REF env (the pin lives in .github/brain-plugin-ref)" "" \
    "$(printf '%s\n' "$w" | grep -E '^ *PLUGIN_REF: ' || true)"
  # The pin step must run before the plugin checkout reads env.PLUGIN_REF.
  order=$(printf '%s\n' "$w" | grep -nE 'name: Require an immutable plugin pin|ref: \$\{\{ env.PLUGIN_REF \}\}' | cut -d: -f1 | tr '\n' ' ')
  if [[ "$order" =~ ^[0-9]+\ [0-9]+\ $ ]] && (( ${order%% *} < $(echo $order | cut -d' ' -f2) )); then
    pass "$n: the pin is read and checked before the plugin checkout"
  else
    fail "$n: pin step must precede the plugin checkout" "[$order]"
  fi
  if [[ "$(printf '%s\n' "$w" | grep -c 'persist-credentials: false')" -ge 2 ]]; then
    pass "$n: no checkout leaves a credential in .git/config"
  else
    fail "$n: every checkout must set persist-credentials: false"
  fi
  # Behaviour of the pin step itself, on fixture checkouts.
  d="$T/pinstep-$n"; mkdir -p "$d/.github"
  printf '%s  # brain--v0.25.1\r\n' "$SHA_A" > "$d/.github/brain-plugin-ref"
  assert_eq "$n: pin step exports a CRLF pin with its comment stripped" "$SHA_A" "$(run_pin_step "$wf" "$d")"
  printf '# the brain release CI runs\n\n%s\n' "$SHA_A" > "$d/.github/brain-plugin-ref"
  assert_eq "$n: pin step skips comment and blank lines" "$SHA_A" "$(run_pin_step "$wf" "$d")"
  assert_eq "$n: pin step runs on the default branch" "$SHA_A" "$(GITHUB_REF_NAME=main run_pin_step "$wf" "$d")"
  assert_eq "$n: pin step refuses the bot's unmerged branch" "EXIT" "$(GITHUB_REF_NAME=brain-ci/plugin-pin run_pin_step "$wf" "$d")"
  for bad in brain--v0.25.1 main 3d3c42e5 FILL-IN-brain-release-commit-sha "$SHA_A
$SHA_A" "$(echo "$SHA_A" | tr a-f A-F)"; do
    printf '%s\n' "$bad" > "$d/.github/brain-plugin-ref"
    assert_eq "$n: pin step fails closed on [$(echo "$bad" | head -1 | cut -c1-12)...]" "EXIT" "$(run_pin_step "$wf" "$d")"
  done
  rm -f "$d/.github/brain-plugin-ref"
  assert_eq "$n: pin step fails closed with no pin file" "EXIT" "$(run_pin_step "$wf" "$d")"
done
if [[ -f "$WF_PIN" ]]; then
  w=$(tr -d '\r' < "$WF_PIN")
  if printf '%s\n' "$w" | grep -qF 'ref: ${{ github.event.repository.default_branch }}'; then
    pass "brain-plugin-pin.yml: builds the PR on the default branch, whatever ref was dispatched"
  else
    fail "brain-plugin-pin.yml: the vault checkout must pin ref to the default branch"
  fi
  assert_eq "brain-plugin-pin.yml: never merges a PR" "" "$(printf '%s\n' "$w" | grep -E 'gh pr merge|--auto' || true)"
  assert_eq "brain-plugin-pin.yml: holds no source-repo credential" "" "$(printf '%s\n' "$w" | grep -E 'BRAIN_SOURCE|create-github-app-token' || true)"
  if printf '%s\n' "$w" | grep -q 'ci-plugin-pin.sh'; then pass "brain-plugin-pin.yml: runs ci-plugin-pin.sh"; else fail "brain-plugin-pin.yml: must run ci-plugin-pin.sh"; fi
  if printf '%s\n' "$w" | grep -qE '^ +runs-on: ubuntu-[0-9]+\.[0-9]+$'; then pass "brain-plugin-pin.yml: fixed runner image"; else fail "brain-plugin-pin.yml: runs-on must be a fixed ubuntu-NN.NN image"; fi
fi
tpl="$REPO_ROOT/brain/templates/github/brain-plugin-ref"
if [[ -f "$tpl" ]]; then
  d="$T/pinstep-tpl"; mkdir -p "$d/.github"; cp "$tpl" "$d/.github/brain-plugin-ref"
  assert_eq "template pin file: the unfilled placeholder fails closed" "EXIT" "$(run_pin_step "$WF_MIR" "$d")"
else
  fail "template pin file: brain/templates/github/brain-plugin-ref ships"
fi

# --- fixtures -----------------------------------------------------------------
NATIVE="$(cd "$T" && (pwd -W 2>/dev/null || pwd))"
export GIT_CONFIG_GLOBAL="$T/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
cat > "$GIT_CONFIG_GLOBAL" <<EOF
[user]
	name = t
	email = t@e
[init]
	defaultBranch = main
[core]
	autocrlf = false
[url "file:///${NATIVE#/}/remotes/"]
	insteadOf = https://
EOF

# The plugin repo: releases 0.9.0, 0.10.0, 0.10.1 (annotated), plus tags that are not
# brain releases. 0.9.0 < 0.10.x numerically, never lexically.
P="$T/src/plugin"
mkdir -p "$P/brain" "$P/wave" "$T/remotes/github.com/karch4162"
git -C "$P" init -q
commit() { echo "$2" >> "$P/$1/f"; git -C "$P" add -A; git -C "$P" commit -qm "$3"; }
commit brain 0 "brain: seed"
git -C "$P" tag brain--v0.9.0; V090=$(git -C "$P" rev-parse HEAD)
commit brain 1 "brain: add the frobnicator"
commit wave 1 "wave: unrelated change"
git -C "$P" tag brain--v0.10.0
commit brain 2 "brain: fix the frobnicator"
git -C "$P" tag -a -m release brain--v0.10.1; V0101=$(git -C "$P" rev-parse HEAD)
commit brain 3 "brain: rc work"
git -C "$P" tag brain--v0.11.0-rc1
git -C "$P" tag wave--v9.0.0
git -C "$P" tag brain--v0.10.1-old "$V090"
git clone -q --bare "$P" "$T/remotes/github.com/karch4162/agent-infra.git"
export PLUGIN_REPO=karch4162/agent-infra

# The vault: main with a CRLF pin at 0.9.0 and a local bare origin.
V="$T/vault"
mkdir -p "$V/.github" "$V/graphify"
printf '%s  # brain--v0.9.0\r\n' "$V090" > "$V/.github/brain-plugin-ref"
echo '{}' > "$V/graphify/keep.json"
git -C "$V" init -q
git -C "$V" add -A
git -C "$V" commit -qm vault
git clone -q --bare "$V" "$T/vault-origin.git"
git -C "$V" remote add origin "$T/vault-origin.git"

# Fake gh: our one open PR at most, kept in $T/gh/open as "<url>\tfalse\t<title>".
# $T/gh/fork holds a fork PR from a same-named branch (isCrossRepository true), listed first.
# --state closed lists $T/gh/closed as "<number>\t<url>\t<isCrossRepository>\t<CLOSED|MERGED>"
# (gh's closed state includes merged PRs).
mkdir -p "$T/bin" "$T/gh"
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
d="$FAKE_GH_DIR"; echo "$*" >> "$d/log"
body=""; title=""; prev=""
for a in "$@"; do
  case "$prev" in --body-file) body="$a" ;; --title) title="$a" ;; esac
  prev="$a"
done
case "$1 $2" in
  "pr list")
    [[ -f "$d/fail-list" ]] && exit 1
    case " $* " in
      *" --state closed "*) [[ -f "$d/fail-closed" ]] && exit 1; cat "$d/closed" 2>/dev/null ;;
      *) cat "$d/fork" "$d/open" 2>/dev/null ;;
    esac
    exit 0 ;;
  "pr create")
    n=$(( $(cat "$d/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$d/n"
    printf 'https://github.com/o/v/pull/%s\tfalse\t%s\n' "$n" "$title" > "$d/open"
    cp "$body" "$d/body"; echo "https://github.com/o/v/pull/$n"; exit 0 ;;
  "pr edit")
    printf '%s\tfalse\t%s\n' "$3" "$title" > "$d/open"; cp "$body" "$d/body"; exit 0 ;;
  "pr comment")
    cat "$body" >> "$d/comments"; printf '\n\036\n' >> "$d/comments"; exit 0 ;;
  "pr view")
    cat "$d/comments" 2>/dev/null; exit 0 ;;
esac
exit 1
EOF
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh"
pin() { (cd "$V" && bash "$PIN" --vault "$V" "$@" 2>&1); }
gh_count() { cat "$T/gh/log" 2>/dev/null | grep -c "^pr $1" || true; }
remote_pin() { MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" git -C "$NATIVE/vault-origin.git" show "brain-ci/plugin-pin:.github/brain-plugin-ref" 2>/dev/null | tr -d '\r'; }
reset_vault() { git -C "$V" switch -q main 2>/dev/null; git -C "$V" reset -q --hard; }

# --- 1. malformed or missing pin: fail closed, before any lookup or PR call ------
printf 'brain--v0.9.0\n' > "$V/.github/brain-plugin-ref"
out=$(pin); rc=$?
assert_eq "malformed pin: exit 1" "1" "$rc"
assert_contains "malformed pin: REFUSED" "$out" "PLUGIN-PIN: REFUSED"
assert_eq "malformed pin: no gh call" "0" "$(gh_count '')"
reset_vault
printf '%s\n%s\n' "$V090" "$V0101" > "$V/.github/brain-plugin-ref"
out=$(pin); rc=$?
assert_eq "two SHAs in the pin: exit 1" "1" "$rc"
reset_vault
git -C "$V" rm -q .github/brain-plugin-ref
out=$(pin); rc=$?
assert_eq "missing pin: exit 1" "1" "$rc"
assert_contains "missing pin: names the file" "$out" ".github/brain-plugin-ref"
reset_vault
assert_eq "fail-closed cases pushed no branch" "" "$(remote_pin)"

# --- 2. dry run: says what it would do, pushes and opens nothing ------------------
out=$(pin --dry-run); rc=$?
assert_eq "dry run: exit 0" "0" "$rc"
assert_contains "dry run: names the move" "$out" "brain--v0.9.0 -> brain--v0.10.1"
assert_eq "dry run: no branch pushed" "" "$(remote_pin)"
assert_eq "dry run: no PR created" "0" "$(gh_count create)"
reset_vault

# --- 3. newer tag: updated pin, one PR naming both versions ------------------------
# A fork PR from a branch with the same name and the exact title is not ours: it must
# neither count as PENDING nor be edited (gh pr list --head matches forks too).
printf 'https://github.com/o/v/pull/99\ttrue\tchore(brain): pin the CI plugin to brain--v0.10.1\n' > "$T/gh/fork"
out=$(BASE=main pin); rc=$?
assert_not_contains "fork PR: never taken as our PENDING PR" "$out" "PENDING"
assert_not_contains "fork PR: never edited" "$(cat "$T/gh/log" 2>/dev/null)" "pull/99"
assert_eq "newer tag: exit 0" "0" "$rc"
assert_contains "newer tag: UPDATED old -> new" "$out" "PLUGIN-PIN: UPDATED brain--v0.9.0 -> brain--v0.10.1"
assert_eq "newer tag: pin is the annotated tag's commit, numerically newest" "$V0101  # brain--v0.10.1" "$(remote_pin)"
assert_eq "newer tag: exactly one PR created" "1" "$(gh_count create)"
assert_contains "newer tag: PR targets the base branch" "$(grep '^pr create' "$T/gh/log")" "--base main --head brain-ci/plugin-pin"
body=$(cat "$T/gh/body" 2>/dev/null)
assert_contains "body: names the old version" "$body" "brain--v0.9.0"
assert_contains "body: names the new version" "$body" "brain--v0.10.1"
assert_contains "body: lists the release in between" "$body" "brain--v0.10.0"
assert_contains "body: brain/ commit subjects" "$body" "brain: fix the frobnicator"
assert_contains "body: every brain/ commit in range" "$body" "brain: add the frobnicator"
assert_not_contains "body: commits outside brain/ left out" "$body" "wave: unrelated change"
assert_not_contains "body: commits after the new tag left out" "$body" "brain: rc work"
assert_not_contains "body: rc tags are not releases" "$body" "rc1"
assert_eq "the vault's main pin is untouched" "$V090  # brain--v0.9.0" "$(git -C "$T/vault-origin.git" show main:.github/brain-plugin-ref | tr -d '\r')"
assert_eq "never merges" "0" "$(gh_count merge)"
if command -v node >/dev/null 2>&1; then
  git -C "$V" fetch -q origin brain-ci/plugin-pin
  out=$(node "$REPO_ROOT/brain/bin/ci-mirrors.mjs" --gate main FETCH_HEAD --vault "$V" 2>&1); rc=$?
  assert_eq "gate: a pin change is never auto-merged (exit 1)" "1" "$rc"
  assert_contains "gate: AUTO-MERGE: NO for .github/brain-plugin-ref" "$out" "AUTO-MERGE: NO - 1 path(s) outside graphify/, e.g. .github/brain-plugin-ref"
fi
reset_vault

# --- 4. same run again: the open PR already pins the newest tag, nothing moves ----
before=$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)
out=$(pin); rc=$?
assert_eq "open PR at newest: exit 0" "0" "$rc"
assert_contains "open PR at newest: PENDING with its URL" "$out" "PLUGIN-PIN: PENDING"
assert_eq "open PR at newest: branch not re-pushed" "$before" "$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)"
assert_eq "open PR at newest: no second PR" "1" "$(gh_count create)"
reset_vault

# --- 4b. an open PR whose branch no longer pins the newest release is repaired ------
# PENDING is decided by the branch's pin file, never by the PR's (unchanged) title.
git -C "$V" switch -q -C stale
printf '%s  # brain--v0.10.1\n' "$V090" > "$V/.github/brain-plugin-ref"
git -C "$V" commit -qam stale && git -C "$V" push -q --force origin HEAD:refs/heads/brain-ci/plugin-pin
reset_vault
out=$(pin); rc=$?
assert_eq "stale branch: exit 0" "0" "$rc"
assert_contains "stale branch: UPDATED, not PENDING" "$out" "PLUGIN-PIN: UPDATED"
assert_eq "stale branch: pin restored" "$V0101  # brain--v0.10.1" "$(remote_pin)"
assert_eq "stale branch: the open PR was edited, no second PR" "1 1" "$(gh_count edit) $(gh_count create)"
reset_vault

# --- 5. a newer release while the PR is open: updated in place, never a second PR --
commit brain 4 "brain: second fix"
git -C "$P" tag brain--v0.10.2; V0102=$(git -C "$P" rev-parse HEAD)
git -C "$P" push -q "$T/remotes/github.com/karch4162/agent-infra.git" HEAD:main --tags 2>/dev/null ||
  git -C "$T/remotes/github.com/karch4162/agent-infra.git" fetch -q "$P" '+refs/tags/*:refs/tags/*' 'HEAD:refs/heads/main'
out=$(pin); rc=$?
assert_eq "rolling update: exit 0" "0" "$rc"
assert_contains "rolling update: UPDATED to the newest" "$out" "-> brain--v0.10.2"
assert_eq "rolling update: branch pin moved" "$V0102  # brain--v0.10.2" "$(remote_pin)"
assert_eq "rolling update: still one PR created" "1" "$(gh_count create)"
assert_eq "rolling update: the open PR was edited" "2" "$(gh_count edit)"
assert_contains "rolling update: edit targets the open PR" "$(grep '^pr edit' "$T/gh/log")" "pr edit https://github.com/o/v/pull/1"
assert_contains "rolling update: body spans from the vault's pin" "$(cat "$T/gh/body")" "brain--v0.9.0"
assert_contains "rolling update: body names the new release" "$(cat "$T/gh/body")" "brain: second fix"
reset_vault

# --- 6. same tag: no PR, no lookup of PRs at all -----------------------------------
rm -f "$T/gh/open" "$T/gh/log"
printf '%s\n' "$V0102" > "$V/.github/brain-plugin-ref"
out=$(pin); rc=$?
assert_eq "same tag: exit 0" "0" "$rc"
assert_contains "same tag: CURRENT" "$out" "PLUGIN-PIN: CURRENT brain--v0.10.2"
assert_eq "same tag: no gh call" "0" "$(gh_count '')"
reset_vault

# --- 7. a failed PR lookup pushes nothing ------------------------------------------
before=$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)
touch "$T/gh/fail-list"
out=$(pin); rc=$?
rm -f "$T/gh/fail-list"
assert_eq "failed PR lookup: exit 1" "1" "$rc"
assert_eq "failed PR lookup: branch not pushed" "$before" "$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)"
reset_vault

# --- 8. a PR a human closed unmerged skips that release, never the next (INNOV-490) --
# The vault is at 0.9.0, the newest release is 0.10.2 and no PR is open. A closed PR's
# release is read from its frozen head (refs/pull/<n>/head), never from its title.
pull_ref() {  # <n> <pinned sha>: a PR head on the vault's origin pinning that commit
  git -C "$V" switch -q -C "pr$1"
  printf '%s  # pr%s\n' "$2" "$1" > "$V/.github/brain-plugin-ref"
  git -C "$V" commit -qam "pr$1" && git -C "$V" push -q --force origin "HEAD:refs/pull/$1/head"
  reset_vault
}
rm -f "$T/gh/open" "$T/gh/fork" "$T/gh/log"
pull_ref 7 "$V0102"
pull_ref 8 "$V0102"
pull_ref 9 "$V0101"
# A fork's closed PR and a merged PR at 0.10.2 never count as a skip.
printf '8\thttps://github.com/o/v/pull/8\ttrue\tCLOSED\n7\thttps://github.com/o/v/pull/7\tfalse\tMERGED\n' > "$T/gh/closed"
before=$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)
out=$(pin); rc=$?
assert_eq "merged or fork PR: exit 0" "0" "$rc"
assert_contains "merged or fork PR: not a skip, the release is proposed" "$out" "PLUGIN-PIN: UPDATED brain--v0.9.0 -> brain--v0.10.2"
reset_vault
# Our own PR at 0.10.2, closed unmerged: 0.10.2 is skipped, nothing pushed or opened.
# An older closed PR (0.10.1) is listed after it and must not matter.
printf '9\thttps://github.com/o/v/pull/9\tfalse\tCLOSED\n7\thttps://github.com/o/v/pull/7\tfalse\tCLOSED\n' > "$T/gh/closed"
rm -f "$T/gh/open" "$T/gh/log"
before=$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)
out=$(pin); rc=$?
assert_eq "closed PR at newest: exit 0" "0" "$rc"
assert_contains "closed PR at newest: SKIPPED naming that PR" "$out" "PLUGIN-PIN: SKIPPED brain--v0.10.2 - https://github.com/o/v/pull/7"
assert_eq "closed PR at newest: branch not pushed" "$before" "$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)"
assert_eq "closed PR at newest: no PR created or edited" "0 0" "$(gh_count create) $(gh_count edit)"
reset_vault
# Only a closed PR at an older release (0.10.1): the newest is still proposed.
printf '9\thttps://github.com/o/v/pull/9\tfalse\tCLOSED\n' > "$T/gh/closed"
out=$(pin); rc=$?
assert_contains "closed PR at an older release: the newer one is proposed" "$out" "PLUGIN-PIN: UPDATED brain--v0.9.0 -> brain--v0.10.2"
reset_vault
# A failed closed-PR lookup fails closed: nothing pushed.
printf '7\thttps://github.com/o/v/pull/7\tfalse\tCLOSED\n' > "$T/gh/closed"
rm -f "$T/gh/open"
before=$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)
touch "$T/gh/fail-closed"
out=$(pin); rc=$?
rm -f "$T/gh/fail-closed"
assert_eq "failed closed-PR lookup: exit 1" "1" "$rc"
assert_eq "failed closed-PR lookup: branch not pushed" "$before" "$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)"
reset_vault
# A newer release after the skip opens a new PR.
commit brain 5 "brain: third fix"
git -C "$P" tag brain--v0.10.3
git -C "$T/remotes/github.com/karch4162/agent-infra.git" fetch -q "$P" '+refs/tags/*:refs/tags/*' 'HEAD:refs/heads/main'
rm -f "$T/gh/log"
out=$(pin); rc=$?
assert_contains "after a skip: the next release is proposed" "$out" "PLUGIN-PIN: UPDATED brain--v0.9.0 -> brain--v0.10.3"
assert_eq "after a skip: a new PR is opened" "1" "$(gh_count create)"
reset_vault

# --- 9. a human commit on the bot's branch is never force-pushed over (INNOV-491) --
# The open PR's branch pins 0.10.3; a maintainer pushes a repos.json fix on top, then
# 0.10.4 lands. The run must refuse, leave branch and PR alone, and say so on the PR.
bot_head=$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)
git -C "$V" fetch -q origin brain-ci/plugin-pin && git -C "$V" switch -q -C human FETCH_HEAD
echo '{"repos":[]}' > "$V/repos.json"
git -C "$V" add repos.json && git -C "$V" commit -qm "fix repos.json for the new release"
git -C "$V" push -q origin HEAD:refs/heads/brain-ci/plugin-pin
human_head=$(git -C "$V" rev-parse HEAD)
reset_vault
commit brain 6 "brain: fourth fix"
git -C "$P" tag brain--v0.10.4; V0104=$(git -C "$P" rev-parse HEAD)
git -C "$T/remotes/github.com/karch4162/agent-infra.git" fetch -q "$P" '+refs/tags/*:refs/tags/*' 'HEAD:refs/heads/main'
rm -f "$T/gh/log" "$T/gh/comments"
out=$(pin); rc=$?
assert_eq "human commit: exit 1" "1" "$rc"
assert_contains "human commit: REFUSED naming the branch" "$out" "PLUGIN-PIN: REFUSED - brain-ci/plugin-pin has"
assert_contains "human commit: names the extra commit" "$out" "${human_head:0:12}"
assert_not_contains "human commit: the bot's own commit is not listed" "$out" "${bot_head:0:12}"
assert_eq "human commit: branch not force-pushed" "$human_head" "$(git -C "$T/vault-origin.git" rev-parse brain-ci/plugin-pin)"
assert_eq "human commit: PR not edited, none created" "0 0" "$(gh_count edit) $(gh_count create)"
assert_eq "human commit: one comment on the open PR" "1" "$(gh_count comment)"
assert_contains "human commit: comment names the commit" "$(cat "$T/gh/comments" 2>/dev/null)" "${human_head:0:12}"
reset_vault
out=$(pin); rc=$?
assert_eq "human commit, next run: still exit 1" "1" "$rc"
assert_eq "human commit, next run: no repeat comment" "1" "$(gh_count comment)"
reset_vault
# Negative control: once the human commit is gone, the bot-only branch moves as before.
git -C "$T/vault-origin.git" update-ref refs/heads/brain-ci/plugin-pin "$bot_head"
rm -f "$T/gh/log"
out=$(pin); rc=$?
assert_eq "bot-only branch: exit 0" "0" "$rc"
assert_contains "bot-only branch: UPDATED to the newest" "$out" "-> brain--v0.10.4"
assert_eq "bot-only branch: pin moved" "$V0104  # brain--v0.10.4" "$(remote_pin)"
assert_eq "bot-only branch: no comment" "0" "$(gh_count comment)"
reset_vault

echo
echo "Passed: $PASSED  Failed: $FAILED"
[[ $FAILED -eq 0 ]]
