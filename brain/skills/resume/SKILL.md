---
name: resume
description: "Load prior brain session context before starting work. Reads the most recent logs/ entries, the hot.md cache, and relevant wiki notes so the agent picks up where the last session left off. Trigger: /brain:resume (when working in a brain vault)."
---

# /brain:resume — load brain session context

## Portable hosts and URL-backed vaults

In Codex, GitHub Copilot CLI, Grok Build, Grok Bot, or a project using a .brain/config.json binding (a linked worktree uses its main checkout's, INNOV-462), read [the shared workflow](../../references/portable.md) first and use its matching command flow. It supplies neutral configuration, isolated sessions, and host-specific adaptations. For legacy Claude projects, the workflow below remains supported.


Run at the **start** of a working session in a brain vault to rehydrate context the way `/brain:save` left it. This is the read half of the session-continuity loop; [[save]] is the write half.

**Resolve the vault root first (INNOV-516):** run `node "${CLAUDE_PLUGIN_ROOT}/bin/brain.mjs" status --project .` from the project directory and take the `path` it prints, **not `$BRAIN_ROOT`**. A project's own binding beats a machine-wide `BRAIN_ROOT`; when the two disagree the command says `VAULT: binding ... overrides BRAIN_ROOT=...` on stderr, and you relay that line. `No vault binding` means the current project dir is the vault, provided it holds a `wiki/`. On any other `error`, stop and relay it: never fall back to `$BRAIN_ROOT`. `<vault>` below is that path. `<repos>` is the `reposDir` it prints, **not `$REPOS_DIR`**, which can belong to the overridden vault. **Prefix every bundled script call with `BRAIN_ROOT=<vault> REPOS_DIR=<repos>`**, both every time ("with `BRAIN_ROOT=<vault>` set" below means the pair), because from any other directory, the vault root included, the machine-wide values can still name a different vault. When no `reposDir` is printed, pass `REPOS_DIR=` empty so the scripts detect the checkouts, and read `<repos>` in a path as the folder that holds them. All paths below are relative to it.

## What to do when invoked

Do these in order; keep the summary tight (the user wants to start working, not read a report).

0. **Refuse to brief from a stale plugin install (INNOV-417).** A behind install behaves like an older, worse version of itself silently: saves written by old code, guards shipped since then not running. `/brain:doctor` check 7 diagnoses this; resume is the command every session starts with, so it gates on it. **Run the script, don't reason about it, and never pass `--plugin`:**
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/bin/resume-brief.sh" --version-gate   # runs check-plugin-version.sh, output and exit code passed through
   ```
   - **Exit `0`, no `RESUME-GATE:` line (`PLUGIN-VERSION: OK` or `PLUGIN-VERSION: SKIPPED`) →** print nothing about it and go on to step 1. SKIPPED is a machine running from source (`--plugin-dir`) or a portable host whose registry the script does not read; neither is drift.
   - **Exit `1` (`PLUGIN-VERSION: DRIFTED` or `PLUGIN-VERSION: STALE-CLONE`) →** relay the script's output **verbatim** (it names both versions and the two-command remedy, in the order that matters) and **stop: no session check, no brief.** Add one line: update, restart the session (or `/reload-plugins`), then run `/brain:resume` again. **Do not update the plugin yourself** — an updated copy is not live until restart, and resume is read-only. Do not work around the block.
   - **Exit `0` with a last line `RESUME-GATE: UNATTENDED` (INNOV-429) →** the session opted into unattended mode (`BRAIN_UNATTENDED=1`): nobody is there to update and restart, so a stale install briefs instead of idling. Relay the version warning **verbatim**, put the `RESUME-GATE:` line on the `Plugin:` output line, and carry on with step 1. The brief is read-only and comes from old code: do not update the plugin in this mode either, and expect every vault write to refuse, because `vault-commit.sh` rejects each commit from a stale install while the mode is on. Never set `BRAIN_UNATTENDED` yourself to get past the interactive stop; only the launcher of an unattended session sets it.
1. **Check whether another session is already live in this checkout.** `/brain:resume` is read-only, so it uses **`--status` only — never `--start`, never `--end`.** `--start` would create a branch, and creating a branch is a write; resume must never do that.
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/bin/session.sh" --status   # with BRAIN_ROOT=<vault> set
   ```
   - **Exit `0`, first line `SESSION: OK` →** no other session is live. Print nothing about it and go on to step 2.
   - **Exit `0`, first line `SESSION: WARN` →** **another session is live against this vault.** Relay the script's `SESSION: WARN` line to the user **verbatim** — it names the other session's branch and pid; do not paraphrase or re-derive it — and put it on the `Session:` line of the output block. Like `In flight:`, this is context, not a gate: it means `HEAD` and the git index may move underneath you, so expect the write-side commands to refuse.
   - **Exit `1`, first line `SESSION: REFUSED` →** relay the script's `SESSION: REFUSED` line to the user **verbatim** and **do not work around it with a raw `git checkout` / `git switch`.** Resume changes nothing either way, so report it and stop rather than "fixing" the branch to get further.

2. **Sync refs and see what's in flight.** Before reading anything, `git fetch --prune` (safe here — it touches refs, not the working tree), then list open PRs:
   ```bash
   git fetch --prune
   gh pr list --json number,title,author,headRefName --jq '.[] | "#\(.number) \(.title) — \(.author.login)"'
   ```
   A current `main` does **not** mean the vault is uncontested: a PR opened minutes ago can be rewriting the very note you're about to touch. Report them in the `In flight:` line below. If `gh` is missing, unauthed, or offline, say so in one line and carry on — this is context, not a gate.

   Then nudge on **your own** stalled PRs (INNOV-389). `/brain:save` lands its own PR now, so whatever of yours is still open needs a person: a promote/ingest PR (manual by design) or a save that `land-save.sh` left open:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/bin/resume-brief.sh" --prs   # one line per own PR older than 12h or CONFLICTING, and per anyone's CONFLICTING save PR; silent otherwise
   ```
   Put each line on an `Open PRs:` line of the output, **verbatim**. Like `In flight:`, it is a nudge, not a gate. Do not merge or close anything from resume. A CONFLICTING save PR, whoever opened it, ends with ` - re-land: bash "<...>/land-save.sh" --pr N` (INNOV-503): GitHub ignores `wiki/log.md`'s union merge, so a save left open goes CONFLICTING as soon as another lands. That command merges the default branch into it under the same rules as a save, from any checkout, and lands it. Offer it; run it only when the user says so.

3. **Resolve the briefing ref, then read the hot cache from it.** Steps 3–5 read from `origin/<default>`, **never the working tree** — `/brain:save` leaves the checkout on its save branch, so the tree is routinely days behind and its `hot.md` describes loops that were closed since. Always read through the helper; do not hand-run `git show ref:path` (Git Bash mangles it and reports existing files as missing):
   ```bash
   B="${CLAUDE_PLUGIN_ROOT}/bin/resume-brief.sh"   # with BRAIN_ROOT=<vault> set
   bash "$B"                       # BRIEF: origin/<default>   [+ DRIFT: ... when the checkout is behind]
   bash "$B" --cat wiki/hot.md
   ```
   Put the `BRIEF:` line on the `Briefed from:` output line and any `DRIFT:` line on `Drift:`, both **verbatim**. Drift is context, not a gate: **do not `git switch` / `git pull` to fix it** — resume never moves the tree, and `/brain:save` step 0b brings the branch current (and repins its session) when the vault is about to be written. `BRIEF: worktree - ...` means no remote ref was reachable; the helper falls back to the checkout, and the output must say so rather than claim to be current.

   `wiki/hot.md` is the ~500-word rolling summary of current focus, graph entry vocabulary, and active gotchas. This is the single highest-signal file.

   Then report the harvest/drafts backlog:
   ```bash
   bash "$B" --backlog             # e.g. Harvest: 128 raw / 24 ingested, newest 2026-09-16 (11 days old) · Drafts: 33 (7 past 14-day TTL)
   ```
   Put its line on the `Backlog:` output line **verbatim**; it prints nothing when the vault has no `chats/` digests and no drafts, and then the line is omitted. Harvest and ingest are both manual, so this is the only place a growing raw pile, a stalled harvest (`days old`), or drafts past the promote TTL show up. Context, not a gate: do not run `/brain:wiki-ingest` or `/brain:promote` from resume.

   Then report which published graph mirrors are behind their source (INNOV-428):
   ```bash
   bash "$B" --mirrors             # e.g. BEHIND POS - built at 1a2b3c4d5e6f, 876 commits behind origin/main (configured in repos.json); rebuild from main and sync to refresh it
   ```
   The mirrors are read from the same ref as the brief (INNOV-494), so a behind checkout does not report mirrors CI already rebuilt. Put each line (`BEHIND`, `OFF-BRANCH`, or `STALE-FETCH`: the source clone was not fetched in N days, so its age is unknown) on a `Mirrors:` output line **verbatim**, and treat graph answers from those mirrors as leads to confirm in the code, not facts; current and unmeasurable mirrors print nothing, and so does a vault with no mirrors, and then the line is omitted. This is the only session-start signal that a `graphify/<repo>/graph.json` answer may name files that no longer exist. Context, not a gate: do not rebuild or sync a mirror from resume.

4. **Read the 3 most recent session logs.** `bash "$B" --logs` prints the newest 3 `logs/YYYY-MM-DD-*.md` records as tab-separated `<path> <saver> <MM-DD>`; read each path with `bash "$B" --cat <path>`. Pull out: decisions made, and anything under a "Pending / next steps" heading that is still open. The saver is the author of the log's commit on the briefing ref, rendered as `you` when it matches the current git user.

5. **Pull relevant wiki notes.** Based on what the user says they're about to work on (or, if they said nothing, the focus in `hot.md`), again via `bash "$B" --cat <path>`:
   - Skim `wiki/index.md` for the area's notes.
   - Read the specific notes that match the task. Honor the [[3-step query rule]]: if the task is structural, also note which `graphify/<repo>/graph.json` mirror to query.

6. **Surface recent updates.** If any recent log has unresolved "Open decision" / "NEXT" items, list them with the saver and date from `--logs`. They are context from recent saves, not work assigned to the reader.

## Output format

Keep it to ~10 lines:

```
Caught up on <vault>. Latest save: <date> by <saver> - <what happened>.
Plugin: <the RESUME-GATE: line, verbatim>   ← unattended mode on a stale install only; omit otherwise
Briefed from: <the helper's BRIEF: line, verbatim>
Drift: <the helper's DRIFT: line, verbatim>   ← omit the line entirely when there is none
Focus: <from hot.md>.
Session: <the script's SESSION: WARN line, verbatim>   ← omit the line entirely on SESSION: OK
In flight: #<n> <title> (<author>)      ← omit the line entirely if no PRs are open
Open PRs: <each --prs line, verbatim>   ← omit the line entirely when --prs prints nothing
Backlog: <the helper's --backlog line, verbatim>   ← omit the line entirely when it prints nothing
Mirrors: <each --mirrors line, verbatim>   ← omit the line entirely when --mirrors prints nothing
Updated since you were last here (from recent saves, not assigned to you):
  - <pending item> - <saver>, <MM-DD>
  - <pending item> - <saver>, <MM-DD>
Relevant notes for "<this task>": [[note]], [[note]]; graph mirror: graphify/<repo>/graph.json
```

Then ask "Pick one of these up, or start something new?", or proceed if they already said.

## Notes

- Read-only. `/brain:resume` never writes — it only loads context (`git fetch` updates refs but never the working tree, and the briefing is read from `origin/<default>` with `git show`, so a stale checkout is reported rather than switched or pulled). That is why step 1 uses `session.sh --status` and **never `--start` or `--end`**: `--start` creates a branch on the default branch (a write), and `--end` would clear a record resume never opened, silencing a warning some *other* live session is owed. The mirror of this is [[save]].
- **`In flight:` is context, not a gate.** Never tell the user to merge someone else's PR before they can work — it may be a draft, under review, or not theirs. The write-side commands ([[promote]], [[tidy]]) do the file-level collision check that actually blocks.
- If `logs/` has fewer than 3 entries, read what exists.
- Don't dump full file contents into the chat; synthesize.
