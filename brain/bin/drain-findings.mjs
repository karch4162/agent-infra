#!/usr/bin/env node
// drain-findings.mjs — the tracker payloads for /brain:save's findings drain (INNOV-425).
//
// bin/file-finding.sh queues plugin defects in <vault>/.brain/findings-queue.jsonl;
// a session with tracker access drains them. The drain used to be SKILL.md prose
// the model carried out by hand, and improvised tickets lost the fingerprint label
// (dedup), brain-plugin (backlog queries) and the Plugin version line (triage).
// This script owns every payload; the agent passes them to the tracker verbatim.
//
// Usage (vault = --vault, else the project binding, else $BRAIN_ROOT, else $CLAUDE_PROJECT_DIR, else cwd):
//   node drain-findings.mjs search
//   node drain-findings.mjs plan [--open <fingerprint>=<KEY> ...]
//   node drain-findings.mjs done <fingerprint> ...
//   node drain-findings.mjs export [--format md|json] [--hash] [--out <file>] [--clear]
//
// Destination (INNOV-493): brain.json's `findings` ({type, project|team}, same
// shape as `tracker`); when absent, `tracker`, so a vault can route findings
// apart from the wave board that `tracker` names. Output `from` says which.
//
// search — {state, tracker, findings: [{fingerprint, search}]}. state is
//   "ready", "empty" (no queue), "no-tracker" (brain.json has no usable tracker:
//   ask the user, as the skill says) or "none" (tracker type none: keep queued).
//   search is {jql} for Jira, {team, label} for Linear.
// plan — one action per finding, in queue order: {action: "comment", key, body}
//   for each --open match, {action: "create", title, description, labels, project
//   |team} for the rest up to CAP, then {action: "held", reason: "cap"}. Nothing
//   is removed here: a tracker call that fails must not lose its finding.
// done — removes the named fingerprints' lines (after the tracker returned a
//   key), keeps every other line, deletes the file when empty.
// export — the queue as a Markdown (default) or JSON bundle on stdout, for a
//   vault that cannot file anywhere. Only the queue's own fields (class, repo,
//   fingerprint, count, first/last seen, plugin_version, evidence), never file
//   contents. --hash replaces the repo name and path-like evidence tokens with
//   salted hashes; --clear (needs --out, written first) removes the exported lines. By default the queue is
//   untouched. Needs no tracker.
//
// Malformed queue lines are never dropped; they are counted in `malformed`.
// Exits 0 except on a usage error (unknown verb, or an --open fingerprint that
// is not in the queue), so a drain can never block a save on its own.
import { readFileSync, writeFileSync, renameSync, unlinkSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { createHash, randomBytes } from 'node:crypto';
import { scriptVault } from './lib/vault.mjs';

const CAP = 3;
const LABELS = ['brain-plugin', 'brain-autofiled'];
const FP = /^brain-fp-[0-9a-f-]{1,12}$/;

const argv = process.argv.slice(2);
const vi = argv.indexOf('--vault');
const vault = vi >= 0 ? argv.splice(vi, 2)[1] : scriptVault();
const QUEUE = join(vault, '.brain', 'findings-queue.jsonl');
const [verb, ...rest] = argv;

const usage = (msg) => { process.stderr.write(`drain-findings: ${msg}\n`); process.exit(2); };
const out = (o) => process.stdout.write(JSON.stringify(o, null, 2) + '\n');

function readQueue() {
  if (!existsSync(QUEUE)) return { lines: [], findings: [], malformed: 0 };
  const lines = readFileSync(QUEUE, 'utf8').replace(/^﻿/, '').split(/\r?\n/).filter(l => l.trim());
  const findings = [];
  let malformed = 0;
  for (const l of lines) {
    try {
      const f = JSON.parse(l);
      // Only file-finding.sh's own shape: the fingerprint goes into JQL and labels.
      if (FP.test(f.fingerprint)) findings.push(f); else malformed++;
    } catch { malformed++; }
  }
  return { lines, findings, malformed };
}

function readTracker() {
  try {
    const b = JSON.parse(readFileSync(join(vault, 'brain.json'), 'utf8').replace(/^﻿/, ''));
    // Presence, not truthiness: a findings key set to null/"" must not fall back to the wave board.
    const from = Object.hasOwn(b, 'findings') ? 'findings' : 'tracker';
    const t = b[from];
    if (t?.type === 'none') return { state: 'none', tracker: t, from };
    if (t?.type === 'jira' && t.project) return { state: 'ready', tracker: t, from };
    if (t?.type === 'linear' && t.team) return { state: 'ready', tracker: t, from };
  } catch { /* missing or unreadable brain.json: ask, as below */ }
  return { state: 'no-tracker', tracker: null };
}

// Rewrites the queue without the given fingerprints; returns how many lines went.
function removeLines(drop) {
  const keep = q.lines.filter(l => { try { return !drop.has(JSON.parse(l).fingerprint); } catch { return true; } });
  if (!keep.length) { if (existsSync(QUEUE)) unlinkSync(QUEUE); }
  else if (keep.length !== q.lines.length) { writeFileSync(`${QUEUE}.tmp`, keep.join('\n') + '\n'); renameSync(`${QUEUE}.tmp`, QUEUE); }
  return { removed: q.lines.length - keep.length, left: keep.length };
}

// Path-like tokens: anything with a / or \, or a name.ext.
const PATHY = /[^\s,;'"()<>[\]]*[\\/][^\s,;'"()<>[\]]*|\b[\w-]+\.[a-z][a-z0-9]{0,7}\b/gi;

function exportBundle(args) {
  let format = 'md', hash = false, clear = false, file = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--format') format = args[++i];
    else if (args[i] === '--hash') hash = true;
    else if (args[i] === '--clear') clear = true;
    else if (args[i] === '--out') { file = args[++i]; if (!file) usage('--out takes a file path'); }
    else usage(`unexpected argument ${args[i]}`);
  }
  if (format !== 'md' && format !== 'json') usage('--format takes md or json');
  // A cleared line then exists only in the bundle, so the bundle goes to disk first.
  if (clear && !file) usage('--clear needs --out <file>');
  // Salted per export: a bare sha of a repo name is reversed by guessing names.
  const salt = randomBytes(16).toString('hex');
  const h = (s) => 'h-' + createHash('sha256').update(salt + s).digest('hex').slice(0, 10);
  const findings = q.findings.map(f => {
    let { repo, evidence } = f;
    if (hash) {
      evidence = String(evidence ?? '').replace(PATHY, h);
      if (repo) {
        const r = String(repo);
        evidence = evidence.replace(new RegExp(`(?<![\\w-])${r.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(?![\\w-])`, 'gi'), h(r));
        repo = h(r);
      }
    }
    return { fingerprint: f.fingerprint, class: v(f.class), repo: v(repo), evidence: v(evidence), count: v(f.count),
      first_seen: v(f.first_seen), last_seen: v(f.last_seen), plugin_version: v(f.plugin_version) };
  });
  const bundle = { exported_at: new Date().toISOString(), hashed: hash, malformed: q.malformed, findings };
  let text = JSON.stringify(bundle, null, 2) + '\n';
  if (format === 'md') {
    const md = [`# Brain plugin findings export`, '', `Exported ${bundle.exported_at}; ${findings.length} finding(s)` +
      `${hash ? ', repo names and paths hashed' : ''}${q.malformed ? `, ${q.malformed} malformed line(s) not exported` : ''}.`];
    for (const f of findings) {
      md.push('', `## ${f.class} in ${f.repo}`, '', `- Fingerprint: ${f.fingerprint}`, `- Count: ${f.count}`,
        `- First seen: ${f.first_seen}`, `- Last seen: ${f.last_seen}`, `- Plugin version: ${f.plugin_version}`, `- Evidence: ${f.evidence}`);
    }
    text = md.join('\n') + '\n';
  }
  if (!file) return process.stdout.write(text);
  writeFileSync(file, text); // throws before anything is cleared
  out({ state: 'exported', out: file, exported: findings.length,
    cleared: clear ? removeLines(new Set(findings.map(f => f.fingerprint))).removed : 0 });
}

const v = (x) => (x === undefined || x === null || x === '' ? 'unknown' : String(x));

function searchFor(t, f) {
  return t.type === 'jira'
    ? { jql: `project = ${t.project} AND labels = ${f.fingerprint} AND statusCategory != Done` }
    : { team: t.team, label: f.fingerprint };
}

function createFor(t, f) {
  const description = [
    'Auto-filed by the brain plugin findings drain (bin/drain-findings.mjs, /brain:save).',
    '',
    `Class: ${v(f.class)}`,
    `Repo: ${v(f.repo)}`,
    `Fingerprint: ${f.fingerprint}`,
    `Evidence: ${v(f.evidence)}`,
    `Count: ${v(f.count)}`,
    `First seen: ${v(f.first_seen)}`,
    `Last seen: ${v(f.last_seen)}`,
    `Plugin version: ${v(f.plugin_version)}`,
  ].join('\n');
  const where = t.type === 'jira' ? { project: t.project } : { team: t.team };
  return { action: 'create', fingerprint: f.fingerprint, ...where, title: `[brain-autofiled] ${v(f.class)} in ${v(f.repo)}`, description, labels: [...LABELS, f.fingerprint] };
}

function commentFor(key, f) {
  return { action: 'comment', fingerprint: f.fingerprint, key,
    body: `seen again: ${v(f.count)}x, last ${v(f.last_seen)}, evidence: ${v(f.evidence)}, Plugin version: ${v(f.plugin_version)}` };
}

const q = readQueue();
if (verb === 'search' || verb === 'plan') {
  const { state, tracker, from } = q.findings.length ? readTracker() : { state: 'empty', tracker: null };
  if (state !== 'ready') { out({ state, tracker, from, queued: q.findings.length, malformed: q.malformed }); process.exit(0); }
  if (verb === 'search') {
    out({ state, tracker, from, malformed: q.malformed, findings: q.findings.map(f => ({ fingerprint: f.fingerprint, search: searchFor(tracker, f) })) });
    process.exit(0);
  }
  const open = new Map();
  for (let i = 0; i < rest.length; i++) {
    if (rest[i] !== '--open') usage(`unexpected argument ${rest[i]}`);
    const m = /^(brain-fp-[0-9a-f-]+)=([A-Za-z0-9_-]+)$/.exec(rest[++i] || '');
    if (!m) usage('--open takes <fingerprint>=<KEY>');
    if (!q.findings.some(f => f.fingerprint === m[1])) usage(`--open ${m[1]} is not in the queue`);
    open.set(m[1], m[2]);
  }
  let created = 0;
  const actions = q.findings.map(f => {
    if (open.has(f.fingerprint)) return commentFor(open.get(f.fingerprint), f);
    if (created >= CAP) return { action: 'held', fingerprint: f.fingerprint, reason: 'cap' };
    created++;
    return createFor(tracker, f);
  });
  out({ state, tracker, from, cap: CAP, malformed: q.malformed, actions });
} else if (verb === 'done') {
  if (!rest.length) usage('done takes one or more fingerprints');
  out({ state: 'drained', ...removeLines(new Set(rest)) });
} else if (verb === 'export') {
  exportBundle(rest);
} else {
  usage('usage: drain-findings.mjs search | plan [--open <fingerprint>=<KEY> ...] | done <fingerprint> ... | export [--format md|json] [--hash] [--out <file>] [--clear]');
}
