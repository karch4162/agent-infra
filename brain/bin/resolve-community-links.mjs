#!/usr/bin/env node
// resolve-community-links.mjs — /brain:verify's resolver for dead [[_COMMUNITY_*]] links (INNOV-519).
//
// A mirror rebuild re-clusters communities, so a hand-written link to a community
// name dies when that community is renamed, split or leaves the graph. Verify
// used to dispatch one subagent per dead link to do a member count. Nothing in
// that needs a model, and a vault with hundreds of them spent its whole --max
// budget there. This does the count, and applies the edits a person approves.
//
// Usage (vault = --vault, else the project binding, else $BRAIN_ROOT, else $CLAUDE_PROJECT_DIR, else cwd):
//   node resolve-community-links.mjs resolve <queue.jsonl>
//   node resolve-community-links.mjs apply <verdicts.jsonl> [--dry-run]
//
// <queue.jsonl> is `verify-findings.mjs queue` output. Only its dead-link items
// with a `_COMMUNITY_` target that are not carried are judged; the rest are ignored.
//
// resolve — one verdict per item, in the shape `verify-findings.mjs record` takes:
//   {note, kind: "dead-link", target, verdict, replacement?, replacements?, reason,
//    evidence: {tier, repo, versions, overlap: [{stub, shared, of}], cited: [...]}}
//   The old community is the stub that answered to the name, by filename or by
//   an `aliases:` entry, as it stood each time the name died: the commit where
//   it left a stub and no other stub of that mirror took it. Nightly drift
//   while the name was alive is not a version. Read from vault git history with
//   --no-renames (a stub git records as renamed is otherwise missed, INNOV-517).
//   Its members are compared with the current stubs of the same mirror.
//   1. found   — one current stub holds more than half of the newest version's
//                members, and no earlier version has its majority in another stub.
//   2. split   — no single successor. `replacements` (1 to 3) are current stubs
//                that pass BOTH tests: the note cites code in them (its `source:`
//                paths and backticked paths and identifiers, looked up in the
//                mirror's graph.json), and they hold a member of the newest
//                version. One cited identifier alone is not enough; a cited
//                file is. When the note cites nothing in that graph, 2 or 3
//                stubs that together hold 90% of the old members are used.
//   3. removed — no member of any version is in a current stub of the mirror and nothing
//                the note cites is in any mirror's graph: the link is dropped.
//   none       — everything else, with the reason. Always `none`: a name with
//                history in two mirrors, a replacement name two mirrors share
//                (a [[link]] resolves by basename alone), past versions that
//                point at different stubs (the label was reused), a link
//                followed by a note in parentheses (it describes the OLD
//                community), and for split/removed a link outside the `Code:` line.
//
// apply — applies found / split / removed verdicts (other lines are ignored).
//   found rewrites the link text wherever it is. split and removed edit the
//   `Code:` line only: other links, their order and trailing text stay, a
//   replacement already on the line is not repeated, and a `Code:` line left
//   with nothing reads `Code: none (the code this note cites is outside the
//   graph)`. Line endings are untouched. A replacement must be a current
//   stub, and not a split stub (INNOV-524).
//   Any refusal refuses the whole batch and writes nothing. Prints APPLIED (or
//   PROPOSED with --dry-run) and `- `/`+ ` for each changed line.
//
// ponytail: every past stub version is read in one `git cat-file --batch`, held
// in memory (about 3 KB a version). Stream it if a vault's stub history outgrows
// the 1 GB buffer.
//
// Pure Node, no deps.

import { readFileSync, writeFileSync, existsSync, readdirSync } from 'node:fs';
import { join, basename } from 'node:path';
import { spawnSync } from 'node:child_process';
import { scriptVault } from './lib/vault.mjs';

const PREFIX = '_COMMUNITY_';
const NONE_LINE = ' none (the code this note cites is outside the graph)';
const STUB_PATH = /^graphify\/([^/]+)\/communities\/([^/]+)\.md$/;
const NOTE_PATH = /^wiki\/[^\\]+\.md$/;
const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const lf = (s) => s.replace(/\r\n/g, '\n');

function stubOf(text) {
  const fm = (lf(text).match(/^---\n([\s\S]*?)\n---/) || [])[1] || '';
  const unquote = (s) => {
    const t = s.trim();
    if (t.startsWith('"')) { try { return JSON.parse(t); } catch { /* fall through */ } }
    return t.replace(/^["']|["']$/g, '');
  };
  const list = (key) => {
    const m = fm.match(new RegExp(`^${key}:[ \\t]*\\n((?:[ \\t]+-.*\\n?)*)`, 'm'));
    return m ? [...m[1].matchAll(/^[ \t]+-[ \t]*(.*)$/gm)].map((x) => unquote(x[1])) : [];
  };
  const ids = (fm.match(/^community_ids:[ \t]*\[(.*)\]/m) || [])[1] || '';
  // `split` marks a split stub (INNOV-524): the old members of a community that is
  // gone. Kept apart from `members`, so it never counts as holding any.
  return { aliases: list('aliases'), members: new Set(list('members')), split: new Set(list('split_members')), ids: ids.split(',').map((s) => s.trim()).filter(Boolean) };
}

// repo -> Map(stub basename -> {aliases, members, ids}), from the working tree.
function currentStubs(vault) {
  const out = new Map();
  const g = join(vault, 'graphify');
  if (!existsSync(g)) return out;
  for (const repo of readdirSync(g)) {
    const dir = join(g, repo, 'communities');
    if (!existsSync(dir)) continue;
    const stubs = new Map();
    for (const f of readdirSync(dir)) if (f.endsWith('.md')) stubs.set(basename(f, '.md'), stubOf(readFileSync(join(dir, f), 'utf8')));
    out.set(repo, stubs);
  }
  return out;
}

// name -> repo -> [{ct, members}] : the stub that answered to each of `targets`
// at every point the name died, newest first. A name dies in a commit that takes
// it off a stub (the file is deleted, or its `aliases:` entry goes) and puts it
// on no other stub of that mirror. Night-to-night drift while the name lives is
// not a version: only its last state says what the name meant when links broke.
function pastVersions(vault, targets) {
  const git = (args, input) => {
    const r = spawnSync('git', ['-C', vault, ...args], { input, maxBuffer: 2 ** 30 });
    if (r.status !== 0) throw new Error(`git ${args[0]} failed: ${String(r.stderr || r.error).trim()}`);
    return r.stdout;
  };
  // -z: stub names hold spaces, & and '. --no-renames: a rename is a delete plus an add.
  const tokens = git(['log', '--no-renames', '--raw', '--no-abbrev', '-z', '--format=@%ct', '--', 'graphify']).toString('utf8').split('\0');
  const commits = []; // newest first: {ct, changes: [{repo, name, before, after}]}
  for (let i = 0; i < tokens.length; i++) {
    const t = tokens[i].replace(/^\n+/, '');
    if (t.startsWith('@')) { commits.push({ ct: Number(t.slice(1)), changes: [] }); continue; }
    if (!t.startsWith(':') || !commits.length) continue;
    const [, , before, after] = t.split(' ');
    const m = STUB_PATH.exec(tokens[++i] || '');
    if (m) commits[commits.length - 1].changes.push({ repo: m[1], name: m[2], before, after });
  }
  const gone = /^0+$/;
  const blobs = [...new Set(commits.flatMap((c) => c.changes.flatMap((x) => [x.before, x.after])).filter((b) => !gone.test(b)))];
  const parsed = new Map();
  if (blobs.length) {
    const out = git(['cat-file', '--batch'], `${blobs.join('\n')}\n`);
    let p = 0;
    for (const b of blobs) {
      const e = out.indexOf(10, p);
      const [, type, size] = out.toString('latin1', p, e).split(' ');
      if (type !== 'blob') { p = e + 1; continue; }
      parsed.set(b, stubOf(out.toString('utf8', e + 1, e + 1 + Number(size))));
      p = e + 2 + Number(size);
    }
  }
  const namesOf = (x, blob) => (parsed.has(blob) ? [x.name, ...parsed.get(blob).aliases] : []);
  const versions = new Map();
  const seen = new Set();
  for (const c of commits) {
    const alive = new Set(c.changes.flatMap((x) => namesOf(x, x.after).map((n) => `${x.repo}\0${n}`)));
    for (const x of c.changes) for (const name of namesOf(x, x.before)) {
      if (!targets.has(name) || alive.has(`${x.repo}\0${name}`)) continue;
      const was = parsed.get(x.before);
      const members = was.members.size ? was.members : was.split;
      const key = `${name}\0${x.repo}\0${[...members].sort().join('\n')}`;
      if (seen.has(key)) continue;
      seen.add(key);
      if (!versions.has(name)) versions.set(name, new Map());
      const byRepo = versions.get(name);
      if (!byRepo.has(x.repo)) byRepo.set(x.repo, []);
      byRepo.get(x.repo).push({ ct: c.ct, members });
    }
  }
  for (const byRepo of versions.values()) for (const list of byRepo.values()) list.sort((a, b) => b.ct - a.ct);
  return versions;
}

// What a note cites: `source:` paths plus backticked paths and identifiers.
function citedIn(text) {
  const t = lf(text);
  const fm = (t.match(/^---\n([\s\S]*?)\n---/) || [])[1] || '';
  const paths = new Set(), symbols = new Set();
  const clean = (s) => s.replace(/\\/g, '/').replace(/^\.\//, '').replace(/[#:(].*$/, '').replace(/[.,;]+$/, '');
  const isPath = (s) => /^[\w@.\-/]+$/.test(s) && (s.includes('/') || /\.[A-Za-z]\w{0,5}$/.test(s));
  for (const tok of ((fm.match(/^source:[ \t]*(.*)$/m) || [])[1] || '').split(/[\s,;]+/)) {
    const p = clean(tok);
    if (isPath(p)) paths.add(p);
  }
  for (const m of t.slice(fm.length).matchAll(/`([^`\n]+)`/g)) {
    const raw = m[1].trim();
    if (/\s/.test(raw)) continue; // a command or a phrase, not a reference
    const p = clean(raw);
    if (isPath(p)) { paths.add(p); continue; }
    for (const s of raw.split('#')) {
      const id = s.replace(/\(\)$/, '').replace(/^\./, '');
      if (/^[A-Za-z_$][\w$]{2,}$/.test(id)) symbols.add(id);
    }
  }
  return { paths: [...paths], symbols: [...symbols] };
}

// A mirror's graph.json as lookups: file suffix -> files, symbol -> communities.
function graphOf(vault, repo) {
  const file = join(vault, 'graphify', repo, 'graph.json');
  const g = { suffix: new Map(), files: new Map(), labels: new Map() };
  if (!existsSync(file)) return g;
  let nodes;
  try { nodes = JSON.parse(readFileSync(file, 'utf8')).nodes || []; } catch { return g; }
  for (const n of nodes) {
    if (n?.community === undefined || n.community === null) continue;
    const c = String(n.community);
    if (typeof n.source_file === 'string' && n.source_file) {
      const f = n.source_file.replace(/\\/g, '/');
      if (!g.files.has(f)) {
        g.files.set(f, new Map());
        const parts = f.split('/');
        for (let i = 0; i < parts.length; i++) {
          const s = parts.slice(i).join('/');
          if (!g.suffix.has(s)) g.suffix.set(s, new Set());
          g.suffix.get(s).add(f);
        }
      }
      g.files.get(f).set(c, (g.files.get(f).get(c) || 0) + 1);
    }
    if (typeof n.label === 'string') {
      const l = n.label.trim().replace(/\(\)$/, '').replace(/^\./, '');
      if (!g.labels.has(l)) g.labels.set(l, new Map());
      g.labels.get(l).set(c, (g.labels.get(l).get(c) || 0) + 1);
    }
  }
  return g;
}

// The one graph file a cited path means, or null. `any` (tier 3's veto) also
// counts a path several files could answer to.
function fileFor(g, path, any = false) {
  const hit = g.suffix.get(path); // the path as cited: whole, or a tail of one file
  if (hit) return hit.size === 1 ? [...hit][0] : (any ? [...hit][0] : null);
  const parts = path.split('/'); // cited from above the mirror's scan root
  for (let i = 1; i < parts.length; i++) {
    const tail = parts.slice(i).join('/');
    if (g.files.has(tail)) return tail;
  }
  return null;
}

// community id -> matched node count for what the note cites, with `file` set
// when a cited file (not only a symbol) landed there.
function citedCommunities(g, cited) {
  const hits = new Map();
  const add = (c, n, file) => {
    const h = hits.get(c) || { n: 0, file: false };
    hits.set(c, { n: h.n + n, file: h.file || file });
  };
  for (const p of cited.paths) {
    const f = fileFor(g, p);
    if (f) for (const [c, n] of g.files.get(f)) add(c, n, true);
  }
  for (const s of cited.symbols) {
    const cs = g.labels.get(s);
    if (cs && cs.size <= 3) for (const [c, n] of cs) add(c, n, false); // a name in many communities says nothing
  }
  return hits;
}

const citesAnything = (g, cited) => cited.paths.some((p) => fileFor(g, p, true)) || cited.symbols.some((s) => g.labels.has(s));

const linkRe = (target, flags = 'g') => new RegExp(`\\[\\[${esc(target)}(?:[|#][^\\]]*)?\\]\\]`, flags);
const isCodeLine = (line) => /^Code:/.test(line);

function resolveAll(vault, items) {
  const stubs = currentStubs(vault);
  const versions = pastVersions(vault, new Set(items.map((i) => i.target)));
  // Which mirrors have a stub file by each name: a [[link]] resolves by basename
  // alone, so a name two mirrors share cannot say which community it means.
  const reposOfName = new Map();
  for (const [repo, byName] of stubs) for (const name of byName.keys()) {
    if (!reposOfName.has(name)) reposOfName.set(name, new Set());
    reposOfName.get(name).add(repo);
  }
  const shared = (name) => (reposOfName.get(name)?.size || 0) > 1;
  const graphs = new Map();
  const graph = (repo) => { if (!graphs.has(repo)) graphs.set(repo, graphOf(vault, repo)); return graphs.get(repo); };

  return items.map((item) => {
    const base = { note: item.note, kind: 'dead-link', target: item.target };
    const none = (reason, evidence = null) => ({ ...base, verdict: 'none', reason, evidence });
    const byRepo = versions.get(item.target);
    if (!byRepo) return none('no stub or alias with this name in vault git history');
    if (byRepo.size > 1) return none(`the old name existed in ${byRepo.size} mirrors (${[...byRepo.keys()].sort().join(', ')})`);
    const [repo, all] = [...byRepo][0];
    const vers = all.filter((v) => v.members.size);
    if (!vers.length) return none('the old stub listed no members', { repo, versions: all.length });
    const now = stubs.get(repo) || new Map();
    const overlap = (members) => [...now].map(([stub, s]) => ({ stub, shared: [...members].filter((m) => s.members.has(m)).length, of: members.size }))
      .filter((o) => o.shared).sort((a, b) => b.shared - a.shared || (a.stub < b.stub ? -1 : 1));
    const newest = overlap(vers[0].members);
    const evidence = { repo, versions: vers.length, overlap: newest.slice(0, 3) };
    const text = readFileSync(join(vault, item.note), 'utf8');
    const lines = lf(text).split('\n').filter((l) => linkRe(item.target, '').test(l));
    const annotated = new RegExp(`${linkRe(item.target, '').source}[ \\t]*\\(`).test(lf(text));
    const ANNOTATED = 'the link is followed by a note in parentheses that describes the old community';

    // 1. one successor
    const winners = new Map(); // stub -> versions it holds a majority of
    for (const v of vers) for (const o of overlap(v.members)) if (o.shared * 2 > o.of) winners.set(o.stub, (winners.get(o.stub) || 0) + 1);
    if (winners.size > 1) {
      return none(`past versions of this name point at different communities: ${[...winners].map(([s, n]) => `${s} (${n})`).join(', ')}`, evidence);
    }
    const majority = newest.filter((o) => o.shared * 2 > o.of);
    if (majority.length === 1) {
      const to = majority[0].stub;
      if (shared(to)) return none(`${to} holds ${majority[0].shared} of ${majority[0].of} old members, but ${[...reposOfName.get(to)].sort().join(' and ')} both have a community by that name`, evidence);
      if (annotated) return none(ANNOTATED, evidence);
      return { ...base, verdict: 'found', replacement: to, reason: `${to} holds ${majority[0].shared} of the old stub's ${majority[0].of} members`, evidence: { tier: 1, ...evidence } };
    }

    // 2 and 3 edit the Code: line, so the link has to be there and nowhere else.
    const held = new Set(newest.map((o) => o.stub));
    const anyHeld = vers.some((v) => overlap(v.members).length); // tier 3 needs every version gone
    const cited = citedIn(text);
    const g = graph(repo);
    const hits = citedCommunities(g, cited);
    const best = newest[0] ? `best ${newest[0].stub} ${newest[0].shared}/${newest[0].of}` : 'no member is in a current stub';
    const editable = () => (!lines.every(isCodeLine) ? 'the link is outside the Code: line' : annotated ? ANNOTATED : null);

    // 2. split: the note cites code in the stub AND the stub holds old members
    const stubOfCommunity = new Map();
    for (const [stub, s] of now) for (const id of s.ids) stubOfCommunity.set(id, stub);
    const byStub = new Map();
    for (const [c, h] of hits) {
      const stub = stubOfCommunity.get(c);
      if (!stub) continue;
      const cur = byStub.get(stub) || { n: 0, file: false };
      byStub.set(stub, { n: cur.n + h.n, file: cur.file || h.file });
    }
    let to = [...byStub].filter(([stub, h]) => held.has(stub) && !shared(stub) && (h.file || h.n > 1))
      .sort((a, b) => b[1].n - a[1].n || (a[0] < b[0] ? -1 : 1)).slice(0, 3).map(([stub]) => stub);
    let how = `the note cites code in ${to.join(', ')}, which hold members of the old community`;
    if (!to.length && !hits.size) { // nothing cited is in this graph: are the old members concentrated?
      const of = vers[0].members.size;
      for (const k of [2, 3]) {
        const top = newest.slice(0, k);
        const covered = new Set(top.flatMap((o) => [...vers[0].members].filter((m) => now.get(o.stub).members.has(m))));
        if (top.length === k && covered.size >= 0.9 * of && !top.some((o) => shared(o.stub))) {
          to = top.map((o) => o.stub);
          how = `${top.map((o) => `${o.stub} (${o.shared})`).join(' + ')} together hold ${covered.size} of the old stub's ${of} members`;
          break;
        }
      }
    }
    if (to.length) {
      const why = editable();
      if (why) return none(why, evidence);
      return { ...base, verdict: 'split', replacements: to, reason: how, evidence: { tier: 2, ...evidence, cited: [...cited.paths, ...cited.symbols].slice(0, 8) } };
    }

    // 3. gone: no old member anywhere in the mirror, and the note cites nothing in any graph
    if (!anyHeld) {
      const citedRepo = [...new Set([repo, ...stubs.keys()])].find((r) => citesAnything(graph(r), cited));
      if (citedRepo) return none(`no old member is in a current stub, but the note cites code in the ${citedRepo} graph`, evidence);
      const why = editable();
      if (why) return none(why, evidence);
      return { ...base, verdict: 'removed', reason: 'no old member is in a current stub and nothing the note cites is in a graph', evidence: { tier: 3, ...evidence } };
    }
    return none(`the old members are split with no majority (${best}), and the note cites no code in a community that holds them`, evidence);
  });
}

// One Code: line with the dead link dropped. The separators it leaves behind go
// too, and so does a `·` group left as a bare label ("KDS"): it points at nothing.
function dropLink(line, target) {
  const tidy = (s) => s.replace(linkRe(target), '').replace(/[ \t]{2,}/g, ' ')
    .replace(/([ \t]*,)(?:[ \t]*,)+/g, '$1').replace(/^[ \t]*,[ \t]*/, '').replace(/[ \t]*,[ \t]*$/, '');
  const groups = [];
  for (const seg of line.slice('Code:'.length).split('·')) {
    if (!linkRe(target, '').test(seg)) { groups.push(seg.trim()); continue; }
    const rest = tidy(seg).trim();
    if (rest.includes('[[') || !/^[\w./-]*$/.test(rest)) groups.push(rest);
  }
  return `Code:${groups.length ? ` ${groups.join(' · ')}` : ''}`;
}

function applyAll(vault, verdicts, dryRun) {
  const stubs = currentStubs(vault);
  const count = new Map();
  const splitStubs = new Set();
  for (const byName of stubs.values()) for (const [name, s] of byName) {
    count.set(name, (count.get(name) || 0) + 1);
    if (s.split.size) splitStubs.add(name);
  }
  const refused = [], report = [], writes = new Map();
  const byNote = new Map();
  for (const v of verdicts) {
    if (!['found', 'split', 'removed'].includes(v?.verdict)) continue;
    if (!byNote.has(v.note)) byNote.set(v.note, []);
    byNote.get(v.note).push(v);
  }
  for (const [note, vs] of byNote) {
    const refuse = (v, why) => refused.push(`REFUSED ${note}: [[${v.target}]]: ${why}`);
    if (typeof note !== 'string' || !NOTE_PATH.test(note) || note.split('/').includes('..') || note.startsWith('wiki/_drafts/') || !existsSync(join(vault, note))) {
      refused.push(`REFUSED ${note}: not a trusted note in this vault`);
      continue;
    }
    const before = readFileSync(join(vault, note), 'utf8');
    const lines = before.split(/(?<=\n)/);
    for (const v of vs) {
      const to = v.verdict === 'found' ? [v.replacement] : v.verdict === 'split' ? v.replacements : [];
      if (typeof v.target !== 'string' || !v.target.startsWith(PREFIX)) { refuse(v, 'not a community link'); continue; }
      if (v.verdict !== 'removed' && !(Array.isArray(to) && to.length && to.every((r) => typeof r === 'string'))) { refuse(v, 'no replacement'); continue; }
      const bad = to.find((r) => count.get(r) !== 1);
      if (bad) { refuse(v, `${bad} is not the name of exactly one current stub`); continue; }
      const gone = to.find((r) => splitStubs.has(r));
      if (gone) { refuse(v, `${gone} is a split stub, not a live community`); continue; }
      const at = lines.map((l, i) => (linkRe(v.target, '').test(l) ? i : -1)).filter((i) => i >= 0);
      if (!at.length) { refuse(v, 'the note no longer has this link'); continue; }
      if (v.verdict !== 'found' && !at.every((i) => isCodeLine(lines[i]))) { refuse(v, 'the link is outside the Code: line'); continue; }
      for (const i of at) {
        const [, content, eol] = lines[i].match(/^([^\r\n]*)(\r?\n?)$/);
        let next;
        if (!isCodeLine(content)) next = content.replace(linkRe(v.target), (m) => m.replace(v.target, to[0]));
        else {
          const fresh = to.filter((r) => !linkRe(r, '').test(content));
          if (v.verdict === 'found' && fresh.length) next = content.replace(linkRe(v.target), (m) => m.replace(v.target, to[0]));
          else if (fresh.length) next = content.replace(linkRe(v.target, ''), fresh.map((r) => `[[${r}]]`).join(' ')).replace(linkRe(v.target), '');
          else next = dropLink(content, v.target);
          if (next === 'Code:') next = v.verdict === 'removed' ? `Code:${NONE_LINE}` : content;
        }
        if (next !== content) report.push(`${dryRun ? 'PROPOSED' : 'APPLIED'} ${note}: [[${v.target}]] ${v.verdict}`, `- ${content}`, `+ ${next}`);
        lines[i] = next + eol;
      }
    }
    if (lines.join('') !== before) writes.set(note, lines.join(''));
  }
  if (refused.length) return { ok: false, out: [...refused, 'refused, nothing written'] };
  if (!dryRun) for (const [note, text] of writes) writeFileSync(join(vault, note), text);
  return { ok: true, out: report };
}

function main(argv) {
  const val = (flag) => (argv.indexOf(flag) >= 0 ? argv[argv.indexOf(flag) + 1] : undefined);
  const vault = val('--vault') || scriptVault();
  const [mode, file] = argv.filter((a, i) => !a.startsWith('--') && !argv[i - 1]?.startsWith('--vault'));
  const die = (msg) => { process.stderr.write(`resolve-community-links: ${msg}\n`); process.exit(1); };
  if (!file || (mode !== 'resolve' && mode !== 'apply')) die('usage: resolve <queue.jsonl> | apply <verdicts.jsonl> [--dry-run]');
  let rows;
  try { rows = readFileSync(file, 'utf8').split(/\r?\n/).filter((l) => l.trim()).map((l) => JSON.parse(l)); } catch (e) { die(`${file}: ${e.message}`); }

  if (mode === 'resolve') {
    const items = rows.filter((r) => r.kind === 'dead-link' && !r.carried && typeof r.target === 'string' && r.target.startsWith(PREFIX) &&
      typeof r.note === 'string' && NOTE_PATH.test(r.note) && !r.note.split('/').includes('..') && existsSync(join(vault, r.note)));
    let verdicts;
    try { verdicts = items.length ? resolveAll(vault, items) : []; } catch (e) { die(e.message); }
    for (const v of verdicts) console.log(JSON.stringify(v));
    return;
  }
  const { ok, out } = applyAll(vault, rows, argv.includes('--dry-run'));
  for (const l of out) console.log(l);
  if (!ok) process.exit(1);
}

main(process.argv.slice(2));
