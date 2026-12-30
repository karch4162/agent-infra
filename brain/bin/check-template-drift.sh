#!/usr/bin/env bash
# check-template-drift.sh — does the vault's CLAUDE.md carry the template's
# current graph guidance? (INNOV-483, /brain:doctor check 16)
#
# WHY THIS EXISTS. /brain:init copies templates/CLAUDE.brain.md into a NEW vault
# only. Graph-guidance changes made after that (INNOV-427: layouts are indexed;
# INNOV-452: an INFERRED edge is a lead) never reached existing vaults, because
# init's merge offer was keyed to one ticket's sections at a time. This compares
# the template's graph-guidance sections with the vault, passage by passage, so
# the next wording change is caught without a new per-ticket check.
#
# What is compared: every paragraph, blockquote and top-level list item under
# "## The 3-step query rule" and "## What the graph does not see", whitespace
# and CR normalised. A template passage the vault lacks (or words differently)
# is reported; lines the vault ADDED are not — owners keep vault-specific lines.
# ponytail: the "How to query the graph" list is skipped, because vaults localise
# its examples (a real vault does); a wording change there will not be reported.
#
# Usage:
#   bash check-template-drift.sh    # from the vault root, or with BRAIN_ROOT=<vault>
#
# No --fix: the merge needs judgment (keep the owner's lines), so doctor R11 /
# /brain:init offer it and ask first. CLAUDE.md is outside .saveinclude, so the
# merged file is committed deliberately, like R10.
#
# Contract:
#   exit 0  => OK (every template passage present), or SKIPPED
#   exit 1  => DRIFTED — names each missing passage and its section
# First line: "TEMPLATE-DRIFT: OK" / "TEMPLATE-DRIFT: SKIPPED" (stdout) or
# "TEMPLATE-DRIFT: DRIFTED" (stderr).
set -uo pipefail

[[ $# -eq 0 ]] || { echo "TEMPLATE-DRIFT: SKIPPED - unknown argument '$1'"; exit 0; }

# shellcheck source=lib/vault.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/vault.sh"
resolve_vault "TEMPLATE-DRIFT: SKIPPED" 0
SELF_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && { pwd -W 2>/dev/null || pwd; })"

command -v node >/dev/null 2>&1 || { echo "TEMPLATE-DRIFT: SKIPPED - node is not on PATH"; exit 0; }
[[ -d "$VAULT/wiki" ]] || { echo "TEMPLATE-DRIFT: SKIPPED - '$VAULT' is not a vault (no wiki/)"; exit 0; }
[[ -f "$VAULT/CLAUDE.md" ]] || { echo "TEMPLATE-DRIFT: SKIPPED - vault has no CLAUDE.md"; exit 0; }
VAULT="$(cd "$VAULT" && { pwd -W 2>/dev/null || pwd; })"

node -e '
  const fs = require("fs");
  const [tplFile, vaultFile] = process.argv.slice(1);
  const SECTIONS = ["## The 3-step query rule", "## What the graph does not see"];
  const SKIP = "**How to query the graph:**";
  const norm = s => s.replace(/\s+/g, " ").trim();
  let tpl = "";
  try { tpl = fs.readFileSync(tplFile, "utf8").replace(/\r/g, ""); } catch (e) {}
  // Blocks are blank-line separated, never split inside a code fence; a list
  // block is split into its top-level items (continuation lines stay attached).
  const units = [];
  for (const heading of SECTIONS) {
    const lines = tpl.split("\n");
    const start = lines.indexOf(heading);
    if (start < 0) continue;
    let end = lines.findIndex((l, i) => i > start && /^## /.test(l));
    if (end < 0) end = lines.length;
    units.push({ section: heading, text: heading });
    const blocks = []; let cur = []; let fence = false;
    for (const l of lines.slice(start + 1, end)) {
      if (/^\s*```/.test(l)) fence = !fence;
      if (!fence && l.trim() === "") { if (cur.length) blocks.push(cur); cur = []; } else cur.push(l);
    }
    if (cur.length) blocks.push(cur);
    for (let i = 0; i < blocks.length; i++) {
      if (norm(blocks[i].join("\n")) === SKIP) { i++; continue; }
      const items = []; let item = null;
      for (const l of blocks[i]) {
        if (/^(- |\d+\. )/.test(l) || !item) { item = [l]; items.push(item); } else item.push(l);
      }
      for (const it of items) units.push({ section: heading, text: norm(it.join("\n")) });
    }
  }
  if (!units.length) {
    console.log("TEMPLATE-DRIFT: SKIPPED - no graph-guidance sections found in " + tplFile);
    process.exit(0);
  }
  const vault = norm(fs.readFileSync(vaultFile, "utf8"));
  const missing = units.filter(u => !vault.includes(u.text));
  if (!missing.length) {
    console.log("TEMPLATE-DRIFT: OK - vault CLAUDE.md carries all " + units.length + " graph-guidance passages of the template");
    process.exit(0);
  }
  console.error("TEMPLATE-DRIFT: DRIFTED - vault CLAUDE.md lacks " + missing.length + " of " + units.length +
    " graph-guidance passage(s) in the template, or words them differently:");
  for (const u of missing) {
    const t = u.text.length > 100 ? u.text.slice(0, 100) + "..." : u.text;
    console.error("  [" + u.section.slice(3) + "] " + t);
  }
  console.error("  Agents in this vault follow the older guidance. Remedy: doctor R11 — merge these");
  console.error("  passages from the template (ask first, keep vault-specific lines), then commit");
  console.error("  CLAUDE.md deliberately (it is outside .saveinclude, by design).");
  process.exit(1);
' "$SELF_ROOT/templates/CLAUDE.brain.md" "$VAULT/CLAUDE.md"
