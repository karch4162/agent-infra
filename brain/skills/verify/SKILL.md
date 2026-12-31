---
name: verify
description: "Work the judgment tier of the freshness queue with agents: re-check stale last_verified and low-confidence notes against their source: code, and repair dead [[wikilinks]] whose target exists under another name. One subagent per finding (a script for dead community links), one PR per batch. Never rewrites a fact, never invents an anchor, never raises confidence to high. `--confirm` lets a person re-confirm notes no code can check. Trigger: /brain:verify [--max N] [--path P]... [--confirm], or 'verify the stale notes' / 'work the freshness queue'."
---

# /brain:verify — work the judgment tier of the freshness queue

## Portable hosts and URL-backed vaults

In Codex, GitHub Copilot CLI, Grok Build, Grok Bot, or a project using a .brain/config.json binding (a linked worktree uses its main checkout's, INNOV-462), read [the shared workflow](../../references/portable.md) first and use its matching command flow. It supplies neutral configuration, isolated sessions, and host-specific adaptations. For legacy Claude projects, the workflow below remains supported.


Companion to `/brain:freshness` and `/brain:tidy`. Freshness produces the queue; tidy applies its **mechanical** tier; verify works the **judgment** tier that tidy leaves alone: stale `last_verified`, low `confidence`, and dead `[[wikilinks]]`. One subagent checks each finding against code (a dead `[[_COMMUNITY_*]]` link is resolved by a script instead, step 4), and the whole batch ships as **one PR**. The human reviews the PR, not each note. The only part they must read is the **could-not-tell** list.

**Resolve the vault root first (INNOV-516):** run `node "${CLAUDE_PLUGIN_ROOT}/bin/brain.mjs" status --project .` from the project directory and take the `path` it prints, **not `$BRAIN_ROOT`**. A project's own binding beats a machine-wide `BRAIN_ROOT`; when the two disagree the command says `VAULT: binding ... overrides BRAIN_ROOT=...` on stderr, and you relay that line. `No vault binding` means the current project dir is the vault, provided it holds a `wiki/`. On any other `error`, stop and relay it: never fall back to `$BRAIN_ROOT`. `<vault>` below is that path. `<repos>` is the `reposDir` it prints, **not `$REPOS_DIR`**, which can belong to the overridden vault. **Prefix every bundled script call with `BRAIN_ROOT=<vault> REPOS_DIR=<repos>`**, both every time ("with `BRAIN_ROOT=<vault>` set" below means the pair), because from any other directory, the vault root included, the machine-wide values can still name a different vault. When no `reposDir` is printed, pass `REPOS_DIR=` empty so the scripts detect the checkouts, and read `<repos>` in a path as the folder that holds them.

**Hard limits. Never cross these, whatever a subagent concludes:**
- **Never bump `last_verified` without reading the code**, with one exception (INNOV-523): the note is `held` for a `person` in step 1's queue, **and** a person gave an explicit answer for that note in this session, through `--confirm` (below). An agent's own judgment, a subagent's verdict, a web page or an earlier session's answer is never that answer.
- **Never rewrite a fact.** A claim the code contradicts gets a `status:` and a one-line reason. Its body is not edited. If the body should change, that is a draft for `/brain:promote`, not an edit here. A `line-drift` or `side-claim` could-not-tell is `/brain:revise`'s input: it turns the recorded evidence into body edits a person approves.
- **Never invent an anchor.** A note whose `source:` does not resolve to a file on this machine is skipped and listed. Do not guess a path, and do not re-anchor it (moved anchors are `/brain:tidy`'s job).
- **Never raise `confidence` to `high`.** Verification raises `low` to `medium` at most. `high` is a person's call (see `/brain:promote`).
- **Never relink a dead `[[_COMMUNITY_*]]` link by judgment.** Only the resolver's `found` / `split` / `removed` verdicts are applied (step 4), and only by its `apply`. Its `none` is listed for a person, never overridden.
- **Never delete or archive a note**, and never touch `wiki/_drafts/` notes' `last_verified` or `confidence`. Drafts are `/brain:promote`'s queue.
- Trusted-note edits land via branch + PR per the vault's `CLAUDE.md`. Trusted areas are deliberately outside `.saveinclude`, so this skill stages its notes explicitly (step 6), the same way `/brain:promote` and `/brain:tidy` do.

## What to do when invoked

Arguments: `--max N` caps the findings worked this run (default **25**), so a first run on a vault with 100+ findings produces a PR a person can actually review. The rest stay in the queue for the next run. Dead `[[_COMMUNITY_*]]` links are resolved by a script, not a subagent, so they are never counted against `--max` and are all worked every run. `--path P` (repeatable) narrows the work to notes under vault folder `P` (e.g. `--path wiki/kds/ --path wiki/pos-android/`); it is applied before `--max`. `--confirm` is a separate mode for the notes code cannot check: it runs [the confirm flow](#--confirm-a-person-re-confirms-what-code-cannot-check) instead of steps 2, 4 and 5.

### 0. Open a session record, before any file work

On the vault's protected/default branch, `--start` **creates the working branch**, so it must run before anything is read or written. It also publishes that this session is live, so it cannot collide with a concurrent `/brain:save`.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/bin/session.sh" --start verify   # with BRAIN_ROOT=<vault> set
```

- **Exit `0`, first line `SESSION: OK` →** recorded, and you are on a working branch. Keep the second line (`pin: <branch>:<sha>`); step 6 checks it. Go on to step 1.
- **Exit `0`, first line `SESSION: WARN` →** proceed, but **another session is live against this vault.** Relay the script's `SESSION: WARN` line to the user **verbatim**. It names the other session's branch and pid, so do not paraphrase or re-derive it.
- **Exit `1`, first line `SESSION: REFUSED` →** **stop here and change nothing.** Relay the script's `SESSION: REFUSED` line to the user **verbatim** (it names the reason and the remedy), and **do not work around it with a raw `git checkout` / `git switch`.**

### 1. Scan fresh, as data

Never work from an old report: a finding in yesterday's `logs/freshness-*.md` may already be fixed.

```bash
F="$(mktemp)"
node "${CLAUDE_PLUGIN_ROOT}/bin/freshness.mjs" --json > "$F"   # writes no logs/ report
```

Keep only the three judgment kinds, as a queue. `verify-findings.mjs queue` is the selector: it drops `wiki/_drafts/` findings (drafts are `/brain:promote`'s queue) and notes already marked `status: superseded` or `falsified`, folds a note that is both stale and low-confidence into **one** `claim` item, and orders dead links first (cheapest), then claims stale-oldest-first, low-confidence-only last. It prints one JSON object per line: up to `--max` **work** items plus every uncarried dead `[[_COMMUNITY_*]]` link (not counted against `--max`, INNOV-519), then every **carried** item. Save this output as `<queue.jsonl>`: step 4's resolver reads it. An item is carried when `logs/verify-findings.json` holds a verdict for it, the note is unchanged since (same git blob; line endings alone do not count), the verdict is at most 30 days old (`--ttl-days`), and, for a dead link, the set of names a link can resolve to (wiki note and community stub basenames plus aliases) is unchanged too, so a `/brain:label` relabel or a new note re-judges stored dead-link verdicts (INNOV-398). Carried items have a `"carried": {verdict, subtype, reason, date, pr}` field, are not counted against `--max`, and get **no** subagent: list them in the plan and the PR as "carried over". This selector is the queue definition: step 5's re-check runs it again.

```bash
MAX=25   # the --max argument, when given
PATHS=()  # one `--path <P>` pair per --path argument, when given
node "${CLAUDE_PLUGIN_ROOT}/bin/verify-findings.mjs" queue "$F" --max "$MAX" "${PATHS[@]}"   # with BRAIN_ROOT=<vault> set
```

`--path` narrows the **work** items only (`wiki/kds` and `wiki/kds/` both mean that folder; a `.md` path means that one note); carried items are listed unfiltered. **Never filter the scan itself** (`$F`) to an area, here or at step 5: `record` drops every stored verdict whose item is missing from the scan it is given, so a trimmed scan silently deletes the verdicts for every other area. `record` always takes the full, unfiltered scan (INNOV-484).

**Held items are not work (INNOV-523).** After the carried items the queue lists every claim no subagent can check, with a `"held": {by, subtype, reason?}` field. They are never counted against `--max`, get **no** subagent, no verdict and no record; report them in the plan and the PR as two counted lists:

- `by: "person"`: no machine could check the source. It is prose or absent (`anchor-missing`), a PR or URL (`anchor-unverifiable`), or declared `source_untracked` (`anchor-untracked`). Freshness reports these as `stale-uncheckable`, on a 180-day clock or the note's own `recheck_days:`. Point the user at `/brain:verify --confirm`.
- `by: "fix"`: the source needs a repair, and `reason` says which: `broken` or `wrong-repo` → `/brain:tidy`; `no-checkout` → clone the repo; `rev` → `git fetch` it; `unknown` → add a `repos.json` entry or re-anchor; `no-repo` → the source is a bare file name, so qualify it as `<repo>/<path>`; `not-one-line` → `source:` is empty or a YAML list, so write the anchors on one line, separated by `;` (or drop an empty `source:`); `gitignored` → re-anchor to the tracked file. A person cannot confirm these either: the code can be read once the source resolves.

With `--confirm`, go to [the confirm flow](#--confirm-a-person-re-confirms-what-code-cannot-check) now, whether or not work items are left; it stops only when no `by: "person"` item is listed. Without it, no work items left → report "judgment queue empty" (with the carried count and the two held counts), close the session (step 7), stop.

### 2. Find the code each claim is checked against

The queue already held back every claim whose source does not resolve (step 1), with the same resolver `check-anchors.mjs` uses, so do not second-guess it by reading the path yourself. For the claims left, list which anchors resolve and where:

```bash
node "${CLAUDE_PLUGIN_ROOT}/bin/check-anchors.mjs" <note.md> [...]
node "${CLAUDE_PLUGIN_ROOT}/bin/resolve-repos.mjs" --print-paths      # repo name<TAB>local checkout
```

A note with several anchors stays here when at least one of them resolves: its subagent reads the ones that do.

**Read code on the reference branch, never a working tree.** The reference branch is the repo's `branch` in `repos.json` when that field is present, else the checkout's detected default (`git symbolic-ref refs/remotes/origin/HEAD`, and when that is missing, check the host with `gh repo view --json defaultBranchRef`). `git fetch` it first, then read with `git -C <checkout> show origin/<branch>:<path>` and search with `git -C <checkout> grep <pattern> origin/<branch> -- <path>`. Another session may have that checkout dirty or on a feature branch.

### 3. Check for open PRs touching the same notes

```bash
git fetch --prune
for n in $(gh pr list --json number --jq '.[].number'); do
  echo "--- #$n"; gh pr diff "$n" --name-only
done
```

A note an open PR already edits is dropped from this batch and listed as blocked, with the PR number. `gh` missing, unauthed or offline → one line saying the check was skipped, then continue.

### 4. Dispatch one subagent per finding

**Dead `[[_COMMUNITY_*]]` links get no subagent (INNOV-519).** A mirror rebuild re-clusters communities, and which stub took over an old name is a member count, not a judgment. Run the resolver over the queue; it prints one verdict line per community link, in the shape `record` takes, and edits nothing:

```bash
node "${CLAUDE_PLUGIN_ROOT}/bin/resolve-community-links.mjs" resolve <queue.jsonl> ><community-verdicts.jsonl>   # with BRAIN_ROOT=<vault> set
```

It reads the old stub from vault git history (by filename or `aliases:` entry, as it stood when the name died) and compares its members with the mirror's current stubs:

1. `found`: one current stub holds more than half of the old members. `replacement` is that stub.
2. `split`: no single successor. `replacements` are up to 3 current stubs that the note cites code in **and** that hold old members; when the note cites nothing in that graph, 2 or 3 stubs that together hold nearly all old members.
3. `removed`: no old member is in any current stub and nothing the note cites is in a graph. The link is dropped.

Everything else is `none` with the reason (members split with no majority, the name or its replacement exists in two mirrors, earlier uses of the name point elsewhere, the link carries a note in parentheses, no history). **Do not send a `none` to a subagent and do not override it by hand**: the overlap rule is deliberate, and a `none` is listed in the PR for a person. Show `found` / `split` / `removed` in the plan with each line's `reason`. The resolver judges every community link in the queue, so before step 5's `apply` and step 6's `record`, delete from `<community-verdicts.jsonl>` every line for a note step 3 blocked (blocked notes are not judged this run and get no record) and every `found` / `split` / `removed` line the user declines in the plan (nothing was applied, so nothing is recorded).

Every other work item gets a subagent. Subagents are **read-only**: they return a verdict and never edit a file. This session applies every write (step 5), so the vault and its git index have exactly one writer. Dispatch in parallel. Each gets the note's path, its `source:` anchor, the resolved checkout, the reference branch and its SHA (`git -C <checkout> rev-parse origin/<branch>`), and one of these briefs:

- **Claim (stale and/or low-confidence note):** "Read the note. Read the anchored code on `origin/<branch>` (at `<sha>`) with `git show` / `git grep`. Decide whether each factual claim the note makes still holds. Return exactly one JSON object: `{\"note\": \"...\", \"kind\": \"claim\", \"verdict\": \"holds\" | \"superseded\" | \"falsified\" | \"cannot-tell\", \"reason\": \"<one line citing file:line on origin/<branch>>\", \"evidence\": {\"refs\": [\"<repo/path:line>\", ...], \"branch\": \"<branch>\", \"sha\": \"<sha>\"}}`. `holds` only if every claim holds. `superseded` means the code once said this and has since changed. `falsified` means the code does not and did not say this. `cannot-tell` means the code does not settle it either way, and then add `\"subtype\"`: `line-drift` (the claim holds but the cited lines moved; add `\"drift\": [{\"old\": \"<path:line>\", \"new\": \"<path:line>\"}]`), `side-claim` (the main claim holds, a secondary one does not), or `external-claim` (it rests on something outside the code: a service, a person, a dashboard). When in doubt, answer `cannot-tell`."
- **Dead link:** "Note `<note>` links `[[<target>]]`, which resolves to nothing. Search `wiki/**/*.md` (including `wiki/_drafts/`) for a note that is plainly the same subject under another name: a renamed basename, an `aliases:` entry, a heading, an `id:`. Return `{\"note\": \"...\", \"kind\": \"dead-link\", \"target\": \"...\", \"verdict\": \"found\" | \"draft\" | \"none\", \"replacement\": \"<basename>\", \"reason\": \"<one line>\"}`. `found` only for one unambiguous candidate outside `wiki/_drafts/`. `draft` when the one unambiguous candidate is a draft. Two plausible candidates is `none`." Never dispatched for a `_COMMUNITY_*` target: the resolver above judges those.

### 5. Show the plan, then apply

Show the full plan compactly as the four-part table (step 6's format) plus blocked and skipped notes. **Wait for a yes.** If the user pre-authorized ("just verify them"), proceed. Then apply, **frontmatter and link text only** (a community link's `split` / `removed` changes which links its `Code:` line holds, through the resolver's `apply`, and nothing else on it):

| Verdict | Edit | Nothing else changes |
| --- | --- | --- |
| `holds`, note has `confidence: medium`/`high` | `last_verified:` → today (`date +%F`) | body, `confidence`, `status` |
| `holds`, note has `confidence: low` | `confidence: low` → `medium`, and `last_verified:` → today | body, `status` |
| `superseded` / `falsified` | add or set `status: <verdict>`. Insert **one line** immediately after the closing `---`: `> **Status (<today>, /brain:verify):** <verdict>: <reason>` | `last_verified` (**not** bumped: the note was not confirmed), `confidence`, the rest of the body |
| `cannot-tell` | none. List it (`line-drift` and `side-claim` are `/brain:revise`'s queue) | everything |
| dead link `found` | rewrite `[[<target>` → `[[<replacement>` in that note (keep any `\|alias` / `#heading`) | everything else |
| community link `found` / `split` / `removed` | applied by the resolver, never by hand: `resolve-community-links.mjs apply <community-verdicts.jsonl>` (add `--dry-run` to preview). `found` rewrites the link text. `split` replaces the link on the note's `Code:` line with its `replacements`, skipping any already there. `removed` drops the link from the `Code:` line; a line left empty becomes `Code: none (the code this note cites is outside the graph)`. Any refusal applies nothing: fix or delete that verdict line and re-run | the note's other lines, the other links on the `Code:` line and their order, line endings |
| dead link `draft` | none. List it as "target exists only as draft `<replacement>`; promote it first". A trusted note never links staging | everything |
| dead link `none` | none. List it | everything |

Preserve each file's line endings (vault notes are often CRLF) and any trailing YAML comment on an edited line. Then **re-run step 1** (scan plus selector, not the raw scan). Every note you bumped, status-marked or relinked must be gone from the queue: status-marked notes are still `stale` in the raw `--json`, and the selector is what drops them. Only this run's could-not-tell items (as work items, since they are not recorded yet), earlier runs' carried items and the held items may remain, and the raw `--json` may show no dead link that was not there before (a typo'd replacement creates one). Fix before shipping.

### 6. Commit and open one PR

Trusted notes are outside `.saveinclude`, so commit them through `vault-commit.sh --pr-paths`, naming each edited note. It refuses a moved pin, the protected branch, a branch with an open PR, and an index that already holds staged paths, all before staging anything. Run it **in the vault**, and stop on `VAULT-COMMIT: REFUSED`:

```bash
cd "<vault>" || exit 1                  # git/gh below act on the vault
BRAIN_ROOT="<vault>" REPOS_DIR="<repos>" bash "${CLAUDE_PLUGIN_ROOT}/bin/vault-commit.sh" -m "verify: <V> verified, <C> status set, <L> links fixed (<date>)"   --pin "<branch>:<sha>" --pr-paths <each edited note> &&   # --pin: step 0's pin: line, verbatim
git push -u origin HEAD && gh pr create --title "brain:verify <date>" --body-file <body.md>
```

A moved HEAD means another session switched the checkout or committed onto this branch, and pushing would publish its work under this PR. A refusal leaves your edits in the working tree, uncommitted. Relay its first line, and never commit someone else's staged work. Never pass `--force-commit` here.

The PR body carries one table in four parts. The **could-not-tell** part is the one a person must read:

```markdown
| Part | Note | Result | Evidence |
| --- | --- | --- | --- |
| Verified (bumped) | wiki/x.md | last_verified 2026-06-01 → <today>; confidence low → medium | repo/src/a.ts:42 on origin/main |
| Changed (status set) | wiki/y.md | status: superseded: retry limit is now 5, not 3 | repo/src/b.ts:10 on origin/main |
| Fixed links | wiki/z.md | [[old-name]] → [[new-name]] | renamed 2026-08-02 |
| Could not tell | wiki/w.md | side-claim: the retry limit holds, the cited caller is gone | repo/src/c.ts:7 on origin/main |
```

Add the before/after judgment-queue counts, the carried-over items (one line each: note, stored verdict, date, PR), the blocked notes (open-PR overlap), the held notes (step 1's two lists), and how many findings were left in the queue by `--max`.

Then **record this run's verdicts**, one per judged item: every subagent verdict, every line left in `<community-verdicts.jsonl>` (step 4) as the resolver printed it. Carried, held and blocked items are not judged this run, so they get no line. Write them as JSON lines to a temp file and pass the post-apply scan from step 5, full and unfiltered (`--path` is a `queue` flag only; never filter the scan):

```bash
node "${CLAUDE_PLUGIN_ROOT}/bin/verify-findings.mjs" record "$F" <verdicts.jsonl> --pr <n>   # omit --pr when no PR was opened
```

It refuses the whole batch (nothing written) on a bad verdict, kind or subtype, a `cannot-tell` without a subtype, `line-drift` without `drift` pairs, or a `split` without 1 to 3 `replacements`; fix the line and re-run. It stamps each record with the note's blob, today's date and the PR, and drops earlier records whose item has left the queue. `logs/verify-findings.json` stays uncommitted on this branch: it is on `.saveinclude` (`logs/`), so the next `/brain:save` commits it. Never add it to `--pr-paths`. On an early exit after step 5's edits (a refused commit), still record, without `--pr`. A plan the user declined at step 5 is not recorded: nothing was applied, and a stored `holds` would carry a still-stale note forever.

### 7. Close the session record

```bash
bash "${CLAUDE_PLUGIN_ROOT}/bin/session.sh" --end   # with BRAIN_ROOT=<vault> set
```

Run it once the PR is open, or on any early exit (empty queue, no approval, a refused commit).

## `--confirm`: a person re-confirms what code cannot check

For the `held` / `by: "person"` notes only. Run steps 0 and 1 (and step 3's open-PR check on the listed notes), then:

1. No such notes → say so, close the session (step 7), stop. Otherwise **show one table** of those notes, oldest first, honouring `--path`: note, subtype, `last_verified`, the `source:` as written, and the claim in one line, read from the note. Do not add your own view on whether it still holds. For an `anchor-missing` note with no `source:` line at all, say that `/brain:tidy` can offer a real anchor when the body names a file, and that a real anchor beats a confirmation.
2. **Ask for one reply covering the batch**, with an answer for each note: *still true*, *no longer true* (superseded or falsified, with a one-line reason), or *unsure*. "1-6 and 9 still true, 7 falsified: we dropped that vendor, the rest unsure" is a complete reply, and so is "all still true" said about this table. A note the reply does not cover is *unsure*. Ask for the person's GitHub handle if the session does not show it.
   **A general go-ahead never covers this step.** "Just verify them", an approval of the step 5 plan, or an instruction given before the table was shown is not an answer. If nobody is there to answer (a scheduled, dispatched or unattended run), list the notes and stop: never answer for them, and never pass on another agent's answer.
3. **Apply the answers**, one JSON line per note. The script works out for itself whether each note qualifies, and one bad line refuses the whole batch:
   ```bash
   # {"note":"wiki/a.md","answer":"still-true"}
   # {"note":"wiki/b.md","answer":"no-longer-true","status":"falsified","reason":"we dropped that vendor"}
   # {"note":"wiki/c.md","answer":"unsure"}
   node "${CLAUDE_PLUGIN_ROOT}/bin/confirm-notes.mjs" <answers.jsonl> --by <github-handle>   # with BRAIN_ROOT=<vault> set; --dry-run previews
   ```
   *Still true* sets `last_verified` to today, raises `confidence: low` to `medium`, and writes `confirmed_by` / `confirmed_on`. *No longer true* makes step 5's `superseded` / `falsified` edit. *Unsure* changes nothing, and the note stays listed. On `CONFIRM: REFUSED` nothing was written: relay it, and never edit the fields by hand instead.
4. **Ship it** as step 6 does (`vault-commit.sh --pr-paths`, one PR titled `brain:verify --confirm <date>`), with a table of note, answer, who and when. Skip step 6's `record`: these answers live in the notes. Then step 7.

A confirmed note is due again after 180 days, or after its own `recheck_days: <whole number of days>` when the note sets one. That field is read only for notes code cannot check; it never stretches the code clock.

## Notes

- Idempotent: a re-run skips everything it verified (no longer stale) and everything it gave a `status:` (step 1 drops marked notes), and carries unchanged could-not-tell items over from `logs/verify-findings.json` instead of re-judging them.
- `last_verified` means "re-checked against source". Bumping it without reading the code is the one failure this skill exists to prevent; for a note with no code to read, the source is the person who answers `--confirm`. A `cannot-tell` is a correct answer, and a bump for a claim the code contradicts is not.
- Writes are limited to trusted notes' frontmatter (`confirmed_by` / `confirmed_on` only through `confirm-notes.mjs`), one status line per changed note, `[[link]]` text, the `[[_COMMUNITY_*]]` links on a `Code:` line (through `resolve-community-links.mjs apply`), the vault git branch, and `logs/verify-findings.json` (one record per judged item; `/brain:save` commits it, and later tidy/revise steps and the dashboard read it).
