#!/usr/bin/env node
// prune-deleted-notes.mjs — drop deleted wiki notes from the committed concept
// graph so /brain:save step 5c can run a narrowed --update instead of a full
// rebuild (INNOV-504).
//
// WHY THIS EXISTS. graphify's --update cannot drop a deleted note's nodes: its
// shrink guard (#479) compares the new graph with graph.json ON DISK and refuses
// the smaller one (INNOV-351/393). So 5c used to `rm graph.json` and do a full
// build whenever a note was deleted, and a full build re-extracts every note
// missing from THIS machine's semantic cache (gitignored, per machine). Every
// /brain:promote deletes drafts, so the next saver on another machine paid for
// hundreds of extractions of notes already in the committed graph.
//
// The committed graph carries source_file on every node, edge and hyperedge, so
// the deleted notes' contribution can be removed exactly, before graphify runs.
// The shrink guard then compares against the pruned baseline and passes without
// --force. The rule mirrors graphify's own prune (build_merge, prune_sources):
//   nodes       whose source_file is a deleted note
//   links       whose source_file is a deleted note, or with a pruned endpoint
//   hyperedges  whose source_file is a deleted note; survivors lose pruned
//               members, and one left with no member is dropped (graphify's
//               build_from_json keeps a single-member hyperedge, #1916)
// in both copies graphify writes (top-level `hyperedges` and `graph.hyperedges`).
// ponytail: graphify also drops source_file-less nodes the prune leaves isolated;
// every node in a wiki graph carries a source_file, so that pass is not mirrored.
//
// The deleted notes also leave graphify-out/manifest.json. Left in, graphify's
// detect_incremental would list them again and build_merge would prune them a
// second time; finding nothing, it guesses a new scan root by suffix-matching
// (#2446), and a deleted wiki/_drafts/x.md then matches a live wiki/x.md and
// prunes it. Out of the manifest, a deletion-only update with no mtime skew stops
// at "Nothing to update"; 5c continues with graphify's deletion-only branch.
//
// Paths: changed-wiki-notes.sh prints vault-relative `wiki/x.md`; the graph's
// source_file is relative to graphify's scan root, wiki/ (`x.md`), or absolute.
//
// Usage:
//   BRAIN_ROOT=<vault> node prune-deleted-notes.mjs [--dry-run]   # from the vault root also works
// No --vault flag: the portable dispatcher (core/runtime.mjs) sets BRAIN_ROOT to the
// vault it holds the write lock on, and a caller-supplied path must not move the writes.
//
// Contract (save/SKILL.md step 5c and tests/prune-deleted-notes.test.mjs):
//   exit 0 "PRUNE: OK - pruned N deleted note(s), M node(s); E edge(s), H hyperedge(s) dropped"
//          graph.json holds no node of a deleted note and manifest.json no entry
//          for one. Run the --update. Idempotent: a re-run after a save that
//          never committed reports 0 node(s) and writes the same files.
//   exit 0 "PRUNE: NONE - no wiki note deleted since <sha>"   nothing written; run the --update.
//   exit 0 "PRUNE: FULL - <reason>"   pruning does not apply (no committed baseline,
//          meta-note nodes still in the graph, INNOV-408, or a deleted note whose
//          path matches no node); take the full build. Nothing written.
//   exit 1 "PRUNE: FAILED - <reason>" nothing written (a write that fails midway
//          puts the original bytes back). 5c restores its pre-build copy and SKIPs.
//   exit 2 usage error.
// FULL exits 0 so the portable maintenance dispatcher (core/runtime.mjs), which
// throws on any non-zero exit, hands the line back; callers branch on the line.
import { existsSync, readFileSync, renameSync, writeFileSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, isAbsolute, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isMetaNote } from './wiki-meta.mjs';
import { bashBin } from '../core/runtime.mjs';

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));

const vault = resolve(process.env.BRAIN_ROOT || process.env.CLAUDE_PROJECT_DIR || process.cwd());
let dryRun = false;
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  if (a === '--dry-run') dryRun = true;
  else {
    console.error(`usage: prune-deleted-notes.mjs [--dry-run]`);
    process.exit(2);
  }
}
const graphPath = resolve(vault, 'graphify-out/graph.json');

const out = (code, line) => { console.log(line); process.exit(code); };
const failed = (reason) => out(1, `PRUNE: FAILED - ${reason}`);

if (!existsSync(graphPath)) out(0, `PRUNE: FULL - no graphify-out/graph.json, first build`);

const git = (...args) => spawnSync('git', ['-C', vault, ...args], { encoding: 'utf8' });
if (git('rev-parse', '--is-inside-work-tree').status !== 0)
  out(0, `PRUNE: FULL - '${vault}' is not a git repo, no committed baseline`);
const last = git('log', '-1', '--format=%H', '--', 'graphify-out/graph.json').stdout.trim();
if (!last) out(0, `PRUNE: FULL - graphify-out/graph.json was never committed, no baseline`);

let raw;
let graph;
try {
  raw = readFileSync(graphPath, 'utf8');
  graph = JSON.parse(raw);
  if (!Array.isArray(graph.nodes)) throw new Error('no nodes array');
} catch (e) {
  failed(`cannot read graphify-out/graph.json: ${e.message}`);
}
const manifestPath = resolve(vault, 'graphify-out/manifest.json');
let manifestRaw = null;
let manifest = null;
if (existsSync(manifestPath)) {
  try {
    manifestRaw = readFileSync(manifestPath, 'utf8');
    manifest = JSON.parse(manifestRaw);
    if (!manifest || typeof manifest !== 'object' || Array.isArray(manifest)) throw new Error('not an object');
  } catch (e) {
    failed(`cannot read graphify-out/manifest.json: ${e.message}`);
  }
}

const key = (p) => p.split('\\').join('/');
const WIKI = resolve(vault, 'wiki');
const sfKey = (sf) => (typeof sf === 'string' && sf ? key(isAbsolute(sf) ? resolve(sf) : resolve(WIKI, sf)) : '');

// INNOV-408: meta-note nodes need the one-time full build with --force.
if (graph.nodes.some((n) => sfKey(n.source_file).startsWith(key(WIKI) + '/') && isMetaNote(sfKey(n.source_file))))
  out(0, `PRUNE: FULL - graph still holds meta-note nodes, INNOV-408 migration`);

const cwn = resolve(SCRIPT_DIR, 'changed-wiki-notes.sh');
const listed = spawnSync(bashBin(), [cwn, '--deleted', '--since', last], {
  encoding: 'utf8',
  env: { ...process.env, BRAIN_ROOT: vault },
});
if (listed.status !== 0) failed(`changed-wiki-notes.sh --deleted failed (exit ${listed.status})`);
const deleted = (listed.stdout || '').split('\n').map((l) => l.replace(/\r$/, '').trim()).filter(Boolean);
if (!deleted.length) out(0, `PRUNE: NONE - no wiki note deleted since ${last.slice(0, 12)}`);

const gone = new Set(deleted.map((p) => key(resolve(vault, p))));
const hit = (item) => gone.has(sfKey(item?.source_file));

const hits = graph.nodes.filter(hit);
const prunedIds = new Set(hits.map((n) => n.id));
// Every deleted note must match a node, or be out of the manifest already: that
// is an earlier prune whose save never committed (the git baseline has not
// moved), so re-running is a no-op, not an error. A note still in the manifest
// that matches nothing means the path spellings disagree, and pruning the rest
// would drop its manifest row and keep its nodes for good, so fall back to the
// full build, which is right whatever the spelling. No manifest: no way to tell.
const inManifest = new Set(Object.keys(manifest || {}).map((k) => key(isAbsolute(k) ? resolve(k) : resolve(vault, k))));
const matched = new Set(hits.map((n) => sfKey(n.source_file)));
const unmatched = [...gone].filter((p) => !matched.has(p) && (!manifest || inManifest.has(p)));
if (unmatched.length)
  out(0, `PRUNE: FULL - ${unmatched.length} deleted note(s) match no node's source_file ` +
    `(path spellings disagree), e.g. ${unmatched[0].slice(key(vault).length + 1)}`);

const nodes = graph.nodes.filter((n) => !prunedIds.has(n.id));
const links = (graph.links || []).filter((l) => !hit(l) && !prunedIds.has(l.source) && !prunedIds.has(l.target));
const pruneHyper = (list) => (Array.isArray(list) ? list : [])
  .filter((h) => !hit(h))
  .map((h) => (Array.isArray(h.nodes) ? { ...h, nodes: h.nodes.filter((id) => !prunedIds.has(id)) } : h))
  .filter((h) => !Array.isArray(h.nodes) || h.nodes.length > 0);

const before = { links: (graph.links || []).length, hyper: (graph.hyperedges || []).length };
const next = { ...graph, nodes };
if (graph.links) next.links = links;
if (graph.hyperedges) next.hyperedges = pruneHyper(graph.hyperedges);
if (graph.graph?.hyperedges) next.graph = { ...graph.graph, hyperedges: pruneHyper(graph.graph.hyperedges) };

const line = `PRUNE: OK - pruned ${deleted.length} deleted note(s), ${prunedIds.size} node(s); ` +
  `${before.links - links.length} edge(s), ${before.hyper - (next.hyperedges || []).length} hyperedge(s) dropped`;
if (dryRun) out(0, `${line} (dry run, nothing written)`);

// Both files are built in memory first; a write that fails midway puts the
// original bytes of both back, so a FAILED exit means nothing changed.
const writes = [];
if (manifest) {
  const kept = Object.fromEntries(Object.entries(manifest)
    .filter(([k]) => !gone.has(key(isAbsolute(k) ? resolve(k) : resolve(vault, k)))));
  writes.push([manifestPath, manifestRaw, JSON.stringify(kept, null, 2)]);
}
// The manifest goes first. A kill between the two renames then leaves the graph
// unpruned and the manifest pruned, which the next run prunes as usual; the
// other order would leave nodes gone with their manifest rows still there, which
// reads as a path-spelling mismatch (FULL) and never converges.
writes.push([graphPath, raw, JSON.stringify(next, null, 2)]);
try {
  for (const [p, , body] of writes) writeFileSync(`${p}.prune-tmp`, body, 'utf8');
  for (const [p] of writes) renameSync(`${p}.prune-tmp`, p);
} catch (e) {
  for (const [p, orig] of writes) {
    try { rmSync(`${p}.prune-tmp`, { force: true }); } catch { /* a leftover tmp is harmless */ }
    try { if (orig !== null) writeFileSync(p, orig, 'utf8'); } catch { /* 5c restores its pre-build copy */ }
  }
  failed(`could not write the pruned graph: ${e.message}`);
}
out(0, line);
