#!/usr/bin/env bash
# agent-docs.sh — list a covered repo's agent guidance files for /brain:save
# step 5b (INNOV-433).
#
# Teams keep agent guidance in nested CLAUDE.md / AGENTS.md files and in
# .claude/skills/**/SKILL.md (the Android repos do, per module). Step 5b only
# read docs/, README and top-level design docs, so the wiki never linked to
# them. These files are canonical by nature: 5b writes a LINK note for each,
# never a copy of its values.
#
# Prints one repo-relative path per line, sorted:
#   - CLAUDE.md / AGENTS.md below the repo root (the root ones are already
#     5b's "top-level docs"; a subPath subfolder's own ones DO count)
#   - SKILL.md anywhere under a .claude/skills/ directory, at any depth
# Tracked files only (git ls-files), so node_modules and build output never
# count. Read-only. None found: empty output, exit 0.
#
# Usage: bash agent-docs.sh <repo-checkout>
# Exit:  0 listed (possibly nothing), 2 usage or not a git checkout.
set -uo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: agent-docs.sh <repo-checkout>" >&2
  exit 2
fi
REPO="$1"
if ! git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "agent-docs.sh: not a git checkout: $REPO" >&2
  exit 2
fi

# Listed from <repo-checkout> itself, not the git toplevel: a repos.json row
# with a subPath (INNOV-451) passes CHECKOUT/SUBPATH and gets only that
# subtree, relative to it. -z keeps paths verbatim (no C-quoting).
# A subfolder's own CLAUDE.md / AGENTS.md is nested in the real repo, so it
# counts; only the git toplevel's root files are 5b's existing top-level docs.
AGENT_MD='/(CLAUDE|AGENTS)\.md$'
[[ -n "$(git -C "$REPO" rev-parse --show-prefix)" ]] && AGENT_MD='(^|/)(CLAUDE|AGENTS)\.md$'
git -C "$REPO" ls-files -z \
  | tr '\0' '\n' \
  | grep -E '(^|/)\.claude/skills/(.*/)?SKILL\.md$|'"$AGENT_MD" \
  | while IFS= read -r f; do
      # ls-files reads the index: drop a file deleted but not yet committed,
      # or 5b would link-note a source that no longer exists.
      [[ -f "$REPO/$f" ]] && printf '%s\n' "$f"
    done \
  | LC_ALL=C sort -u
exit 0
