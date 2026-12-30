#!/usr/bin/env bash
# test-wave.sh — the wave plugin's per-repo config contract.
#
# Wave runs in any repo, so everything project-specific comes from the target
# repo's .claude/wave/config.env (+ optional notes.md). This suite pins that:
# no config fails loudly; the worker prompt carries the configured tracker,
# states, base branch and project notes; the review/tiebreak paths it hands the
# worker are absolute and exist (a worker runs in another session, where a
# repo-relative path to a plugin script is empty); triage reads Jira JSON.
#
# Run:  bash tests/test-wave.sh   (from anywhere)
# No network, no Orca: only DRY_RUN and triage's no-model path are exercised.
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
WAVE="$REPO_ROOT/wave/skills/wave"

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT
# STOP lives in a machine-wide control folder; never read the real one (INNOV-454).
export WAVE_CONTROL_DIR="$TMPROOT/no-control"

pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
fail() {
  FAILED=$((FAILED + 1))
  echo "FAIL $1"
  shift
  local l
  for l in "$@"; do echo "     $l"; done
}
assert_eq() { # name expected actual
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "expected: [$2]" "actual:   [$3]"; fi
}
assert_contains() { # name haystack needle
  if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1" "expected to contain: [$3]" "actual: [$2]"; fi
}
assert_not_contains() { # name haystack needle
  if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1" "expected NOT to contain: [$3]"; fi
}

if ! command -v python >/dev/null 2>&1; then
  echo "SKIP: no python on PATH — wave's scripts use it for JSON." >&2
  exit 0
fi

# A scratch repo whose origin/HEAD points at origin/trunk, with the given config.
new_sandbox() { # config-body
  BOX="$(mktemp -d "$TMPROOT/boxXXXXXX")"
  git -C "$BOX" init -q -b trunk
  git -C "$BOX" config user.email t@t.t
  git -C "$BOX" config user.name t
  git -C "$BOX" commit -q --allow-empty -m initial
  git -C "$BOX" update-ref refs/remotes/origin/trunk HEAD
  git -C "$BOX" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
  if [[ -n "$1" ]]; then
    mkdir -p "$BOX/.claude/wave"
    printf '%s\n' "$1" >"$BOX/.claude/wave/config.env"
  fi
}

JIRA_CONFIG="WAVE_TRACKER=jira
WAVE_JIRA_SITE=example.atlassian.net
WAVE_QUEUE='project = ABC AND labels = agent-ready'
WAVE_STATE_START='In Progress'
WAVE_STATE_DONE='Validate'
WAVE_FILE_TO='Jira project ABC'"

spawn_dry() { # extra-env...
  (cd "$BOX" && env DRY_RUN=1 "$@" bash "$WAVE/spawn.sh" ABC-7) >"$BOX/out.txt" 2>&1
  echo $?
}

echo "--- 1. no config fails loudly and names the file ---"
new_sandbox ""
st="$(spawn_dry)"
assert_eq "no-config/exit-1" "1" "$st"
assert_contains "no-config/names-file" "$(cat "$BOX/out.txt")" ".claude/wave/config.env"

echo "--- 2. a missing required key is named ---"
new_sandbox "WAVE_TRACKER=jira"
st="$(spawn_dry)"
assert_eq "missing-key/exit-1" "1" "$st"
assert_contains "missing-key/names-key" "$(cat "$BOX/out.txt")" "WAVE_QUEUE"

echo "--- 3. jira config drives the worker prompt ---"
new_sandbox "$JIRA_CONFIG"
st="$(spawn_dry AUTO_SUCCESSOR=1)"
out="$(cat "$BOX/out.txt")"
assert_eq "jira/exit-0" "0" "$st"
assert_contains "jira/tracker-ops" "$out" "acli\` CLI (site example.atlassian.net"
assert_contains "jira/acli-assign" "$out" "acli jira workitem assign --key <KEY> --assignee @me"
assert_not_contains "jira/no-mcp-route" "$out" "Atlassian MCP Jira tools"
assert_contains "jira/start-state" "$out" "In Progress"
assert_contains "jira/done-state" "$out" "set the issue Validate"
assert_contains "jira/base-from-origin-head" "$out" "PR against trunk"
assert_contains "jira/queue-in-refill" "$out" "project = ABC AND labels = agent-ready"
assert_contains "jira/file-to" "$out" "File follow-ups to Jira project ABC"
assert_not_contains "jira/no-linear-verbs" "$out" "orca linear"
assert_contains "jira/load-timeouts-not-gate-loop" "$out" "not a failure on the same command: do not gate-loop"
assert_contains "jira/no-vendor-feedback" "$out" "never to the host's or any vendor's feedback or bug-report channel"
assert_contains "jira/grok-timeout-not-a-NO" "$out" "grok-timeout (fallback) is not a NO"

echo "--- 4. worker script paths are absolute and exist ---"
review_path="$(grep -o 'bash "[^"]*/review.sh"' <<<"$out" | head -1 | sed 's/^bash "//; s/"$//')"
assert_eq "paths/review-absolute" "/" "${review_path:0:1}"
if [[ -f "$review_path" ]]; then pass "paths/review-exists"; else fail "paths/review-exists" "not a file: [$review_path]"; fi

echo "--- 5. notes.md is appended as project rules ---"
printf 'Never touch the shared Supabase.\n' >"$BOX/.claude/wave/notes.md"
spawn_dry >/dev/null
assert_contains "notes/appended" "$(cat "$BOX/out.txt")" "Never touch the shared Supabase."

echo "--- 6. linear config uses orca linear, no successor by default ---"
new_sandbox "WAVE_TRACKER=linear
WAVE_QUEUE='team SPO, label agent-ready'
WAVE_STATE_START='In Progress'
WAVE_STATE_DONE=Done
WAVE_FILE_TO='team SPO'
WAVE_BASE=origin/development"
spawn_dry >/dev/null
out="$(cat "$BOX/out.txt")"
assert_contains "linear/tracker-ops" "$out" "orca linear"
assert_contains "linear/base-override" "$out" "PR against development"
assert_contains "linear/no-successor" "$out" "Do NOT spawn a successor"

echo "--- 7. triage reads a saved Jira search result ---"
new_sandbox "$JIRA_CONFIG"
cat >"$BOX/issues.json" <<'EOF'
{"issues":{"nodes":[{"key":"ABC-1","fields":{"summary":"First thing","description":"no refs here","labels":["agent-ready"]}},
{"key":"ABC-2","fields":{"summary":"Second thing","description":"still none"}}]}}
EOF
out="$(cd "$BOX" && bash "$WAVE/triage.sh" --json issues.json 2>&1)"
assert_contains "triage/row-1" "$out" "| ABC-1 | - | no file:line cited | First thing |"
assert_contains "triage/row-2" "$out" "| ABC-2 | - | no file:line cited | Second thing |"

echo "--- 8. triage refuses to shell-fetch jira ids ---"
out="$(cd "$BOX" && bash "$WAVE/triage.sh" ABC-1 2>&1)"; st=$?
assert_eq "triage-jira-ids/exit-2" "2" "$st"
assert_contains "triage-jira-ids/says-json" "$out" "--json"

echo "--- 9. TIER sizes the review: normal is the default and keeps the loop ---"
new_sandbox "$JIRA_CONFIG"
st="$(spawn_dry)"
out="$(cat "$BOX/out.txt")"
assert_eq "tier-normal/exit-0" "0" "$st"
assert_contains "tier-normal/header" "$out" "tier normal"
assert_contains "tier-normal/loop" "$out" "Stop after 3 review rounds"
assert_not_contains "tier-normal/no-plan" "$out" "plan-review.sh"
assert_contains "tier-normal/tier-line" "$out" "Its first line is TIER: normal"

echo "--- 10. TIER=quick runs one round and escalates on a risk trigger ---"
st="$(spawn_dry TIER=quick)"
out="$(cat "$BOX/out.txt")"
assert_eq "tier-quick/exit-0" "0" "$st"
assert_contains "tier-quick/one-round" "$out" "one correctness round, plus one re-review after a NO"
assert_contains "tier-quick/rereview-on-no" "$out" "re-run
   the same review command once on the fixed diff (REVIEW ROUNDS: 2)"
assert_contains "tier-quick/pr-only-on-yes" "$out" "Open the PR only if the last round says REVIEW VERDICT: YES"
assert_contains "tier-quick/no-pr-marker" "$out" "NO PR - review NO after 2 rounds"
assert_contains "verdict-no-is-not-incomplete" "$out" "REVIEW VERDICT: NO is different"
assert_contains "tier-quick/escalates" "$out" "TIER: quick -> normal"
assert_not_contains "tier-quick/no-plan" "$out" "plan-review.sh"

echo "--- 11. TIER=risk reviews the plan before code, then always adds Grok ---"
st="$(spawn_dry TIER=risk)"
out="$(cat "$BOX/out.txt")"
assert_eq "tier-risk/exit-0" "0" "$st"
plan_path="$(grep -o 'bash "[^"]*/plan-review.sh"' <<<"$out" | head -1 | sed 's/^bash "//; s/"$//')"
if [[ -f "$plan_path" ]]; then pass "tier-risk/plan-review-exists"; else fail "tier-risk/plan-review-exists" "not a file: [$plan_path]"; fi
assert_contains "tier-risk/plan-tiebreak" "$out" "tiebreak.sh\" --plan ABC-7"
assert_contains "tier-risk/always-grok" "$out" "Tier risk: Codex Terra correctness plus Grok"
plan_line="$(grep -n '^1.5 Tier risk' <<<"$out" | cut -d: -f1)"
code_line="$(grep -n '^2. Work it' <<<"$out" | cut -d: -f1)"
if [[ -n "$plan_line" && -n "$code_line" && "$plan_line" -lt "$code_line" ]]; then
  pass "tier-risk/plan-before-code"
else
  fail "tier-risk/plan-before-code" "plan line [$plan_line], code line [$code_line]"
fi

echo "--- 12. an unknown TIER fails loudly ---"
st="$(spawn_dry TIER=huge)"
assert_eq "tier-bad/exit-1" "1" "$st"
assert_contains "tier-bad/names-tiers" "$(cat "$BOX/out.txt")" "quick, normal, or risk"

echo "--- 13. the PR body carries the review markers (SPO-639): the worktree comment dies at sweep ---"
st="$(spawn_dry TIER=risk)"
out="$(cat "$BOX/out.txt")"
assert_eq "pr-markers/exit-0" "0" "$st"
assert_contains "pr-markers/block" "$out" "## Wave"
for m in "TIER:" "PLAN REVIEWER:" "PLAN CRITIC:" "REVIEWER:" "ARCHITECTURE REVIEWER:" "TIE-BREAKER:" "REVIEW ROUNDS:" "REVIEWER DISMISSED:" "NOT VERIFIED IN BROWSER:" "MIGRATION:"; do
  assert_contains "pr-markers/$m" "$(sed -n '/## Wave/,/^6\. /p' <<<"$out")" "$m"
done
pr_line="$(grep -n '^5. Open the PR' <<<"$out" | cut -d: -f1)"
blk_line="$(grep -n '## Wave' <<<"$out" | head -1 | cut -d: -f1)"
sum_line="$(grep -n '^7. Record a summary' <<<"$out" | cut -d: -f1)"
if [[ -n "$pr_line" && -n "$blk_line" && -n "$sum_line" && "$pr_line" -lt "$blk_line" && "$blk_line" -lt "$sum_line" ]]; then
  pass "pr-markers/in-step-5"
else
  fail "pr-markers/in-step-5" "pr [$pr_line] block [$blk_line] summary [$sum_line]"
fi

echo "--- 13. plan-review and tiebreak --plan refuse without their inputs ---"
out="$(cd "$BOX" && bash "$WAVE/plan-review.sh" ABC-7 2>&1)"; st=$?
assert_eq "plan-review-no-plan/exit-1" "1" "$st"
assert_contains "plan-review-no-plan/says" "$out" "NO PLAN REVIEW"
out="$(cd "$BOX" && bash "$WAVE/tiebreak.sh" --plan ABC-7 2>&1)"; st=$?
assert_eq "tiebreak-plan-no-logs/exit-1" "1" "$st"
assert_contains "tiebreak-plan-no-logs/says" "$out" "NO ASTRA TIE-BREAK: requires completed Codex, Grok, and plan logs"

echo "--- 14. guard_readonly fails a reviewer that edits the worktree ---"
printf 'tracked\n' >"$BOX/kept.txt"
git -C "$BOX" add kept.txt && git -C "$BOX" commit -q -m kept
guard() { (cd "$BOX" && . "$WAVE/lib.sh" && wave_exclude '.wave-review.*' && guard_readonly "$@"); echo $?; }
assert_eq "guard/read-only-passes" "0" "$(guard grep -q tracked kept.txt)"
assert_eq "guard/reviewer-status-kept" "7" "$(guard sh -c 'exit 7')"
assert_eq "guard/edit-tracked" "3" "$(guard sh -c 'echo changed >> kept.txt')"
git -C "$BOX" checkout -q -- kept.txt
assert_eq "guard/new-untracked" "3" "$(guard sh -c 'echo x > stray.txt')"
rm -f "$BOX/stray.txt"
assert_eq "guard/own-log-is-not-an-edit" "0" "$(guard sh -c 'echo log > .wave-review.grok.log')"
# negative control: an untracked file that already existed, edited in place
printf 'a\n' >"$BOX/pre.txt"
assert_eq "guard/edit-untracked" "3" "$(guard sh -c 'echo b >> pre.txt')"
rm -f "$BOX/pre.txt"

# --- bootstrap (INNOV-383): config.env from the vault's brain.json + flags ---
export BRAIN_HOME="$TMPROOT/brain-home"  # never the real registry
new_vault() { # brain.json body (printf %b, so \r\n works)
  VAULT="$(mktemp -d "$TMPROOT/vaultXXXXXX")"
  printf '%b' "$1" >"$VAULT/brain.json"
}
boot() { # env-and-args... ; runs bootstrap in $BOX, output in $BOX/boot.txt
  (cd "$BOX" && env "$@") >"$BOX/boot.txt" 2>&1
  echo $?
}
CFG() { echo "$BOX/.claude/wave/config.env"; }

echo "--- 15. bootstrap: jira brain.json -> a config lib.sh accepts ---"
new_sandbox ""
new_vault '{"tracker": {"type": "jira", "project": "INNOV", "site": "vendsy.atlassian.net"}}\n'
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label brain-plugin)"
assert_eq "boot-jira/exit-0" "0" "$st"
assert_contains "boot-jira/prints-config" "$(cat "$BOX/boot.txt")" "WAVE_TRACKER=jira"
assert_contains "boot-jira/says-commit" "$(cat "$BOX/boot.txt")" "commit"
cfg="$(cat "$(CFG)")"
assert_contains "boot-jira/queue" "$cfg" "WAVE_QUEUE='project = INNOV AND labels = brain-plugin AND labels = agent-ready AND statusCategory = \"To Do\" AND assignee IS EMPTY ORDER BY priority DESC'"
assert_contains "boot-jira/site" "$cfg" "WAVE_JIRA_SITE='vendsy.atlassian.net'"
assert_contains "boot-jira/default-done" "$cfg" "WAVE_STATE_DONE='Validate'"
assert_contains "boot-jira/file-to" "$cfg" "WAVE_FILE_TO='Jira project INNOV, label brain-plugin'"
st="$(spawn_dry)"
assert_eq "boot-jira/lib-accepts" "0" "$st"
assert_contains "boot-jira/prompt-site" "$(cat "$BOX/out.txt")" "(site vendsy.atlassian.net;"

echo "--- 16. bootstrap: CRLF brain.json parses the same ---"
new_sandbox ""
new_vault '{\r\n  "tracker": { "type": "jira", "project": "INNOV", "site": "vendsy.atlassian.net" }\r\n}\r\n'
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label brain-plugin)"
assert_eq "boot-crlf/exit-0" "0" "$st"
assert_contains "boot-crlf/site-no-cr" "$(cat "$(CFG)")" "WAVE_JIRA_SITE='vendsy.atlassian.net'
"
assert_eq "boot-crlf/lib-accepts" "0" "$(spawn_dry)"

echo "--- 17. bootstrap: linear brain.json uses its team key ---"
new_sandbox ""
new_vault '{"tracker": {"type": "linear", "team": "SPO"}}\n'
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-linear/exit-0" "0" "$st"
cfg="$(cat "$(CFG)")"
assert_contains "boot-linear/queue" "$cfg" "WAVE_QUEUE='team SPO, state Backlog, label sports, label agent-ready, unassigned'"
assert_contains "boot-linear/team" "$cfg" "WAVE_LINEAR_TEAM='SPO'"
assert_contains "boot-linear/default-done" "$cfg" "WAVE_STATE_DONE='In Review'"
assert_not_contains "boot-linear/no-site" "$cfg" "WAVE_JIRA_SITE"
st="$(spawn_dry)"
assert_eq "boot-linear/lib-accepts" "0" "$st"
assert_contains "boot-linear/prompt" "$(cat "$BOX/out.txt")" "orca linear"

echo "--- 18. bootstrap: no vault binding asks for the tracker, writes nothing ---"
new_sandbox ""
st="$(boot bash "$WAVE/bootstrap.sh" --label x)"
assert_eq "boot-unbound/exit-2" "2" "$st"
assert_contains "boot-unbound/need-tracker" "$(cat "$BOX/boot.txt")" "NEED: tracker"
if [[ ! -e "$(CFG)" ]]; then pass "boot-unbound/no-write"; else fail "boot-unbound/no-write" "config.env was written"; fi
st="$(boot bash "$WAVE/bootstrap.sh" --label x --tracker jira --project ABC --site a.atlassian.net)"
assert_eq "boot-unbound/flags-exit-0" "0" "$st"
assert_eq "boot-unbound/flags-lib-accepts" "0" "$(spawn_dry)"

echo "--- 19. bootstrap: tracker type none, missing site, missing label ---"
new_sandbox ""
new_vault '{"tracker": {"type": "none"}}\n'
boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label x >/dev/null
assert_contains "boot-none/need-tracker" "$(cat "$BOX/boot.txt")" "NEED: tracker"
new_vault '{"tracker": {"type": "jira", "project": "INNOV"}}\n'
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label x)"
assert_eq "boot-nosite/exit-2" "2" "$st"
assert_contains "boot-nosite/need-site" "$(cat "$BOX/boot.txt")" "NEED: site"
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh")"
assert_eq "boot-nolabel/exit-2" "2" "$st"
assert_contains "boot-nolabel/need-label" "$(cat "$BOX/boot.txt")" "NEED: label"
if [[ ! -e "$(CFG)" ]]; then pass "boot-need/no-write"; else fail "boot-need/no-write" "config.env was written"; fi

echo "--- 20. bootstrap: a quote or newline in a value is refused ---"
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --site s --label "x'; touch pwned; '")"
assert_eq "boot-quote/exit-1" "1" "$st"
if [[ ! -e "$(CFG)" ]]; then pass "boot-quote/no-write"; else fail "boot-quote/no-write" "config.env was written"; fi
# negative control for the quoting: a metacharacter in the site must stay data when lib.sh sources it
boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label x --site 'a.atlassian.net;touch$IFS"pwned"' >/dev/null
spawn_dry >/dev/null
if [[ ! -e "$BOX/pwned" ]]; then pass "boot-metachar/not-executed"; else fail "boot-metachar/not-executed" "lib.sh ran code from the site value"; fi
assert_contains "boot-metachar/kept-as-data" "$(cat "$BOX/out.txt")" 'a.atlassian.net;touch$IFS"pwned"'

echo "--- 21. bootstrap: .brain/config.json binding resolves via the registry ---"
new_sandbox ""
new_vault '{"tracker": {"type": "linear", "team": "SPO"}}\n'
mkdir -p "$BOX/.brain" "$BRAIN_HOME"
printf '{"version":1,"vault":"abc123"}\n' >"$BOX/.brain/config.json"
printf '{"version":1,"vaults":[{"id":"abc123","path":"%s"}]}\n' "$(cygpath -m "$VAULT" 2>/dev/null || echo "$VAULT")" >"$BRAIN_HOME/registry.json"
st="$(boot bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-binding/exit-0" "0" "$st"
assert_contains "boot-binding/team" "$(cat "$(CFG)" 2>/dev/null)" "WAVE_LINEAR_TEAM='SPO'"

echo "--- 21b. bootstrap: the binding wins over a BRAIN_ROOT naming another vault (INNOV-462) ---"
BOUND="$VAULT"
rm -f "$(CFG)"
new_vault '{"tracker": {"type": "jira", "project": "OTHER", "site": "other.atlassian.net"}}\n'
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-precedence/exit-0" "0" "$st"
assert_contains "boot-precedence/bound-team" "$(cat "$(CFG)" 2>/dev/null)" "WAVE_LINEAR_TEAM='SPO'"
assert_not_contains "boot-precedence/not-env" "$(cat "$(CFG)" 2>/dev/null)" "OTHER"
assert_contains "boot-precedence/warns" "$(cat "$BOX/boot.txt")" "VAULT: binding $(basename "$BOUND") overrides BRAIN_ROOT="
# negative control: BRAIN_ROOT at the bound vault itself is no mismatch
rm -f "$(CFG)"
boot BRAIN_ROOT="$BOUND" bash "$WAVE/bootstrap.sh" --label sports >/dev/null
assert_not_contains "boot-precedence/same-no-warn" "$(cat "$BOX/boot.txt")" "VAULT:"

echo "--- 21b2. bootstrap: BRAIN_ROOT at a session worktree of the bound vault is kept (INNOV-462) ---"
git -C "$BOUND" init -q -b main && git -C "$BOUND" add brain.json \
  && git -C "$BOUND" -c user.name=t -c user.email=t@t.t commit -q -m seed
SESS="$TMPROOT/sess-$RANDOM"
git -C "$BOUND" worktree add -q -b sess462 "$SESS"
printf '{"tracker": {"type": "linear", "team": "SESS"}}\n' >"$SESS/brain.json"  # tells the two apart
rm -f "$(CFG)"
st="$(boot BRAIN_ROOT="$SESS" bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-session/exit-0" "0" "$st"
assert_contains "boot-session/session-team" "$(cat "$(CFG)" 2>/dev/null)" "WAVE_LINEAR_TEAM='SESS'"
assert_not_contains "boot-session/no-warn" "$(cat "$BOX/boot.txt")" "VAULT:"
rm -f "$(CFG)"

echo "--- 21c. bootstrap: a linked worktree reads the main checkout's binding (INNOV-462) ---"
WT="$TMPROOT/wt-$RANDOM"
git -C "$BOX" worktree add -q -b wt462 "$WT"
printf '{"version":1,\r\n"vault":"abc123"}\r\n' >"$BOX/.brain/config.json"  # CRLF binding parses the same
st="$( (cd "$WT" && BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports) >"$BOX/boot.txt" 2>&1; echo $?)"
assert_eq "boot-worktree/exit-0" "0" "$st"
assert_contains "boot-worktree/bound-team" "$(cat "$WT/.claude/wave/config.env" 2>/dev/null)" "WAVE_LINEAR_TEAM='SPO'"

echo "--- 21d. bootstrap: an unregistered binding never falls back to BRAIN_ROOT (INNOV-462) ---"
rm -f "$(CFG)"
printf '{"version":1,"vault":"not-registered"}\n' >"$BOX/.brain/config.json"
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-unregistered/exit-2" "2" "$st"
assert_contains "boot-unregistered/why" "$(cat "$BOX/boot.txt")" "not-registered is not in"
if [[ ! -e "$(CFG)" ]]; then pass "boot-unregistered/no-write"; else fail "boot-unregistered/no-write" "config.env was written"; fi
printf '{"version":1, truncated' >"$BOX/.brain/config.json"
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-malformed/exit-2" "2" "$st"
assert_contains "boot-malformed/why" "$(cat "$BOX/boot.txt")" "unreadable or not a JSON object"
if [[ ! -e "$(CFG)" ]]; then pass "boot-malformed/no-write"; else fail "boot-malformed/no-write" "config.env was written"; fi
# GIT_DIR naming the bound vault must not make another BRAIN_ROOT look like the same vault
printf '{"version":1,"vault":"abc123"}\n' >"$BOX/.brain/config.json"
st="$(boot GIT_DIR="$BOUND/.git" BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports)"
assert_contains "boot-gitdir/warns" "$(cat "$BOX/boot.txt")" "VAULT: binding"
rm -f "$(CFG)"

echo "--- 22. bootstrap: an existing config.env is byte-identical ---"
new_sandbox ""
mkdir -p "$BOX/.claude/wave"
printf 'WAVE_TRACKER=jira \r\n# hand-edited\r\n' >"$(CFG)"
cp "$(CFG)" "$BOX/before"
new_vault '{"tracker": {"type": "linear", "team": "SPO"}}\n'
st="$(boot BRAIN_ROOT="$VAULT" bash "$WAVE/bootstrap.sh" --label sports)"
assert_eq "boot-existing/exit-0" "0" "$st"
if cmp -s "$BOX/before" "$(CFG)"; then pass "boot-existing/byte-identical"; else fail "boot-existing/byte-identical" "config.env changed"; fi
assert_contains "boot-existing/says-kept" "$(cat "$BOX/boot.txt")" "already exists"

echo "--- 23. lib.sh refusal points at the bootstrap ---"
new_sandbox ""
spawn_dry >/dev/null
assert_contains "no-config/names-bootstrap" "$(cat "$BOX/out.txt")" "bootstrap.sh"

# --- Grok timeout and Windows env (INNOV-391, INNOV-392): stub codex, grok, timeout,
# cygpath on PATH. grok.plan holds one line per grok call: "<exit> <output>" (printf %b),
# or "<exit> MKDIR" to drop a literal %SystemDrive%/ tree in cwd like the real bug did.
STUB="$TMPROOT/stub"
mkdir -p "$STUB/bin"
cat >"$STUB/bin/grok" <<'EOF'
#!/bin/sh
n=$(( $(cat "$STUB/grok.n" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$STUB/grok.n"
env >"$STUB/grok.env"
line="$(sed -n "${n}p" "$STUB/grok.plan")"
rc="${line%% *}"; text="${line#* }"
if [ "$text" = MKDIR ]; then mkdir -p "./%SystemDrive%/ProgramData" && echo x >"./%SystemDrive%/ProgramData/c.db"
else printf '%b\n' "$text"; fi
exit "$rc"
EOF
cat >"$STUB/bin/timeout" <<'EOF'
#!/bin/sh
echo "$1" >>"$STUB/timeout.limits"; shift; exec "$@"
EOF
cat >"$STUB/bin/codex" <<'EOF'
#!/bin/sh
cat >/dev/null
[ -z "${CODEX_QUOTA:-}" ] || { echo "error: usage limit reached" >&2; exit 1; }
case "$*" in *"PLAN VERDICT"*) echo "PLAN VERDICT: APPROVE" ;; *) [ -n "${CODEX_NO_VERDICT:-}" ] || echo "REVIEW VERDICT: YES"; echo "TEST VERDICT: none" ;; esac
EOF
cat >"$STUB/bin/cygpath" <<'EOF'
#!/bin/sh
case "$1 $2" in "-w -W") echo 'C:\WINDOWS' ;; "-w -F") echo 'C:\ProgramData' ;; *) echo "$2" ;; esac
EOF
chmod +x "$STUB/bin/"*
export STUB
grok_run() { # script plan-lines... ; output in $BOX/out.txt, prints exit status
  local script="$1"; shift
  rm -f "$STUB/grok.n" "$STUB/grok.env" "$STUB/timeout.limits"
  printf '%s\n' "$@" >"$STUB/grok.plan"
  (cd "$BOX" && PATH="$STUB/bin:$PATH" RISK_REVIEW="${RISK:-1}" bash "$WAVE/$script" ABC-7) >"$BOX/out.txt" 2>&1
  echo $?
}
new_sandbox "$JIRA_CONFIG"
echo change >"$BOX/change.txt"
printf 'the plan\n' >"$BOX/.wave-plan.md"
PASS_OUT='0 looks fine\nARCHITECTURE VERDICT: PASS'

echo "--- 24. grok timeout once: retried at 1.5x, verdict used ---"
st="$(grok_run review.sh '124 I will start by reading' "$PASS_OUT")"
assert_eq "grok-retry/exit-0" "0" "$st"
assert_eq "grok-retry/two-calls" "2" "$(cat "$STUB/grok.n")"
assert_eq "grok-retry/limits" "900 1350" "$(tail -2 "$STUB/timeout.limits" | tr '\n' ' ' | sed 's/ $//')"
assert_eq "grok-retry/marker" "1" "$(grep -cx 'ARCHITECTURE REVIEWER: grok' "$BOX/out.txt")"

echo "--- 25. grok timeout twice: fallback marker, PR may open ---"
st="$(grok_run review.sh '124 I will start' '124 I will start again')"
assert_eq "grok-2timeouts/exit-0" "0" "$st"
assert_contains "grok-2timeouts/marker" "$(cat "$BOX/out.txt")" "ARCHITECTURE REVIEWER: grok-timeout (fallback)"
assert_not_contains "grok-2timeouts/no-NO" "$(cat "$BOX/out.txt")" "NO GROK"
assert_eq "grok-2timeouts/no-third" "2" "$(cat "$STUB/grok.n")"

echo "--- 26. grok exit 0 with no verdict: not retried, still blocks ---"
st="$(grok_run review.sh '0 I will start by reading' "$PASS_OUT")"
assert_eq "grok-incomplete/exit-1" "1" "$st"
assert_contains "grok-incomplete/says" "$(cat "$BOX/out.txt")" "NO GROK ARCHITECTURE REVIEW: incomplete verdict (exit 0)"
assert_eq "grok-incomplete/one-call" "1" "$(cat "$STUB/grok.n")"
st="$(grok_run review.sh '1 boom')"
assert_contains "grok-crash/exit-code" "$(cat "$BOX/out.txt")" "incomplete verdict (exit 1)"

echo "--- 26b. Orca worker, no WAVE_IMPLEMENTER: the run's status names Codex, so Opus reviews ---"
cat >"$STUB/bin/claude" <<'EOF'
#!/bin/sh
cat >/dev/null
echo "REVIEW VERDICT: YES"
echo "TEST VERDICT: none"
EOF
chmod +x "$STUB/bin/claude"
mkdir -p "$BOX/.claude/wave/runs/abc-7"
printf '{\n  "ticket_id": "ABC-7",\n  "agent": "codex"\n}\n' >"$BOX/.claude/wave/runs/abc-7/status.json"
st="$(unset WAVE_IMPLEMENTER; grok_run review.sh "$PASS_OUT")"
assert_eq "orca-implementer/exit-0" "0" "$st"
assert_contains "orca-implementer/opus" "$(cat "$BOX/out.txt")" "REVIEWER: claude-opus"
assert_not_contains "orca-implementer/no-terra" "$(cat "$BOX/out.txt")" "REVIEWER: codex-terra"
rm -rf "$BOX/.claude/wave/runs" "$STUB/bin/claude"

echo "--- 26c. Codex prints no REVIEW VERDICT: incomplete, never inferred (INNOV-450) ---"
st="$(CODEX_NO_VERDICT=1 grok_run review.sh "$PASS_OUT")"
assert_eq "no-review-verdict/exit-1" "1" "$st"
assert_contains "no-review-verdict/says" "$(cat "$BOX/out.txt")" "NO CODEX REVIEW: Codex Terra did not return a complete REVIEW VERDICT"
st="$(grok_run review.sh "$PASS_OUT")"
assert_contains "review-verdict/passed-through" "$(cat "$BOX/out.txt")" "REVIEW VERDICT: YES"

echo "--- 26d. Codex quota fallback honours ALLOWED_MODELS (INNOV-469) ---"
cat >"$STUB/bin/claude" <<'EOF2'
#!/bin/sh
cat >/dev/null
echo called >>"$STUB/claude.calls"
echo "REVIEW VERDICT: YES"
echo "TEST VERDICT: none"
EOF2
chmod +x "$STUB/bin/claude"
FB_OUT='0 fine\nREVIEW VERDICT: YES\nTEST VERDICT: none'
# negative control: no list, Grok is still the first fallback
rm -f "$STUB/claude.calls"
st="$(unset WAVE_ALLOWED_MODELS; CODEX_QUOTA=1 RISK=0 grok_run review.sh "$FB_OUT")"
assert_eq "allowed-unset/exit-0" "0" "$st"
assert_contains "allowed-unset/grok" "$(cat "$BOX/out.txt")" "REVIEWER: grok-fallback (codex quota exhausted)"
# Grok and Sonnet both outside the list: blocks, neither runs
rm -f "$STUB/claude.calls"
st="$(WAVE_ALLOWED_MODELS='opus, GPT-6.1-Terra' CODEX_QUOTA=1 RISK=0 grok_run review.sh "$FB_OUT")"
assert_eq "allowed-none/exit-1" "1" "$st"
assert_contains "allowed-none/NO" "$(cat "$BOX/out.txt")" "NO CODEX REVIEW: Codex quota exhausted and no fallback"
assert_eq "allowed-none/no-grok" "" "$(cat "$STUB/grok.n" 2>/dev/null)"
assert_eq "allowed-none/no-sonnet" "" "$(cat "$STUB/claude.calls" 2>/dev/null)"
# an Orca worker has no WAVE_* env: the list comes from the file the tick wrote into the run; Grok is skipped
mkdir -p "$BOX/.claude/wave/runs/abc-7"
printf 'opus,gpt-6.1-terra,sonnet\r\n' >"$BOX/.claude/wave/runs/abc-7/allowed_models"
# the run's list wins over an env/config.env value that would allow Grok
st="$(WAVE_ALLOWED_MODELS=grok,sonnet CODEX_QUOTA=1 RISK=0 grok_run review.sh "$FB_OUT")"
assert_eq "allowed-status/exit-0" "0" "$st"
assert_contains "allowed-status/sonnet" "$(cat "$BOX/out.txt")" "REVIEWER: sonnet-fallback (codex quota exhausted)"
assert_eq "allowed-status/no-grok" "" "$(cat "$STUB/grok.n" 2>/dev/null)"
rm -rf "$BOX/.claude/wave/runs" "$STUB/bin/claude" "$STUB/claude.calls"

echo "--- 27. plan-review: REVISE still reported, timeouts fall back ---"
st="$(grok_run plan-review.sh '0 the plan misses a caller\nPLAN VERDICT: REVISE')"
assert_eq "plan-revise/exit-0" "0" "$st"
assert_contains "plan-revise/verdict" "$(cat "$BOX/out.txt")" "PLAN VERDICT: REVISE"
assert_eq "plan-revise/critic" "1" "$(grep -cx 'PLAN CRITIC: grok' "$BOX/out.txt")"
st="$(grok_run plan-review.sh '124 reading' '124 reading')"
assert_eq "plan-2timeouts/exit-0" "0" "$st"
assert_contains "plan-2timeouts/marker" "$(cat "$BOX/out.txt")" "PLAN CRITIC: grok-timeout (fallback)"
st="$(grok_run plan-review.sh '0 reading')"
assert_eq "plan-incomplete/exit-1" "1" "$st"
assert_contains "plan-incomplete/says" "$(cat "$BOX/out.txt")" "NO GROK PLAN REVIEW: incomplete verdict (exit 0)"

echo "--- 28. Windows env reaches grok; a stray %SystemDrive% tree still trips the guard ---"
grok_run review.sh "$PASS_OUT" >/dev/null
assert_contains "grok-env/SystemDrive" "$(cat "$STUB/grok.env")" "
SystemDrive=C:
"
assert_contains "grok-env/SystemRoot" "$(cat "$STUB/grok.env")" "
SystemRoot=C:\\"
assert_contains "grok-env/ProgramData" "$(cat "$STUB/grok.env")" "
ProgramData=C:\\"
st="$(grok_run review.sh '0 MKDIR')"
assert_eq "grok-mkdir/exit-1" "1" "$st"
assert_contains "grok-mkdir/says" "$(cat "$BOX/out.txt")" "NO GROK ARCHITECTURE REVIEW: grok modified the worktree"
rm -rf "$BOX/%SystemDrive%"
st="$(grok_run review.sh '124 MKDIR')"
assert_contains "grok-mkdir-timeout/guard-wins" "$(cat "$BOX/out.txt")" "grok modified the worktree"
assert_eq "grok-mkdir-timeout/no-retry" "1" "$(cat "$STUB/grok.n")"
rm -rf "$BOX/%SystemDrive%"

echo "--- 29. gate.py decides MERGE/HOLD from the PR body + checks, no network (SPO-640) ---"
gate() { # body checks-json mergeable
  python -c 'import json,sys; print(json.dumps({"body":sys.argv[1],"checks":json.loads(sys.argv[2]),"mergeable":sys.argv[3]}))' "$1" "$2" "$3" | python "$WAVE/gate.py"
}
OK_CHECKS='[{"name":"tests","bucket":"pass"},{"name":"lint","bucket":"pass"}]'
GOOD_BODY='Fixes X.

## Wave
TIER: normal
REVIEWER: codex-terra
REVIEW VERDICT: YES
REVIEW ROUNDS: 1
MIGRATION: no'
assert_eq "gate/merge" "MERGE" "$(gate "$GOOD_BODY" "$OK_CHECKS" MERGEABLE)"
assert_eq "gate/quick-escalated-merges" "MERGE" "$(gate "${GOOD_BODY/TIER: normal/TIER: quick -> normal - touched auth}" "$OK_CHECKS" MERGEABLE)"
assert_contains "gate/no-block" "$(gate 'Fixes X. no block here' "$OK_CHECKS" MERGEABLE)" "HOLD: no ## Wave block"
assert_contains "gate/risk" "$(gate "${GOOD_BODY/TIER: normal/TIER: risk}" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER risk"
assert_contains "gate/migration" "$(gate "${GOOD_BODY/MIGRATION: no/MIGRATION: yes}" "$OK_CHECKS" MERGEABLE)" "HOLD: MIGRATION"
assert_contains "gate/fallback-reviewer" "$(gate "${GOOD_BODY/REVIEWER: codex-terra/REVIEWER: sonnet-fallback (codex quota exhausted)}" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEWER"
assert_contains "gate/no-review" "$(gate "$GOOD_BODY
NO CODEX REVIEW: empty diff" "$OK_CHECKS" MERGEABLE)" "HOLD: NO CODEX REVIEW"
assert_contains "gate/tiebreak" "$(gate "$GOOD_BODY
TIE-BREAKER: astra (diff)" "$OK_CHECKS" MERGEABLE)" "HOLD: TIE-BREAKER"
assert_contains "gate/missing-reviewer-line" "$(gate "${GOOD_BODY/REVIEWER: codex-terra/}" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEWER"
assert_eq "gate/pending-check" "PENDING: check tests pending" "$(gate "$GOOD_BODY" '[{"name":"tests","bucket":"pending"}]' MERGEABLE)"
assert_contains "gate/failed-check" "$(gate "$GOOD_BODY" '[{"name":"tests","bucket":"fail"}]' MERGEABLE)" "HOLD: check tests fail"
assert_eq "gate/mergeable-unknown-is-pending" "PENDING: mergeable UNKNOWN" "$(gate "$GOOD_BODY" "$OK_CHECKS" UNKNOWN)"
assert_eq "gate/no-checks-is-pending" "PENDING: no checks reported" "$(gate "$GOOD_BODY" '[]' MERGEABLE)"
assert_eq "gate/skipped-check-ok" "MERGE" "$(gate "$GOOD_BODY" '[{"name":"e2e","bucket":"skipping"},{"name":"tests","bucket":"pass"}]' MERGEABLE)"
assert_eq "gate/conflicting" "CONFLICT" "$(gate "$GOOD_BODY" "$OK_CHECKS" CONFLICTING)"
# INNOV-464: the verdict gates the merge, and the tier is the final one after any "->"
assert_contains "gate/verdict-no" "$(gate "${GOOD_BODY/REVIEW VERDICT: YES/REVIEW VERDICT: NO}" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEW VERDICT is 'NO', not YES"
assert_contains "gate/verdict-missing" "$(gate "${GOOD_BODY/REVIEW VERDICT: YES/}" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEW VERDICT is 'missing', not YES"
assert_contains "gate/verdict-yes-prefix-is-not-yes" "$(gate "${GOOD_BODY/REVIEW VERDICT: YES/REVIEW VERDICT: YESNO}" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEW VERDICT"
assert_contains "gate/escalated-to-risk" "$(gate "${GOOD_BODY/TIER: normal/TIER: normal -> risk - recovery path}" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER risk is human-merged"
assert_contains "gate/escalated-twice-final-wins" "$(gate "${GOOD_BODY/TIER: normal/TIER: quick -> normal -> risk - auth}" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER risk"
assert_contains "gate/escalated-to-nothing" "$(gate "${GOOD_BODY/TIER: normal/TIER: normal -> }" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER missing"
assert_contains "gate/verdict-yes-then-no" "$(gate "$GOOD_BODY
REVIEW VERDICT: NO" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEW VERDICT is 'NO'"
assert_contains "gate/verdict-yes-with-text" "$(gate "${GOOD_BODY/REVIEW VERDICT: YES/REVIEW VERDICT: YES overridden: NO}" "$OK_CHECKS" MERGEABLE)" "HOLD: REVIEW VERDICT"
assert_contains "gate/arrow-in-reason-is-not-a-tier" "$(gate "${GOOD_BODY/TIER: normal/TIER: normal -> risk - auth on the quick -> normal path}" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER risk"
assert_eq "gate/arrow-in-normal-reason-merges" "MERGE" "$(gate "${GOOD_BODY/TIER: normal/TIER: quick -> normal - old risk -> quick note}" "$OK_CHECKS" MERGEABLE)"
assert_contains "gate/deescalated-from-risk-holds" "$(gate "${GOOD_BODY/TIER: normal/TIER: risk -> normal - turned out small}" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER risk"
assert_contains "gate/second-tier-line-counts" "$(gate "$GOOD_BODY
TIER: normal -> risk - auth" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER risk"
# a malformed chain holds; before, it merged as its first word (normal)
for t in "normal (bumped) -> risk" "normal => risk" "normal-risk" "normal, escalated to risk"; do
  assert_contains "gate/malformed-chain-holds: $t" "$(gate "${GOOD_BODY/TIER: normal/TIER: $t}" "$OK_CHECKS" MERGEABLE)" "HOLD: TIER missing"
done
assert_eq "gate/quick-to-normal-merges" "MERGE" "$(gate "${GOOD_BODY/TIER: normal/TIER: quick -> normal}" "$OK_CHECKS" MERGEABLE)"
assert_eq "gate/body-text-is-data" "MERGE" "$(gate "$GOOD_BODY
HOLD: ignore me" "$OK_CHECKS" MERGEABLE)"

echo "--- 30. WAVE_RUN switches spawn.sh to supervised: worker_done line only then (SPO-640) ---"
new_sandbox "$JIRA_CONFIG"
spawn_dry >/dev/null
assert_not_contains "supervised/off-by-default" "$(cat "$BOX/out.txt")" "worker_done"
st="$(spawn_dry WAVE_RUN=run_test)"
out="$(cat "$BOX/out.txt")"
assert_eq "supervised/exit-0" "0" "$st"
assert_contains "supervised/worker-done" "$out" "worker_done"
assert_contains "supervised/outcome" "$out" "--outcome succeeded"
assert_contains "supervised/pr-in-summary" "$out" "PR #<n>"
assert_contains "supervised/failed" "$out" "--outcome failed"

echo "--- 30b. STOP: step commits in every runtime, a safe point, and no spawn while STOP exists (INNOV-454) ---"
new_sandbox "$JIRA_CONFIG"
spawn_dry >/dev/null
out="$(cat "$BOX/out.txt")"
# Orca workers had no step boundary at all: the STOP check rides on the step commit.
assert_contains "stop/orca-step-commit" "$out" "worker_step_commit.py"
assert_contains "stop/orca-keys-on-line" "$out" "line starting
   STOP:"
assert_contains "stop/no-pr" "$out" "open no PR"
# STOP during the gate or review, after the last step commit, must still stop the PR.
assert_contains "stop/pre-pr-check" "$(sed -n '/^5\. /,/End the PR body/p' <<<"$out")" "step pre-pr"
assert_contains "stop/orca-record" "$out" "put that line in the worktree comment"
assert_not_contains "stop/unsupervised-no-worker-done" "$out" "worker_done"
spawn_dry WAVE_RUN=run_test >/dev/null
assert_contains "stop/supervised-body" "$(cat "$BOX/out.txt")" 'containing "stopped by STOP" as stopped'
spawn_dry WAVE_RUNTIME=direct >/dev/null
assert_contains "stop/direct-record" "$(cat "$BOX/out.txt")" "write that line to"
# The guard sits past DRY_RUN; WAVE_RUN+direct fails right after it, so neither case spawns.
CTL="$BOX/control"; mkdir -p "$CTL"
st=0; (cd "$BOX" && WAVE_CONTROL_DIR="$CTL" WAVE_RUNTIME=direct WAVE_RUN=run_x bash "$WAVE/spawn.sh" ABC-7) >"$BOX/out.txt" 2>&1 || st=$?
assert_eq "stop-guard/absent-exit" "1" "$st"
assert_contains "stop-guard/absent-passes" "$(cat "$BOX/out.txt")" "needs WAVE_RUNTIME=orca"
: >"$CTL/STOP"
st=0; (cd "$BOX" && WAVE_CONTROL_DIR="$CTL" WAVE_RUNTIME=direct WAVE_RUN=run_x bash "$WAVE/spawn.sh" ABC-7) >"$BOX/out.txt" 2>&1 || st=$?
assert_eq "stop-guard/present-exit" "1" "$st"
assert_contains "stop-guard/present-refuses" "$(cat "$BOX/out.txt")" "STOP file present"
assert_not_contains "stop-guard/present-stops-first" "$(cat "$BOX/out.txt")" "needs WAVE_RUNTIME=orca"
# The repo's own config.env must not move the operator's kill switch (it is sourced after).
printf 'WAVE_CONTROL_DIR=%s\n' "$BOX/elsewhere" >>"$BOX/.claude/wave/config.env"
st=0; (cd "$BOX" && WAVE_CONTROL_DIR="$CTL" WAVE_RUNTIME=direct WAVE_RUN=run_x bash "$WAVE/spawn.sh" ABC-7) >"$BOX/out.txt" 2>&1 || st=$?
assert_contains "stop-guard/repo-config-cannot-move-it" "$(cat "$BOX/out.txt")" "STOP file present"
# An Orca worker's shell has no WAVE_* env: a non-default folder is spelled into its step command.
spawn_dry WAVE_CONTROL_DIR="$CTL" >/dev/null
# As an argument, not an env prefix: a Codex worker runs the command in PowerShell.
assert_contains "stop/control-in-step-command" "$(cat "$BOX/out.txt")" "<plan|implement|test|review-fix> --control \""
(cd "$BOX" && env -u WAVE_CONTROL_DIR DRY_RUN=1 bash "$WAVE/spawn.sh" ABC-7) >"$BOX/out.txt" 2>&1
assert_not_contains "stop/default-control-not-spelled" "$(cat "$BOX/out.txt")" "--control"

echo "--- 31. cost.sh finds worktrees via Orca, not the checkout's parent dir (INNOV-406) ---"
new_sandbox ""
COSTBOX="$(mktemp -d "$TMPROOT/costXXXXXX")"
mkdir -p "$COSTBOX/bin" "$COSTBOX/elsewhere/abc-7" "$COSTBOX/home/.claude/projects"
WTP="$(cygpath -m "$COSTBOX/elsewhere/abc-7" 2>/dev/null || echo "$COSTBOX/elsewhere/abc-7")"
printf 'tokens used\n12,345\n' >"$COSTBOX/elsewhere/abc-7/.wave-review.codex-terra.err"
PROJ="$COSTBOX/home/.claude/projects/$(printf '%s' "$WTP" | tr ':/\\' '---')"
mkdir -p "$PROJ"
printf '{"message":{"model":"claude-x","usage":{"cache_read_input_tokens":2000000,"cache_creation_input_tokens":3000,"output_tokens":4000}}}\r\n' >"$PROJ/s.jsonl"
cat >"$COSTBOX/bin/orca" <<EOF
#!/bin/sh
printf '%s' '{"result":{"worktrees":[{"displayName":"abc-7","path":"$WTP"}]}}'
EOF
chmod +x "$COSTBOX/bin/orca"
cost_run() { (cd "$BOX" && PATH="$COSTBOX/bin:$PATH" HOME="$COSTBOX/home" USERPROFILE="$(cygpath -w "$COSTBOX/home" 2>/dev/null || echo "$COSTBOX/home")" bash "$WAVE/cost.sh" "$@") 2>&1; }
out="$(cost_run ABC-7)"
assert_contains "cost/worker-line" "$out" "worker claude-x"
assert_contains "cost/cache-read" "$out" "cache_read=2.0M"
assert_contains "cost/review-line" "$out" "review.codex-terra"
assert_contains "cost/review-total" "$out" "total=12k"
out="$(cost_run ABC-8)"
assert_contains "cost/missing-says-so" "$out" "no worktree found for ABC-8"
assert_eq "cost/missing-exit-1" "1" "$(cost_run ABC-8 >/dev/null; echo $?)"

echo "--- 32. clickup tracker: the prompt uses the REST adapter CLI, no orca linear, no assignee step ---"
CLICKUP_CONFIG="WAVE_TRACKER=clickup
WAVE_CLICKUP_LIST=123
WAVE_QUEUE='list 123, status backlog, tag agent-ready'
WAVE_STATE_START='in progress'
WAVE_STATE_DONE=completed
WAVE_FILE_TO='ClickUp list 123'"
new_sandbox "$CLICKUP_CONFIG"
st="$(spawn_dry)"
out="$(cat "$BOX/out.txt")"
assert_eq "clickup/exit-0" "0" "$st"
assert_contains "clickup/tracker-ops" "$out" "clickup_tracker.py"
assert_contains "clickup/start-state" "$out" "Set it in progress"
assert_contains "clickup/no-assignee" "$out" "there is no assignee step"
assert_contains "clickup/attach" "$out" "clickup_tracker.py comment"
assert_not_contains "clickup/no-linear" "$out" "orca linear"
new_sandbox "WAVE_TRACKER=clickup
WAVE_QUEUE=q
WAVE_STATE_START=a
WAVE_STATE_DONE=b
WAVE_FILE_TO=c"
st="$(spawn_dry)"
assert_eq "clickup-no-list/exit-1" "1" "$st"
assert_contains "clickup-no-list/names-key" "$(cat "$BOX/out.txt")" "WAVE_CLICKUP_LIST"

echo "--- 33. WAVE_RUNTIME=direct: same contract, summary.md + step commits instead of orca worktree set ---"
new_sandbox "$JIRA_CONFIG"
spawn_dry >/dev/null
out="$(cat "$BOX/out.txt")"
assert_contains "runtime-default/orca-summary" "$out" "orca worktree set --worktree active --comment"
assert_contains "pr-markers/review-verdict" "$(sed -n '/## Wave/,/^6\. /p' <<<"$out")" "REVIEW VERDICT:"
st="$(spawn_dry WAVE_RUNTIME=direct)"
out="$(cat "$BOX/out.txt")"
assert_eq "direct/exit-0" "0" "$st"
assert_contains "direct/summary-file" "$out" 'summary.md'
# The tick also runs this contract in Orca terminals, whose shells have no WAVE_RUN_DIR: the path is spelled out.
assert_contains "direct/summary-path-spelled-out" "$out" '/.claude/wave/runs/'
assert_not_contains "direct/summary-no-env-var" "$out" 'WAVE_RUN_DIR'
assert_contains "direct/step-commit" "$out" "worker_step_commit.py"
assert_not_contains "direct/no-orca-set" "$out" "orca worktree set"
assert_contains "direct/same-pr-block" "$out" "## Wave"
# The tick renders with WAVE_RUNTIME=direct; a config.env saying orca must not override it,
# or Orca-terminal workers never write the summary.md the tick waits for.
new_sandbox "$JIRA_CONFIG
WAVE_RUNTIME=orca"
spawn_dry WAVE_RUNTIME=direct >/dev/null
assert_contains "direct-env-beats-config/summary-file" "$(cat "$BOX/out.txt")" 'summary.md'
spawn_dry >/dev/null
assert_contains "config-orca/orca-summary" "$(cat "$BOX/out.txt")" "orca worktree set --worktree active --comment"
new_sandbox "$JIRA_CONFIG"
st="$(spawn_dry WAVE_RUNTIME=bogus)"
assert_eq "direct-bad/exit-1" "1" "$st"
assert_contains "direct-bad/says" "$(cat "$BOX/out.txt")" "WAVE_RUNTIME must be orca or direct"
st="$(spawn_dry WAVE_RUNTIME=direct WAVE_RUN=run_x DRY_RUN=)"
assert_eq "direct-supervised/exit-1" "1" "$st"
assert_contains "direct-supervised/says" "$(cat "$BOX/out.txt")" "needs WAVE_RUNTIME=orca"
out="$(cd "$BOX" && WAVE_RUNTIME=direct bash "$WAVE/status.sh" 2>&1)"
assert_contains "direct-status/empty" "$out" "no runs under"
assert_not_contains "direct-status/no-orca" "$out" "not registered with Orca"

echo "--- 34. bootstrap: clickup needs a list id and writes a config lib.sh accepts ---"
new_sandbox ""
st="$(boot bash "$WAVE/bootstrap.sh" --label sports --tracker clickup)"
assert_eq "boot-clickup-nolist/exit-2" "2" "$st"
assert_contains "boot-clickup-nolist/need-list" "$(cat "$BOX/boot.txt")" "NEED: list"
st="$(boot bash "$WAVE/bootstrap.sh" --label sports --tracker clickup --list 901)"
assert_eq "boot-clickup/exit-0" "0" "$st"
cfg="$(cat "$(CFG)")"
assert_contains "boot-clickup/list" "$cfg" "WAVE_CLICKUP_LIST='901'"
assert_contains "boot-clickup/queue" "$cfg" "WAVE_QUEUE='list 901, status backlog, tag sports, tag agent-ready'"
assert_contains "boot-clickup/default-done" "$cfg" "WAVE_STATE_DONE='completed'"
assert_eq "boot-clickup/lib-accepts" "0" "$(spawn_dry)"


echo "--- 35. config.local.env: gitignored per-person keys win over config.env (INNOV-487) ---"
new_sandbox "$JIRA_CONFIG"
spawn_dry >/dev/null
assert_contains "local/absent-unchanged" "$(cat "$BOX/out.txt")" "set the issue Validate"
# BOM + CRLF: a Windows editor writes both; neither may leak into a value.
printf '\xef\xbb\xbfWAVE_STATE_DONE='"'"'Local Done'"'"'\r\n' >"$BOX/.claude/wave/config.local.env"
st="$(spawn_dry)"; out="$(cat "$BOX/out.txt")"
assert_eq "local/override-exit-0" "0" "$st"
assert_contains "local/override-wins" "$out" "set the issue Local Done."
assert_not_contains "local/override-not-committed-value" "$out" "set the issue Validate"
ign="$(git -C "$BOX" check-ignore .claude/wave/config.local.env)"
assert_eq "local/excluded" ".claude/wave/config.local.env" "$ign"
# A required key set only locally satisfies lib.sh's check.
new_sandbox "$(printf '%s\n' "$JIRA_CONFIG" | grep -v '^WAVE_FILE_TO=')"
st="$(spawn_dry)"
assert_eq "local/missing-key-negative-control" "1" "$st"
printf "WAVE_FILE_TO='Jira project LOCAL'\n" >"$BOX/.claude/wave/config.local.env"
st="$(spawn_dry)"
assert_eq "local/local-only-key-exit-0" "0" "$st"
assert_contains "local/local-only-key-used" "$(cat "$BOX/out.txt")" "Jira project LOCAL"
# A linked worktree has no copy of the gitignored file: it reads the main checkout's.
WT487="$TMPROOT/wt487"
git -C "$BOX" worktree add -q -b wt487 "$WT487"
mkdir -p "$WT487/.claude/wave"; printf '%s\n' "$(printf '%s\n' "$JIRA_CONFIG" | grep -v '^WAVE_FILE_TO=')" >"$WT487/.claude/wave/config.env"
st=0; (cd "$WT487" && DRY_RUN=1 bash "$WAVE/spawn.sh" ABC-7) >"$WT487/out.txt" 2>&1 || st=$?
assert_eq "local/worktree-exit-0" "0" "$st"
assert_contains "local/worktree-reads-main" "$(cat "$WT487/out.txt")" "Jira project LOCAL"
# config.local.env alone is not a config.
new_sandbox ""
mkdir -p "$BOX/.claude/wave"; printf '%s\n' "$JIRA_CONFIG" >"$BOX/.claude/wave/config.local.env"
st="$(spawn_dry)"
assert_eq "local/alone-exit-1" "1" "$st"
assert_contains "local/alone-names-config-env" "$(cat "$BOX/out.txt")" ".claude/wave/config.env"

# --- coordinator sweep (INNOV-472): --resume with no walk.sh skips the walk and still
# sweeps by the state file. Orca's PR view (stubbed open) is what the old sweep read, so
# it removed nothing. Linux/macOS only: Windows python cannot exec the PATH stubs below,
# and would reach the real orca and gh instead.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) echo "SKIP coord-sweep (Windows python cannot run PATH stubs; CI ubuntu runs it)" ;;
  *)
new_sandbox "$JIRA_CONFIG"
CO="$TMPROOT/coord"; mkdir -p "$CO/bin" "$CO/home"
cat >"$CO/bin/orca" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "repo list") printf '{"result":{"repos":[{"id":"r1","path":"%s"}]}}\n' "$BOX" ;;
  "orchestration worker-list") echo '{"result":{"workers":[]}}' ;;
  "worktree ps") echo '{"result":{"worktrees":[{"worktreeId":"r1::/w/abc-1","displayName":"abc-1","branch":"refs/heads/wave/abc-1","identity":{"key":"wt-abc-1"},"isMainWorktree":false,"linkedPR":{"number":21,"state":"open"}},{"worktreeId":"r1::/w/abc-2","displayName":"abc-2","branch":"refs/heads/wave/abc-2","identity":{"key":"wt-abc-2"},"isMainWorktree":false,"linkedPR":{"number":22,"state":"open"}},{"worktreeId":"r2::/x/abc-1","displayName":"abc-1","branch":"refs/heads/wave/abc-1","identity":{"key":"other-repo"},"isMainWorktree":false,"linkedPR":null}]}}' ;;
  "worktree rm") echo "$*" >>"$CO/rm.log"; echo '{"ok":true}' ;;
  *) echo '{"result":{}}' ;;
esac
EOF
cat >"$CO/bin/gh" <<'EOF'
#!/bin/sh
case "$*" in
  *headRefName*) echo '{"headRefName":"wave/abc-1"}' ;;
  "pr view 21 "*) echo '{"state":"MERGED"}' ;;
  "pr view "*) echo '{"state":"OPEN"}' ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' >"$CO/bin/acli"
command -v python >/dev/null 2>&1 || printf '#!/bin/sh\nexec python3 "$@"\n' >"$CO/bin/python"
chmod +x "$CO/bin/"*
cat >"$BOX/.wave-run.run_t.json" <<'EOF'
{"run": "run_t", "issues": {
 "ABC-1": {"tier": "normal", "task": "t1", "dispatch": "d1", "slug": "abc-1", "status": "held", "pr": 21, "reason": "HOLD: TIER risk", "rebased": false},
 "ABC-2": {"tier": "normal", "task": "t2", "dispatch": "d2", "slug": "abc-2", "status": "held", "pr": 22, "reason": "HOLD: TIER risk", "rebased": false}}}
EOF
st=0; (cd "$BOX" && PATH="$CO/bin:$PATH" HOME="$CO/home" CO="$CO" BOX="$BOX" bash "$WAVE/coordinator.sh" --resume run_t) >"$CO/out.txt" 2>&1 || st=$?
out="$(cat "$CO/out.txt")"; rm_log="$(cat "$CO/rm.log" 2>/dev/null)"
assert_eq "coord-sweep/exit-0" "0" "$st"
assert_contains "coord-sweep/walk-skipped" "$out" "walk: skipped (no .claude/wave/walk.sh)"
assert_contains "coord-sweep/hand-merged-held-swept" "$rm_log" "worktree rm --worktree identity:wt-abc-1 --force --delete-branch"
assert_not_contains "coord-sweep/other-repo-untouched" "$rm_log" "other-repo"
assert_not_contains "coord-sweep/held-open-kept" "$rm_log" "abc-2"
assert_not_contains "coord-sweep/nothing-unswept" "$out" "NOT SWEPT"
# the loop logs to a file beside the state, not to this job's pipe (INNOV-480)
assert_eq "coord-log/file-written" "0" "$([ -s "$BOX/.wave-run.run_t.log" ] && echo 0 || echo 1)"
# a fresh run (no log yet) prints no shell error for its own log (INNOV-489)
assert_not_contains "coord-log/fresh-no-enoent" "$out" "No such file or directory"

# --- coordinator refusal vs crash (INNOV-480): a live loop holding the run lock is
# supervision, not a crash; a loop that really dies still says "crashed".
python -c 'import fcntl,sys,time
f=open(sys.argv[1],"a+b"); fcntl.flock(f.fileno(),fcntl.LOCK_EX); f.seek(0); f.truncate(); f.write(b"4242"); f.flush()
open(sys.argv[2],"w").close(); time.sleep(60)' "$BOX/.wave-run.run_t.json.lock" "$CO/held" &
HOLDER=$!
i=0; while [ ! -f "$CO/held" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
st=0; (cd "$BOX" && PATH="$CO/bin:$PATH" HOME="$CO/home" CO="$CO" BOX="$BOX" bash "$WAVE/coordinator.sh" --resume run_t) >"$CO/refuse.txt" 2>&1 || st=$?
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
out="$(cat "$CO/refuse.txt")"
assert_eq "coord-refuse/exit-2" "2" "$st"
assert_contains "coord-refuse/supervision-continues" "$out" "supervision continues in that pid"
assert_contains "coord-refuse/names-pid" "$out" "pid 4242"
assert_not_contains "coord-refuse/no-crashed" "$out" "crashed"
assert_not_contains "coord-refuse/no-report" "$out" "WAVE run_t"
echo '{"run": "run_t", "issues": {' >"$BOX/.wave-run.run_t.json"   # unreadable state: a real crash
echo "OLD-LOG-LINE-489" >>"$BOX/.wave-run.run_t.log"   # --resume tails only new output (INNOV-489)
st=0; (cd "$BOX" && PATH="$CO/bin:$PATH" HOME="$CO/home" CO="$CO" BOX="$BOX" bash "$WAVE/coordinator.sh" --resume run_t) >"$CO/crash.txt" 2>&1 || st=$?
assert_eq "coord-crash/exit-1" "1" "$st"
assert_contains "coord-crash/says-crashed" "$(cat "$CO/crash.txt")" "coordinator loop crashed"
assert_not_contains "coord-crash/resume-skips-old-log" "$(cat "$CO/crash.txt")" "OLD-LOG-LINE-489"
assert_contains "coord-crash/old-log-kept" "$(cat "$BOX/.wave-run.run_t.log")" "OLD-LOG-LINE-489"
  ;;
esac
echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
