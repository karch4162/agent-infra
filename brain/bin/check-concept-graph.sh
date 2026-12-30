#!/usr/bin/env bash
# check-concept-graph.sh — surface TOTAL wiki concept-graph staleness (INNOV-286).
#
# /brain:save step 5c gates the wiki concept-graph refresh on notes changed THIS
# session (changed-wiki-notes.sh). Staleness accumulated across prior sessions is
# invisible to that gate: a recorded incident had 2 session-changed notes while
# the concept graph was 517 documents behind — and the step reported green. Same
# false-green class as INNOV-279. This script measures the TOTAL: every wiki note
# added/modified/deleted since the graph was last built, whichever session did it.
#
# "Last built" is approximated as the last commit that touched the vault's own
# graphify-out/graph.json — an uncommitted rebuild can therefore over-report
# until step 6 commits it, which WARN polarity makes harmless. The changed-note
# set is computed by changed-wiki-notes.sh --since <that commit> (uncommitted +
# committed-since, added/modified) plus its --deleted stream, counted 1:1: a deleted
# note leaves a phantom node (INNOV-292). It is NEVER computed from graphify-out
# manifest.json — INNOV-271 documents that list over-reporting hundreds of notes
# when ten changed.
#
# WARN polarity: exit 1 makes the staleness VISIBLE, it never blocks anything.
# /brain:save step 5c answers STALE by running the refresh; a decline needs a
# stated reason (INNOV-300). The STALE line also carries M, the count at the last
# save (the last commit touching logs/), so a skip that became routine shows its
# compounding: "N behind, was M at last save".
#
# The VAULT is resolved from $BRAIN_ROOT (this plugin's neutral contract var),
# falling back to $CLAUDE_PROJECT_DIR then the current dir — the script lives in
# the plugin, NOT inside the vault, so it cannot derive the vault from its own
# location.
#
# Usage:
#   BRAIN_ROOT=<vault> bash check-concept-graph.sh                       # threshold 25
#   BRAIN_ROOT=<vault> CONCEPT_GRAPH_THRESHOLD=5 bash check-concept-graph.sh
#
#   CONCEPT_GRAPH_THRESHOLD — WARN when the count EXCEEDS this, default 25.
#                             Must be a non-negative integer; anything else is
#                             ignored (with a stderr note) and 25 is used, so a
#                             typo'd threshold cannot silently disable the gate.
#
# Contract (the /brain:save and /brain:doctor skills and the tests depend on it):
#   exit 0  => first line "CONCEPT-GRAPH: OK"      (stdout) — at/under threshold,
#           or first line "CONCEPT-GRAPH: SKIPPED" (stdout) — not measurable:
#              no graphify-out/graph.json, not a git repo, or graph.json exists
#              but has never been committed (no last-built point to diff from —
#              said outright rather than guessed at).
#   exit 1  => first line "CONCEPT-GRAPH: STALE - N document(s) behind, was M
#              at last save" (stderr; "no prior save" when logs/ was never committed).
#              WARN only: the caller relays the line; nothing is blocked.
# Both OK and STALE carry the count and the threshold, so the trend is visible
# before it becomes a violation (same stance as check-hot-budget.sh).
# Both also carry a second line, "  semantic cache: ...", on the same stream as the
# verdict (INNOV-471): the cache path and coverage, or MISSING. Exit codes ignore it.
set -uo pipefail

# shellcheck source=lib/vault.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/vault.sh"
resolve_vault "CONCEPT-GRAPH: SKIPPED" 0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEFAULT_THRESHOLD=25
THRESHOLD="${CONCEPT_GRAPH_THRESHOLD:-$DEFAULT_THRESHOLD}"
if ! [[ "$THRESHOLD" =~ ^[0-9]+$ ]]; then
  echo "  note: CONCEPT_GRAPH_THRESHOLD='$THRESHOLD' is not a non-negative integer; using $DEFAULT_THRESHOLD." >&2
  THRESHOLD=$DEFAULT_THRESHOLD
fi

# --- 0. not measurable => SKIPPED, exit 0 (a guard, not a precondition) ------
if [[ ! -f "$VAULT/graphify-out/graph.json" ]]; then
  echo "CONCEPT-GRAPH: SKIPPED - no graphify-out/graph.json under '$VAULT' (no wiki graph built yet), staleness not measurable"
  exit 0
fi

if ! git -C "$VAULT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "CONCEPT-GRAPH: SKIPPED - '$VAULT' is not a git repo, staleness not measurable"
  exit 0
fi

# The pathspec is resolved relative to the -C cwd, so no --show-prefix juggling
# here — that only matters for git's OUTPUT paths (changed-wiki-notes.sh's job).
LAST="$(git -C "$VAULT" log -1 --format=%H -- graphify-out/graph.json 2>/dev/null | tr -d ' \r')"
if [[ -z "$LAST" ]]; then
  echo "CONCEPT-GRAPH: SKIPPED - graphify-out/graph.json exists but has never been committed; last-built point unknown, staleness not measurable"
  exit 0
fi

# --- 1. measure: wiki notes added/modified/deleted since the graph's last commit
# A broken measurement must land on SKIPPED, never on "OK - 0" — that would be
# this ticket's false green wearing a different hat (a stale install really has
# shipped without sibling scripts before; see doctor check 7).
if [[ ! -f "$SCRIPT_DIR/changed-wiki-notes.sh" ]]; then
  echo "CONCEPT-GRAPH: SKIPPED - changed-wiki-notes.sh not found beside this script ($SCRIPT_DIR), staleness not measurable"
  exit 0
fi
STALE_LIST="$(BRAIN_ROOT="$VAULT" bash "$SCRIPT_DIR/changed-wiki-notes.sh" --since "$LAST" 2>/dev/null)"
CWN_STATUS=$?
if [[ "$CWN_STATUS" -ne 0 ]]; then
  echo "CONCEPT-GRAPH: SKIPPED - changed-wiki-notes.sh failed (exit $CWN_STATUS), staleness not measurable"
  exit 0
fi
DELETED_LIST="$(BRAIN_ROOT="$VAULT" bash "$SCRIPT_DIR/changed-wiki-notes.sh" --since "$LAST" --deleted 2>/dev/null)"
CWN_STATUS=$?
if [[ "$CWN_STATUS" -ne 0 ]]; then
  echo "CONCEPT-GRAPH: SKIPPED - changed-wiki-notes.sh --deleted failed (exit $CWN_STATUS), staleness not measurable"
  exit 0
fi
# The streams are disjoint by construction, so summing them never double-counts.
N="$(printf '%s\n%s\n' "$STALE_LIST" "$DELETED_LIST" | grep -c . | tr -d ' \r')"
D="$(printf '%s\n' "$DELETED_LIST" | grep -c . | tr -d ' \r')"

# --- 2. semantic cache readout (INNOV-471) ----------------------------------
# graphify runs on wiki/, so its per-note extraction cache sits at
# wiki/graphify-out/cache/semantic/ (the vault-root graphify-out/cache/ is
# near-empty by design). Savers who looked in the wrong place read the cache as
# empty and skipped 5c, or a full build looked like a full re-extract. This line
# names the path and what a build would cost. Exact coverage needs graphify's
# own hash (check_semantic_cache); when that cannot run it says "not measured",
# never a low number. The fallback list is the base checkout's interpreter pin,
# then the graphify launcher's, then python3.
cache_readout() {
  local rel="wiki/graphify-out/cache/semantic" dir notes entries py cand cov
  dir="$VAULT/$rel"
  notes="$(find "$VAULT/wiki" \( -name graphify-out -o -name '.*' ! -name . \) -prune -o -type f -name '*.md' -print 2>/dev/null \
    | grep -Ev '(^|/)(index|hot|log)\.md$' | grep -c . | tr -d ' \r')"
  if [[ ! -d "$dir" ]]; then
    echo "  semantic cache: MISSING - $rel not found; a 5c build here re-extracts all $notes note(s). Never delete wiki/graphify-out/: it holds this cache."
    return
  fi
  entries="$(find "$dir/" -type f -name '*.json' 2>/dev/null | grep -c . | tr -d ' \r')"
  py=""
  for cand in "$(cat "$VAULT/graphify-out/.graphify_python" 2>/dev/null)" \
      "$(sed -n '1s/^#!//p; s/^exec \([^ ]*\) -m graphify.*/\1/p' "$(command -v graphify 2>/dev/null || echo /dev/null)" 2>/dev/null | tr -d '\r' | tail -1)" \
      python3; do
    [[ -n "$cand" ]] && "$cand" -c 'import graphify.cache' >/dev/null 2>&1 && { py="$cand"; break; }
  done
  cov=""
  if [[ -n "$py" ]]; then
    # Same call graphify's skill makes in 5c (root=wiki, prompt_file=extraction-spec.md).
    # Cache keys carry the prompt's fingerprint and graphify ships different specs per
    # host (claude and codex differ), so only the running host's spec gives a true
    # count: $GRAPHIFY_EXTRACTION_SPEC when set, else Claude Code's installed skill.
    cov="$(cd "$VAULT" && "$py" -c '
import sys, warnings
from pathlib import Path
warnings.simplefilter("ignore")
import os
from graphify.cache import check_semantic_cache
spec = os.environ.get("GRAPHIFY_EXTRACTION_SPEC") or (
    str(Path.home() / ".claude/skills/graphify/references/extraction-spec.md") if os.environ.get("CLAUDECODE") == "1" else "")
if not spec:
    print("extraction prompt unknown outside Claude Code; set GRAPHIFY_EXTRACTION_SPEC"); sys.exit(0)
if not Path(spec).is_file():
    print(f"{spec} not found"); sys.exit(0)
wiki = Path("wiki").resolve()
files = [str(p) for p in wiki.rglob("*.md")
         if not any(part == "graphify-out" or part.startswith(".") for part in p.relative_to(wiki).parts)
         and p.name not in ("index.md", "hot.md", "log.md")]
unc = check_semantic_cache(files, root=Path("wiki"), prompt_file=spec)[3]
print(f"OK {len(files) - len(unc)} {len(files)}")
' 2>/dev/null | tr -d '\r' | tail -1)"
  fi
  if [[ "$cov" =~ ^OK\ ([0-9]+)\ ([0-9]+)$ ]]; then
    echo "  semantic cache: $rel - ${BASH_REMATCH[1]}/${BASH_REMATCH[2]} note(s) cached, $((BASH_REMATCH[2] - BASH_REMATCH[1])) to extract on a full build ($entries entries)"
  else
    echo "  semantic cache: $rel - $entries entries for $notes note(s); coverage not measured (${cov:-no python with graphify importable})"
  fi
}

# --- 3. verdict — the count is printed on BOTH paths ------------------------
if [[ "$N" -le "$THRESHOLD" ]]; then
  echo "CONCEPT-GRAPH: OK - $N document(s) behind the wiki graph's last commit (threshold $THRESHOLD)"
  cache_readout
  exit 0
fi

# M: the same count as of the last save — the last commit touching logs/, which
# every /brain:save makes. A graph committed at or after that save means the
# clock was reset since, so M is 0. Committed history only: one diff, adds,
# modifies, renames (new path) and deletions each one entry, as N counts them.
# The `-- wiki` pathspec resolves from the vault dir, so it already scopes the
# diff to this vault's wiki/ even when the vault is a repo subdirectory.
SAVE="$(git -C "$VAULT" log -1 --format=%H -- logs 2>/dev/null | tr -d '[:space:]')"
if [[ -z "$SAVE" ]]; then
  WAS="no prior save"
elif git -C "$VAULT" merge-base --is-ancestor "$SAVE" "$LAST" 2>/dev/null; then
  WAS="was 0 at last save"
else
  # Meta notes are not staleness (INNOV-408), the same set changed-wiki-notes.sh drops.
  M="$(git -C "$VAULT" -c core.quotepath=false diff --name-only -M "$LAST" "$SAVE" -- wiki 2>/dev/null \
    | grep -Ev '(^|/)(index|hot|log)\.md$' | grep -c '\.md$' | tr -d '[:space:]')"
  WAS="was ${M:-0} at last save"
fi

{
  echo "CONCEPT-GRAPH: STALE - $N document(s) behind, $WAS (threshold $THRESHOLD); wiki graph last committed at ${LAST:0:12}"
  cache_readout
  echo "  $N wiki note(s) were added/modified/deleted since the concept graph was last built,"
  echo "  across ALL sessions — the session-changed list alone cannot see this."
  echo "  /brain:save runs the refresh on this verdict; declining needs a stated reason,"
  echo "  recorded with this line."
  if [[ "$D" -gt 0 ]] && ! grep -Eq '"source_file": *"([^"]*/)?(log|hot|index)\.md"' "$VAULT/graphify-out/graph.json"; then
    # INNOV-504: prune-deleted-notes.mjs drops the deleted notes from the
    # committed graph first, so the narrowed --update passes the shrink guard and
    # extracts only the changed notes, whatever this machine's cache holds.
    echo "  $D of them are deleted notes: step 5c prunes their nodes from the committed"
    echo "  graph (prune-deleted-notes.mjs), then runs the narrowed wiki --update."
    echo "  Cost: $((N - D)) changed note(s) to extract; deleted notes are pruned, not"
    echo "  extracted, and no full build is needed. Remedy: run /brain:save step 5c,"
    echo "  then commit graphify-out/, and re-run:"
  elif [[ "$D" -gt 0 ]]; then
    # INNOV-351, measured on graphify 0.8.46: --update prunes the deleted notes'
    # nodes in memory, then the #479 shrink guard refuses to write the smaller
    # graph.json, and the update has already saved a manifest without them, so a
    # re-run reports nothing to update. The phantom nodes survive for good.
    # Re-measured on 0.9.79 (INNOV-393): same outcome, the update's to_json
    # refuses 4 < 7 nodes and the next detect_incremental lists no deletions.
    # Pruning (INNOV-504) does not apply while meta-note nodes need the
    # INNOV-408 migration, which is a full build anyway.
    echo "  $D of them are deleted notes. An incremental wiki --update cannot drop their"
    echo "  nodes: graphify's shrink guard (#479) refuses the smaller graph, and the update"
    echo "  has already forgotten the deletions. Remedy: rm graphify-out/graph.json, then"
    echo "  run /brain:save step 5c's full build (skill, wiki, no --update; git keeps the"
    echo "  old graph), then commit graphify-out/, and re-run:"
  else
    echo "  Remedy: run /brain:save step 5c's graphify refresh (skill, wiki --update),"
    echo "  then commit graphify-out/, and re-run:"
  fi
  echo "    BRAIN_ROOT=\"$VAULT\" bash check-concept-graph.sh"
} >&2
exit 1
