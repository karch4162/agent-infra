#!/usr/bin/env bash
# lib/vault.sh — the ONE way a bundled script finds its vault (INNOV-516).
#
# resolve_vault sets $VAULT. The order is brain.mjs's own (resolveVault in
# core/vaults.mjs, asked through lib/vault.mjs): the binding of the project the
# script is run from, then $BRAIN_ROOT, then $CLAUDE_PROJECT_DIR, then the cwd. A
# machine-wide BRAIN_ROOT is therefore only the default for unbound projects; it
# stands in a bound one when it is a checkout of the bound vault (a session
# worktree). When the binding overrides it, `VAULT: binding ... overrides ...` goes
# to stderr, and BRAIN_ROOT / REPOS_DIR are exported so children agree and stay quiet.
#
# A binding that does not resolve NEVER falls back to $BRAIN_ROOT: that is the
# wrong-vault write this prevents. The script ends with "<verdict> - <reason>", in
# its own first-line contract: on stderr with exit 1, or on stdout with exit 0 for a
# script that must not fail its caller.
#
# Usage: resolve_vault "<VERDICT: WORD>" [exit-code]
# Sourced, never executed: defines a function and nothing else.
resolve_vault() {
  local bound
  if ! command -v node >/dev/null 2>&1; then
    bound="node is not on PATH, so the project's vault binding cannot be read"
  elif bound="$(node "${BASH_SOURCE[0]%/*}/vault.mjs")"; then
    bound="${bound//$'\r'/}"
    if [[ -n "$bound" ]]; then
      export BRAIN_ROOT="${bound%%$'\n'*}"
      # $() strips the trailing newline, so no second line means no repos dir.
      [[ "$bound" == *$'\n'* ]] && export REPOS_DIR="${bound#*$'\n'}"
    fi
    VAULT="${BRAIN_ROOT:-${CLAUDE_PROJECT_DIR:-$PWD}}"
    return 0
  fi
  if [[ "${2:-1}" == 0 ]]; then echo "$1 - $bound"; exit 0; fi
  echo "$1 - $bound" >&2
  exit "${2:-1}"
}
