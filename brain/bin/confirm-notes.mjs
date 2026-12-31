#!/usr/bin/env node
// confirm-notes.mjs — /brain:verify --confirm: write a person's answers about notes code cannot check (INNOV-523).
//
// `last_verified` means "re-checked against source", and an agent never bumps it
// without reading the code. Some notes have no code to read: the source is a URL,
// prose, or declared untracked. For those, and only those, a person's explicit
// answer is the check. This applies it.
//
// Usage (vault = --vault, else the project binding, else $BRAIN_ROOT, else $CLAUDE_PROJECT_DIR, else cwd):
//   node confirm-notes.mjs <answers.jsonl> --by <github-handle> [--dry-run]
//
// One answer per line:
//   {note, answer: "still-true"}      last_verified → today, confidence low → medium,
//                                     confirmed_by / confirmed_on set
//   {note, answer: "no-longer-true", status: "superseded"|"falsified", reason}
//                                     the edit verify makes for a contradicted claim:
//                                     status:, and one line under the frontmatter
//   {note, answer: "unsure"}          nothing; the note stays listed
//
// Refused, and then nothing at all is written: BRAIN_UNATTENDED=1 (nobody is there
// to answer), a --by that is not in brain.json's `people` (when it has the list), a
// malformed answer, and any note that is not in the `person` class. The class is
// worked out here from the note, never taken from the answer: this is the one bump
// with no code read, so it must not reach a note code can check, or one whose
// source only needs a clone, a fetch or a re-anchor.
//
// A script cannot prove a person answered. The skill asks, and the PR is the
// last check.
//
// Pure Node, no deps.

import { readFileSync, writeFileSync, existsSync, realpathSync } from 'node:fs';
import { join, relative } from 'node:path';
import { buildAnchorContext, parseFrontmatter, enumValue, noteCheck } from './anchors.mjs';
import { scriptVault } from './lib/vault.mjs';

const argv = process.argv.slice(2);
const val = (flag) => (argv.indexOf(flag) >= 0 ? argv[argv.indexOf(flag) + 1] : undefined);
const vault = val('--vault') || scriptVault();
const dry = argv.includes('--dry-run');
const [file] = argv.filter((a, i) => !a.startsWith('--') && !['--vault', '--by'].includes(argv[i - 1]));
const by = val('--by');
const die = (msg) => { process.stderr.write(`CONFIRM: REFUSED - ${msg}\n`); process.exit(1); };

if (process.env.BRAIN_UNATTENDED === '1') die('unattended session (BRAIN_UNATTENDED=1): only a person can confirm these notes');
if (!file) die('usage: confirm-notes.mjs <answers.jsonl> --by <github-handle> [--dry-run]');
if (!/^[A-Za-z0-9][A-Za-z0-9-]*$/.test(by || '')) die('--by must be the GitHub handle of the person who answered');
let people = null;
try { people = JSON.parse(readFileSync(join(vault, 'brain.json'), 'utf8')).people; } catch {}
if (Array.isArray(people) && people.length && !people.includes(by)) die(`--by ${by} is not in brain.json people (${people.join(', ')})`);

const d = new Date();
const today = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const FM = /^---\r?\n[\s\S]*?\r?\n---(?=\r?\n|$)/;

// Set one flat frontmatter field: replace its value (a trailing comment stays), else
// add it on the line after `after`. Replacers are functions: a value may hold `$&`.
function setField(fm, key, value, after) {
  const line = new RegExp(`^(${key}:)[ \\t]*[^\\r\\n]*?([ \\t]+#[^\\r\\n]*)?(?=\\r?$)`, 'm');
  if (line.test(fm)) return fm.replace(line, (_, k, comment) => `${k} ${value}${comment || ''}`);
  return fm.replace(new RegExp(`^${after}:[^\\r\\n]*(\\r?\\n)`, 'm'), (m, eol) => `${m}${key}: ${value}${eol}`);
}

const FIX = 'its source needs a repair, not a confirmation';
const ctx = buildAnchorContext(vault);
const seen = new Set();
const errors = [], writes = [], report = [];

readFileSync(file, 'utf8').split(/\r?\n/).forEach((l, i) => {
  if (!l.trim()) return;
  let a;
  try { a = JSON.parse(l); } catch { errors.push(`line ${i + 1}: not JSON`); return; }
  const note = a?.note;
  const refuse = (why) => errors.push(`${typeof note === 'string' ? note : `line ${i + 1}`}: ${why}`);
  if (typeof note !== 'string' || !/^wiki\/[^\\]+\.md$/.test(note) || note.split('/').includes('..')) return refuse('not a wiki/ note path');
  if (note.startsWith('wiki/_drafts/')) return refuse('a draft (/brain:promote owns drafts)');
  if (!existsSync(join(vault, note))) return refuse('no such note');
  // The answer must name the note by its real path: a `./`, a case variant or a
  // symlink would slip past the draft and answered-twice checks, or write outside.
  const real = relative(realpathSync.native(vault), realpathSync.native(join(vault, note))).replace(/\\/g, '/');
  if (real !== note) return refuse('not a wiki/ note path (it resolves elsewhere)');
  if (seen.has(note)) return refuse('answered twice');
  seen.add(note);

  const text = readFileSync(join(vault, note), 'utf8');
  const head = text.match(FM)?.[0];
  const fields = parseFrontmatter(text);
  if (!head || !fields.last_verified) return refuse('no last_verified line');
  const status = enumValue(fields.status ?? '');
  if (status === 'superseded' || status === 'falsified') return refuse(`already status: ${status}`);
  const c = noteCheck(ctx, note, fields);
  if (c.check === 'code') return refuse('code can check this note; /brain:verify does');
  if (c.check === 'fix') return refuse(`${FIX} (${c.reason})`);

  if (a.answer === 'unsure') { report.push(`UNCHANGED ${note} (unsure)`); return; }
  let fm = head, line = '';
  if (a.answer === 'still-true') {
    const low = enumValue(fields.confidence ?? '') === 'low';
    fm = setField(fm, 'last_verified', today);
    // confirmed_on goes in first, so confirmed_by lands above it.
    fm = setField(fm, 'confirmed_on', today, 'last_verified');
    fm = setField(fm, 'confirmed_by', by, 'last_verified');
    if (low) fm = setField(fm, 'confidence', 'medium');
    report.push(`CONFIRMED ${note} last_verified ${fields.last_verified} → ${today} by ${by}${low ? ', confidence low → medium' : ''}`);
  } else if (a.answer === 'no-longer-true') {
    if (a.status !== 'superseded' && a.status !== 'falsified') return refuse('no-longer-true needs status superseded or falsified');
    if (typeof a.reason !== 'string' || !a.reason.trim() || /[\r\n]/.test(a.reason)) return refuse('no-longer-true needs a one-line reason');
    fm = setField(fm, 'status', a.status, 'last_verified');
    line = `${head.includes('\r\n') ? '\r\n' : '\n'}> **Status (${today}, /brain:verify):** ${a.status}: ${a.reason.trim()}`;
    report.push(`MARKED ${note} status: ${a.status}`);
  } else return refuse(`answer ${JSON.stringify(a.answer)} is not still-true, no-longer-true or unsure`);
  writes.push([join(vault, note), fm + line + text.slice(head.length)]);
});

if (errors.length) die(`nothing written:\n  ${errors.join('\n  ')}`);
if (!dry) for (const [path, text] of writes) writeFileSync(path, text);
console.log(`CONFIRM: ${writes.length} note(s) ${dry ? 'would change' : 'changed'}, ${report.length - writes.length} unsure`);
for (const l of report) console.log(l);
