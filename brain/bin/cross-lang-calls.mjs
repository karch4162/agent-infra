#!/usr/bin/env node
// cross-lang-calls.mjs — drop INFERRED Java<->Kotlin `calls` links that cannot be
// right (INNOV-486).
//
// WHY THIS EXISTS. graphify resolves a call across the Java/Kotlin boundary by
// NAME only (confidence INFERRED, score 0.85). One new node with a common name
// becomes a magnet: a Kotlin `object : Runnable` collected 143 links from Java
// `new Runnable() {}`, a POSActivity `findViewById` override 66 from Kotlin
// dialogs calling their own. Like the Android layout pass (INNOV-427) this is a
// deterministic, brain-side post-build pass run by sync-graph.sh before a mirror
// is published, so the CI rebuild reproduces it.
//
// WHAT IT DROPS. Only links with relation `calls`, confidence `INFERRED`, one end
// in a .java file and the other in a .kt file, when:
//   anonymous — the target is a Kotlin anonymous object (`object : X` in a body;
//               graphify id `..._object_<name>_l<line>`). Nothing calls one by name.
//   private   — the target is a Java member declared `private`; another file
//               cannot call it.
//   receiver  — the target is a class member and every occurrence of its name on
//               the call line is unqualified or this./super.-qualified, yet nothing
//               in the caller's file can be that class: no class (named or
//               anonymous) in the file is it or extends/implements it, no
//               `object : X` / `new X(...) {` / `fun X.` extension in the file has
//               it as an ancestor, and the name is not imported FROM that class
//               (`import static a.Owner.name;`, Kotlin `import a.Owner.name`). A
//               Kotlin call inside an untyped with()/apply/run scope has an unknown
//               receiver and is kept; `Ctor().apply {` is typed as Ctor.
//   import    — the target is a class (a constructor call) and the caller's file
//               explicitly imports a class of that name from another package.
// Everything else is KEPT, including every case the pass cannot read or decide
// (no build commit, blob missing, name not on the call line, a qualified call):
// unknown = keep. So constructor links and static-import calls of the owner stay.
//
// SOURCE OF TRUTH. Source is read from the graph's built_at_commit through one
// `git cat-file --batch`, never the working tree, so a moved checkout cannot skew
// the result; a file the working tree changed against that commit is not judged
// (a local build read the edited file), so its links are kept. Blob paths must be
// repo-relative, with no `..` and no control characters.
//
// IDEMPOTENT and BYTE-PRESERVING: a second run drops nothing; the graph is
// written back in graphify's own JSON format (writeGraph, android-layouts.mjs).
//
// USAGE
//   node cross-lang-calls.mjs <build-dir> [--graph <graph.json>] [--dry-run]
//
// CONTRACT (sync-graph.sh and tests/cross-lang-calls.test.mjs depend on it). The
// first line of stdout is one of:
//   exit 0  "CROSS-LANG-CALLS: OK - dropped <n> of <m> inferred Java/Kotlin call link(s) (anonymous <a>, private <p>, receiver <r>, import <i>) (written|unchanged|dry run)"
//   exit 0  "CROSS-LANG-CALLS: SKIPPED - <reason>"   nothing written
//   exit 2  "CROSS-LANG-CALLS: ERROR - <reason>"     nothing written
import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { blankCommentsAndStrings, parsePyJson, writeGraph } from './android-layouts.mjs';

const extOf = (p) => { const m = /\.(java|kt)$/i.exec(String(p || '')); return m ? m[1].toLowerCase() : ''; };
const lineNo = (loc) => { const m = /^L(\d+)/.exec(String(loc || '')); return m ? Number(m[1]) : 0; };
const bareName = (label) => String(label || '').replace(/^\./, '').replace(/\(\)$/, '');
const simple = (label) => bareName(label).split('.').pop().toLowerCase();
const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
// Repo-relative only. No control characters: the path is one line of the
// newline-delimited `git cat-file --batch` input, so `\n` would inject a request.
const safeRel = (p) => typeof p === 'string' && p !== '' && !/[\x00-\x1f\x7f]/.test(p) && !p.startsWith('/') && !/^[A-Za-z]:/.test(p)
  && !p.replace(/\\/g, '/').split('/').includes('..');
const ANON = /_object_[a-z0-9_]+_l\d+$/;
// A `{` whose lambda gives the call an implicit receiver. `Ctor(...).apply {` types
// it as Ctor; any other with()/apply/run/buildX receiver is unknown.
const SCOPE_OPENER = /(?:\bwith\s*\(.*\)|\b(?:apply|run)|\bbuild(?:String|List|Set|Map)\s*(?:\([^)]*\))?)\s*$/;
const TYPED_SCOPE = /(?:^|[^\w.])([A-Z]\w*)\s*(?:<[^>]*>)?\s*\([^()]*\)\s*\.\s*(?:apply|run)\s*$/;

// The candidate links: INFERRED calls across the Java/Kotlin boundary.
export function candidates(graph) {
  const links = Array.isArray(graph.links) ? graph.links : Array.isArray(graph.edges) ? graph.edges : [];
  const byId = new Map((graph.nodes || []).map((n) => [n && n.id, n]));
  return links.filter((e) => {
    if (!e || e.relation !== 'calls' || e.confidence !== 'INFERRED') return false;
    const a = extOf((byId.get(e.source) || {}).source_file), b = extOf((byId.get(e.target) || {}).source_file);
    return a && b && a !== b;
  });
}

// readBlob(relPath) -> file text, or null when it cannot be read.
export function prune(graph, readBlob) {
  const linkKey = Array.isArray(graph.links) ? 'links' : Array.isArray(graph.edges) ? 'edges' : 'links';
  const links = Array.isArray(graph[linkKey]) ? graph[linkKey] : [];
  const nodes = Array.isArray(graph.nodes) ? graph.nodes : [];
  const byId = new Map(nodes.map((n) => [n && n.id, n]));
  const cands = new Set(candidates(graph));
  const stats = { candidates: cands.size, anonymous: 0, private: 0, receiver: 0, import: 0 };
  if (!cands.size) return stats;

  const owner = new Map(); // member id -> class id
  const parents = new Map(); // class id -> [ancestor ids]
  for (const e of links) {
    if (!e) continue;
    if (e.relation === 'method' && !owner.has(e.target)) owner.set(e.target, e.source);
    if (e.relation === 'inherits' || e.relation === 'implements') {
      if (!parents.has(e.source)) parents.set(e.source, []);
      parents.get(e.source).push(e.target);
    }
  }
  const classesByFile = new Map();
  const classesByName = new Map();
  for (const n of nodes) {
    if (!n || !n._callable_class) continue;
    const sf = String(n.source_file || '');
    if (!classesByFile.has(sf)) classesByFile.set(sf, []);
    classesByFile.get(sf).push(n.id);
    const k = simple(n.label);
    if (!classesByName.has(k)) classesByName.set(k, []);
    classesByName.get(k).push(n.id);
  }
  // Simple name of a class id. An ancestor edge often ends at a stub node labelled
  // with the qualified name (`com.x.SafeDialog`), or at no node at all (id tail).
  const nameOf = (id) => { const n = byId.get(id); return n ? simple(n.label) : String(id).split('_').pop(); };
  const closure = new Map(); // class id -> Set of lowercased names of itself and every ancestor
  const namesUp = (id) => {
    if (closure.has(id)) return closure.get(id);
    const names = new Set();
    const seen = new Set([id]);
    const stack = [id];
    const push = (p) => { if (!seen.has(p)) { seen.add(p); stack.push(p); } };
    while (stack.length) {
      const x = stack.pop();
      const k = nameOf(x);
      names.add(k);
      for (const p of parents.get(x) || []) push(p);
      // a stub stands for the real class of that name: keep walking from it
      for (const p of classesByName.get(k) || []) push(p);
    }
    closure.set(id, names);
    return names;
  };

  // names of every class called `k` and their ancestors; null when no such class
  const classUp = (k) => {
    const ids = classesByName.get(k);
    if (!ids) return null;
    const out = new Set();
    for (const id of ids) for (const x of namesUp(id)) out.add(x);
    return out;
  };
  const texts = new Map();
  const blanked = (rel) => {
    if (!texts.has(rel)) {
      const raw = safeRel(rel) ? readBlob(rel) : null;
      texts.set(rel, raw == null ? null : { raw, text: blankCommentsAndStrings(raw), starts: lineStarts(raw) });
    }
    return texts.get(rel);
  };
  // Lowercased names every receiver in the caller's file can answer to.
  const receiverNames = new Map();
  const receiversOf = (rel, f) => {
    if (receiverNames.has(rel)) return receiverNames.get(rel);
    const names = new Set();
    const addTree = (id) => { for (const x of namesUp(id)) names.add(x); };
    for (const id of classesByFile.get(rel) || []) addTree(id);
    const textual = [
      /\bobject\s*:\s*([A-Za-z_]\w*)/g,
      /\bnew\s+(?:[\w.]+\.)?([A-Za-z_]\w*)\s*(?:<[^;{}]*?>)?\s*\([^;{}]*\)\s*\{/g,
      /\bfun\s+(?:<[^>]*>\s*)?(?:[\w.]+\.)?([A-Z]\w*)(?:<[^>]*>)?\??\./g,
    ];
    for (const rx of textual) {
      for (const m of f.text.matchAll(rx)) {
        const k = m[1].toLowerCase();
        names.add(k);
        for (const id of classesByName.get(k) || []) addTree(id);
      }
    }
    receiverNames.set(rel, names);
    return names;
  };
  // A top-level Kotlin function has no class around it: its only implicit receiver
  // is its own extension receiver (`fun Tab.x()`), not every class in the file.
  const callerReceivers = (e, src, f) => {
    const s = byId.get(e.source);
    if (extOf(src) !== 'kt' || !s || s._callable_class || owner.has(s.id) || String(s.label).startsWith('.')) return receiversOf(src, f);
    const names = new Set();
    // graphify points at the declaration's first line, often an annotation
    // (`@Composable`, `@JvmOverloads`): read on to the `fun` line itself.
    let decl = '';
    for (let l = lineNo(s.source_location), end = l + 15; l && l <= end && !decl; l++) {
      const t = lineText(f, l);
      if (/\bfun\b/.test(t)) decl = t;
    }
    const m = /\bfun\s+(?:<[^>]*>\s*)?(?:[\w.]+\.)?([A-Z]\w*)(?:<[^>]*>)?\??\.\s*\w+/.exec(decl);
    if (m) {
      names.add(m[1].toLowerCase());
      for (const id of classesByName.get(m[1].toLowerCase()) || []) for (const x of namesUp(id)) names.add(x);
    }
    return names;
  };

  const drop = new Set();
  for (const e of cands) {
    const t = byId.get(e.target);
    const name = bareName(t.label);
    if (t._callable_class && ANON.test(String(t.id))) { drop.add(e); stats.anonymous++; continue; }
    if (t._callable_class) {
      const src = String(e.source_file || (byId.get(e.source) || {}).source_file || '');
      if (importsOtherClass(blanked(src), blanked(String(t.source_file)), name, lineNo(e.source_location))) { drop.add(e); stats.import++; }
      continue;
    }
    const cls = owner.get(t.id);
    if (!cls || !/^[A-Za-z_]\w*$/.test(name)) continue; // only class members with a plain name
    if (extOf(t.source_file) === 'java') {
      const tf = blanked(String(t.source_file));
      const decl = tf && lineText(tf, lineNo(t.source_location));
      if (decl && new RegExp(`\\bprivate\\b[^=;{}]*\\b${esc(name)}\\s*\\(`).test(decl)) { drop.add(e); stats.private++; continue; }
    }
    const src = String(e.source_file || (byId.get(e.source) || {}).source_file || '');
    const f = blanked(src);
    if (!f) continue;
    if (unrelatedSelfCall(f, lineNo(e.source_location), name, extOf(src), nameOf(cls), callerReceivers(e, src, f), classUp)) {
      drop.add(e); stats.receiver++;
    }
  }
  if (drop.size) graph[linkKey] = links.filter((e) => !drop.has(e));
  return stats;
}

// A constructor link to class `name` (package read from the target file) is wrong
// when the caller explicitly imports a `name` from another package: a single-type
// import shadows every other class of that name. Only an unqualified `Name(` on the
// call line is judged: a qualified `x.y.Name(`, a line without the name (a
// multi-line call, an odd location) and anything unreadable keep the link.
function importsOtherClass(f, tf, name, l) {
  if (!f || !tf || !/^[A-Za-z_]\w*$/.test(name)) return false;
  const pkg = (/^\s*package\s+([\w.]+)/m.exec(tf.text) || [])[1];
  if (!pkg) return false;
  const line = lineText(f, l);
  if (!new RegExp(`\\b${esc(name)}\\s*(?:<[^;{}()]*>)?\\s*\\(`).test(line)) return false;
  if (new RegExp(`\\.\\s*${esc(name)}\\s*(?:<[^;{}()]*>)?\\s*\\(`).test(line)) return false;
  const rx = new RegExp(`^\\s*import\\s+([\\w.]+)\\.${esc(name)}\\s*;?\\s*$`, 'gm');
  for (const m of f.text.replace(/\r/g, '').matchAll(rx)) if (m[1] !== pkg) return true;
  return false;
}

function lineStarts(s) {
  const starts = [0];
  for (let i = 0; i < s.length; i++) if (s.charCodeAt(i) === 10) starts.push(i + 1);
  return starts;
}
function lineText(f, l) {
  if (l < 1 || l > f.starts.length) return '';
  return f.text.slice(f.starts[l - 1], l < f.starts.length ? f.starts[l] : f.text.length);
}

// True only when the call on line `l` is provably not a call on class `owner`.
function unrelatedSelfCall(f, l, name, lang, owner, receivers, classUp) {
  const line = lineText(f, l);
  if (!line) return false;
  const occ = [...line.matchAll(new RegExp(`\\b${esc(name)}\\b`, 'g'))].filter((m) => {
    const pre = line.slice(0, m.index), post = line.slice(m.index + name.length);
    if (/\bfun\s+(?:<[^>]*>\s*)?(?:[\w.<>?]+\.)?$/.test(pre)) return false; // a definition
    return /^\s*(?:<[^;{}()]*>)?\s*[({]/.test(post); // a call or trailing lambda
  });
  if (!occ.length) return false;
  const lineStart = f.starts[l - 1];
  for (const m of occ) {
    const pre = line.slice(0, m.index);
    const q = /([\w)\]>?!@]+)\s*(?:\?\.|\.|::)\s*$/.exec(pre);
    if (q && !/^(?:this|super)(?:@\w+)?$/.test(q[1])) return false; // qualified by another receiver
  }
  if (receivers.has(owner)) return false; // an inherited member beats anything below
  // A scope lambda's implicit receiver resolves before anything outside it.
  for (const m of occ) {
    if (lang === 'kt' && inScopeLambda(f, lineStart + m.index, (k) => k === owner || (classUp(k) || new Set()).has(owner))) return false;
  }
  // An import of the name keeps the call only when it names the owner class
  // (`import static a.Owner.name;`, Kotlin `import a.Owner.name`, `Owner.*`), or
  // its file class OwnerKt; `import a.Other.name` brings in a different function.
  const imp = new RegExp(`^\\s*import\\s+(?:static\\s+)?(?:[\\w.]+\\.)?(\\w+)\\.(?:${esc(name)}|\\*)\\s*;?\\s*$`, 'gm');
  for (const m of f.text.replace(/\r/g, '').matchAll(imp)) {
    const c = m[1].toLowerCase();
    if (c === owner || c === `${owner}kt` || c === 'companion') return false;
  }
  // No related receiver, scope or import: an unqualified `name()` here is some other
  // function, or a Kotlin function-typed property (`private val nowMs: () -> Long`).
  return true;
}

// Could a scope lambda around `at` be the call's receiver? A `Ctor().apply {` scope
// counts only when related(ctor name) says so; an untyped with/apply/run/buildX does.
function inScopeLambda(f, at, related) {
  let depth = 0;
  for (let i = at - 1; i >= 0; i--) {
    const c = f.text[i];
    if (c === '}') depth++;
    else if (c === '{') {
      if (depth > 0) { depth--; continue; }
      const ls = f.text.lastIndexOf('\n', i - 1) + 1;
      let head = f.text.slice(ls, i);
      if (!head.trim()) { // `with(x)` on the line above a lone `{`
        const prev = f.text.slice(0, ls).trimEnd();
        head = prev.slice(prev.lastIndexOf('\n') + 1);
      }
      const typed = TYPED_SCOPE.exec(head);
      if (typed) { if (related(typed[1].toLowerCase())) return true; continue; }
      if (SCOPE_OPENER.test(head)) return true;
    }
  }
  return false;
}

// One `git cat-file --batch` over every blob the pass may read. A file that differs
// from the build commit in the working tree is not read at all: a local build reads
// the working tree, so its graph lines may follow the edited file, not the blob, and
// neither side can be trusted to judge the other. Its links are kept.
function blobReader(buildDir, sha, rels) {
  const git = (args, input) => spawnSync('git', ['-C', buildDir, ...args], { input, maxBuffer: 1 << 30 });
  const pre = git(['rev-parse', '--show-prefix']);
  if (pre.status !== 0) return null;
  const prefix = pre.stdout.toString().trim();
  // Past this point the checkout exists, so a git failure is an error, not a skip.
  if (/[\x00-\x1f\x7f]/.test(prefix)) return 'checkout path holds a control character';
  const dirty = git(['diff', '--name-only', '--relative', '-z', sha, '--', '.']);
  if (dirty.status !== 0) return `git diff against ${sha.slice(0, 12)} failed: ${(dirty.stderr || '').toString().trim() || dirty.error?.message || 'exit ' + dirty.status}`;
  const changed = new Set(dirty.stdout.toString('utf8').split('\0').filter(Boolean));
  const list = [...rels].filter((r) => safeRel(r) && !changed.has(r.replace(/\\/g, '/')));
  const out = git(['cat-file', '--batch'], list.map((r) => `${sha}:${prefix}${r.replace(/\\/g, '/')}\n`).join(''));
  if (out.status !== 0) return `git cat-file failed: ${(out.stderr || '').toString().trim() || out.error?.message || 'exit ' + out.status}`;
  const buf = out.stdout;
  const blobs = new Map();
  let i = 0;
  for (const r of list) {
    const nl = buf.indexOf(10, i);
    if (nl === -1) break;
    const header = buf.slice(i, nl).toString();
    i = nl + 1;
    const m = /^\S+ (\S+) (\d+)$/.exec(header);
    if (!m) continue; // "<obj> missing"
    const size = Number(m[2]);
    if (m[1] === 'blob') blobs.set(r, buf.slice(i, i + size).toString('utf8'));
    i += size + 1;
  }
  return (rel) => (blobs.has(rel) ? blobs.get(rel) : null);
}

function main(argv) {
  let buildDir = '', graphPath = '', dryRun = false;
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--graph') graphPath = argv[++i] || '';
    else if (a === '--dry-run') dryRun = true;
    else if (a.startsWith('-')) return error(`unknown flag '${a}'`);
    else if (!buildDir) buildDir = a;
    else return error(`unexpected argument '${a}'`);
  }
  if (!buildDir) return error('usage: cross-lang-calls.mjs <build-dir> [--graph <graph.json>] [--dry-run]');
  buildDir = resolve(buildDir);
  graphPath = graphPath ? resolve(graphPath) : join(buildDir, 'graphify-out', 'graph.json');
  let text;
  try { text = readFileSync(graphPath, 'utf8'); } catch (e) { return error(`cannot read ${graphPath}: ${e.message}`); }
  let graph;
  try { graph = parsePyJson(text); } catch (e) { return error(`${graphPath} is not JSON: ${e.message}`); }
  if (!graph || typeof graph !== 'object' || !Array.isArray(graph.nodes)) return error(`${graphPath} has no nodes array`);

  const cands = candidates(graph);
  if (!cands.length) return skipped('no inferred Java/Kotlin call links');
  const sha = typeof graph.built_at_commit === 'string' && /^[0-9a-f]{7,40}$/i.test(graph.built_at_commit) ? graph.built_at_commit : '';
  if (!sha) return skipped('graph.json carries no built_at_commit, so the source it was built from cannot be read');
  const byId = new Map(graph.nodes.map((n) => [n && n.id, n]));
  const rels = new Set();
  for (const e of cands) {
    rels.add(String(e.source_file || (byId.get(e.source) || {}).source_file || ''));
    rels.add(String((byId.get(e.target) || {}).source_file || ''));
  }
  const readBlob = blobReader(buildDir, sha, rels);
  if (!readBlob) return skipped(`${buildDir} is not a git checkout`);
  if (typeof readBlob === 'string') return error(readBlob);
  const s = prune(graph, readBlob);
  const dropped = s.anonymous + s.private + s.receiver + s.import;
  const state = writeGraph(graphPath, text, graph, dryRun);
  console.log(`CROSS-LANG-CALLS: OK - dropped ${dropped} of ${s.candidates} inferred Java/Kotlin call link(s) (anonymous ${s.anonymous}, private ${s.private}, receiver ${s.receiver}, import ${s.import}) (${state})`);
  return 0;
}

function skipped(why) { console.log(`CROSS-LANG-CALLS: SKIPPED - ${why}; graph left as it was`); return 0; }
function error(msg) { console.log(`CROSS-LANG-CALLS: ERROR - ${msg}`); return 2; }

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.exitCode = main(process.argv.slice(2));
}
