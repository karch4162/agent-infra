import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const SCRIPT = resolve(import.meta.dirname, '../brain/bin/prune-deleted-notes.mjs');
const PARITY = resolve(import.meta.dirname, 'prune-deleted-notes.graphify.py');

const git = (cwd, ...args) =>
  spawnSync('git', ['-C', cwd, '-c', 'user.email=t@t', '-c', 'user.name=t',
    '-c', 'maintenance.auto=false', '-c', 'gc.auto=0', ...args], { encoding: 'utf8' });
const run = (vault, ...extra) => spawnSync('node', [SCRIPT, ...extra],
  { encoding: 'utf8', env: { ...process.env, BRAIN_ROOT: vault, CLAUDE_PROJECT_DIR: '' } });

const NOTES = ['a.md', 'b.md', 'c.md', 'd.md', '_drafts/e.md', '_drafts/f.md'];
const stem = (n) => n.replace('/', '_').replace('.md', '');

// The shape graphify 0.9.79 commits: source_file relative to wiki/, hyperedges
// in both `hyperedges` and `graph.hyperedges`, manifest keys vault-relative.
function graphOf(notes) {
  const nodes = [];
  const links = [];
  const hyperedges = [];
  for (const n of notes) {
    const ids = [0, 1].map((i) => `${stem(n)}_${i}`);
    for (const id of ids) nodes.push({ id, label: id, source_file: n });
    links.push({ source: ids[0], target: ids[1], relation: 'r', source_file: n });
    links.push({ source: ids[0], target: 'a_0', relation: 'cites', source_file: n });
    hyperedges.push({ id: `h_${stem(n)}`, nodes: ids, source_file: n });
  }
  // a.md's hyperedges span e.md and f.md nodes: they lose them as members.
  hyperedges.push({ id: 'h_span', nodes: ['a_0', 'b_0', '_drafts_e_0'], source_file: 'a.md' });
  hyperedges.push({ id: 'h_thin', nodes: ['a_1', '_drafts_f_1'], source_file: 'a.md' });
  return { directed: false, graph: { hyperedges, schema_version: 1 }, nodes, links, hyperedges };
}

function vault(t, { eol = '\n', commitGraph = true, graph = graphOf(NOTES) } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'brain-prune-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, 'wiki', '_drafts'), { recursive: true });
  mkdirSync(join(root, 'graphify-out'));
  git(root, 'init', '-q');
  if (eol === '\r\n') git(root, 'config', 'core.autocrlf', 'true');
  for (const n of NOTES) writeFileSync(join(root, 'wiki', n), ['# note', n, ''].join(eol));
  const g = join(root, 'graphify-out');
  writeFileSync(join(g, 'graph.json'), JSON.stringify(graph, null, 2).split('\n').join(eol));
  writeFileSync(join(g, 'manifest.json'),
    JSON.stringify(Object.fromEntries(NOTES.map((n) => [`wiki/${n}`, { mtime: 1 }])), null, 2));
  writeFileSync(join(g, 'GRAPH_REPORT.md'), '# report\n');
  writeFileSync(join(g, '.community-labels.json'), '{"0":"named"}\n');
  if (!commitGraph) git(root, 'rm', '-q', '--cached', '--ignore-unmatch', 'graphify-out/graph.json');
  git(root, 'add', '-A');
  if (!commitGraph) git(root, 'reset', '-q', '--', 'graphify-out/graph.json');
  git(root, 'commit', '-qm', 'built');
  return root;
}

const read = (root, f) => readFileSync(join(root, 'graphify-out', f), 'utf8');
const snapshot = (root) => ['graph.json', 'manifest.json', 'GRAPH_REPORT.md', '.community-labels.json']
  .map((f) => read(root, f));
const deleteAndEdit = (root, eol = '\n') => {
  rmSync(join(root, 'wiki/_drafts/e.md'), { force: true });
  rmSync(join(root, 'wiki/_drafts/f.md'));
  for (const n of ['b.md', 'c.md', 'd.md']) writeFileSync(join(root, 'wiki', n), ['# edited', ''].join(eol));
};

for (const eol of ['\n', '\r\n']) {
  test(`2 deleted + 3 modified: prunes exactly the deleted notes (${eol === '\n' ? 'LF' : 'CRLF'})`, (t) => {
    const root = vault(t, { eol });
    git(root, 'rm', '-q', 'wiki/_drafts/e.md'); // one committed deletion, one uncommitted
    git(root, 'commit', '-qm', 'promote drops e');
    deleteAndEdit(root, eol);
    const r = run(root);
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.equal(r.stdout.trim().split('\n')[0],
      'PRUNE: OK - pruned 2 deleted note(s), 4 node(s); 4 edge(s), 2 hyperedge(s) dropped');
    const g = JSON.parse(read(root, 'graph.json'));
    assert.deepEqual([...new Set(g.nodes.map((n) => n.source_file))].sort(), ['a.md', 'b.md', 'c.md', 'd.md']);
    const ids = new Set(g.nodes.map((n) => n.id));
    for (const l of g.links) assert.ok(ids.has(l.source) && ids.has(l.target), JSON.stringify(l));
    for (const list of [g.hyperedges, g.graph.hyperedges]) {
      assert.deepEqual(list.map((h) => h.id), ['h_a', 'h_b', 'h_c', 'h_d', 'h_span', 'h_thin']);
      assert.deepEqual(list.find((h) => h.id === 'h_span').nodes, ['a_0', 'b_0']);
      // graphify keeps a hyperedge while one member survives (build_from_json, #1916)
      assert.deepEqual(list.find((h) => h.id === 'h_thin').nodes, ['a_1']);
    }
    assert.equal(g.graph.schema_version, 1);
    assert.deepEqual(Object.keys(JSON.parse(read(root, 'manifest.json'))),
      ['wiki/a.md', 'wiki/b.md', 'wiki/c.md', 'wiki/d.md']);
    assert.equal(read(root, 'GRAPH_REPORT.md'), '# report\n');
    assert.ok(!existsSync(join(root, 'graphify-out/graph.json.prune-tmp')));
  });
}

test('no deletion: NONE, nothing written', (t) => {
  const root = vault(t);
  writeFileSync(join(root, 'wiki/b.md'), 'edited\n');
  const before = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 0);
  assert.match(r.stdout, /^PRUNE: NONE - no wiki note deleted since [0-9a-f]{12}/);
  assert.deepEqual(snapshot(root), before);
});

test('--dry-run reports and writes nothing', (t) => {
  const root = vault(t);
  deleteAndEdit(root);
  const before = snapshot(root);
  const r = run(root, '--dry-run');
  assert.equal(r.status, 0);
  assert.match(r.stdout, /^PRUNE: OK - pruned 2 deleted note\(s\), 4 node\(s\).*\(dry run, nothing written\)/);
  assert.deepEqual(snapshot(root), before);
});

test('--vault is refused: a caller cannot move the writes off BRAIN_ROOT', (t) => {
  const locked = vault(t);
  const other = vault(t);
  deleteAndEdit(locked);
  deleteAndEdit(other);
  const before = [snapshot(locked), snapshot(other)];
  const r = run(locked, '--vault', other);
  assert.equal(r.status, 2, r.stdout + r.stderr);
  assert.match(r.stderr, /usage: prune-deleted-notes\.mjs \[--dry-run\]/);
  assert.deepEqual([snapshot(locked), snapshot(other)], before);
});

test('INNOV-408 meta-note nodes: FULL, the migration is a full build', (t) => {
  const graph = graphOf(NOTES);
  graph.nodes.push({ id: 'log', source_file: 'log.md' });
  const root = vault(t, { graph });
  deleteAndEdit(root);
  const before = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 0);
  assert.match(r.stdout, /^PRUNE: FULL - graph still holds meta-note nodes, INNOV-408 migration/);
  assert.deepEqual(snapshot(root), before);
});

test('no committed baseline: FULL', (t) => {
  const root = vault(t, { commitGraph: false });
  deleteAndEdit(root);
  const r = run(root);
  assert.equal(r.status, 0, r.stdout);
  assert.match(r.stdout, /^PRUNE: FULL - graphify-out\/graph.json was never committed/);
});

test('no graph at all: FULL', (t) => {
  const root = vault(t);
  rmSync(join(root, 'graphify-out/graph.json'));
  const r = run(root);
  assert.equal(r.status, 0);
  assert.match(r.stdout, /^PRUNE: FULL - no graphify-out\/graph.json/);
});

// Every failure leaves all four files 5c copies aside byte-identical.
test('malformed graph.json: FAILED, nothing written', (t) => {
  const root = vault(t);
  deleteAndEdit(root);
  writeFileSync(join(root, 'graphify-out/graph.json'), '{"nodes": [');
  const before = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /^PRUNE: FAILED - cannot read graphify-out\/graph.json/);
  assert.deepEqual(snapshot(root), before);
});

test('a write that fails midway puts graph.json and manifest.json back', (t) => {
  const root = vault(t);
  deleteAndEdit(root);
  // The manifest's temp path is a directory, so its write throws after the
  // graph's temp file was written.
  mkdirSync(join(root, 'graphify-out/manifest.json.prune-tmp'));
  const before = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 1, r.stdout);
  assert.match(r.stdout, /^PRUNE: FAILED - could not write the pruned graph/);
  assert.deepEqual(snapshot(root), before);
  assert.ok(!existsSync(join(root, 'graphify-out/graph.json.prune-tmp')));
});

test('deleted notes matching no node (spellings disagree): FULL, nothing written', (t) => {
  const graph = graphOf(NOTES);
  for (const n of graph.nodes) n.source_file = `elsewhere/${n.source_file}`;
  const root = vault(t, { graph });
  deleteAndEdit(root);
  const before = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 0);
  assert.match(r.stdout, /^PRUNE: FULL - 2 deleted note\(s\) match no node's source_file/);
  assert.deepEqual(snapshot(root), before);
});

// Codex review: one mismatched note among matching ones must not read OK, or its
// manifest row goes and its nodes stay for good.
test('one of two deleted notes matching no node: FULL, nothing pruned', (t) => {
  const graph = graphOf(NOTES);
  for (const n of graph.nodes) if (n.source_file === '_drafts/f.md') n.source_file = 'elsewhere/f.md';
  const root = vault(t, { graph });
  deleteAndEdit(root);
  const before = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 0);
  assert.match(r.stdout, /^PRUNE: FULL - 1 deleted note\(s\) match no node's source_file .*_drafts\/f\.md/);
  assert.deepEqual(snapshot(root), before);
});

// Grok review: a save that dies after PRUNE: OK leaves the graph pruned and the
// baseline unmoved. The next save's prune must be a no-op, not a FAILED/FULL.
test('re-run after an uncommitted prune: OK, idempotent', (t) => {
  const root = vault(t);
  deleteAndEdit(root);
  assert.match(run(root).stdout, /^PRUNE: OK - pruned 2 deleted note\(s\), 4 node\(s\)/);
  const once = snapshot(root);
  const r = run(root);
  assert.equal(r.status, 0, r.stdout);
  assert.match(r.stdout, /^PRUNE: OK - pruned 2 deleted note\(s\), 0 node\(s\); 0 edge\(s\), 0 hyperedge\(s\) dropped/);
  assert.deepEqual(snapshot(root), once);
});

// Grok review: a kill between the two renames. The manifest is renamed first, so
// the split it can leave (manifest pruned, graph not) must prune as usual.
test('killed between renames (manifest pruned, graph not): next run prunes', (t) => {
  const root = vault(t);
  deleteAndEdit(root);
  const graphBefore = read(root, 'graph.json');
  assert.match(run(root).stdout, /^PRUNE: OK - pruned 2 deleted note\(s\), 4 node\(s\)/);
  const done = snapshot(root);
  writeFileSync(join(root, 'graphify-out/graph.json'), graphBefore);
  const r = run(root);
  assert.equal(r.status, 0, r.stdout);
  assert.match(r.stdout, /^PRUNE: OK - pruned 2 deleted note\(s\), 4 node\(s\)/);
  assert.deepEqual(snapshot(root), done);
});

// Real graphify (local only: CI has no graphify, so this skips there). Proves the
// prune lets the narrowed --update past the #479 shrink guard and equals a full
// rebuild on node and edge source_file sets; the negative control is 0.28.2's
// path, an --update on the unpruned graph, which the guard refuses.
const PY = process.env.GRAPHIFY_PYTHON || 'python3';
const hasGraphify = spawnSync(PY, ['-c', 'import graphify.build'], { encoding: 'utf8' }).status === 0;
test('real graphify: pruned --update passes the shrink guard and matches a full rebuild',
  { skip: !hasGraphify && `no graphify importable from ${PY} (set GRAPHIFY_PYTHON)` }, () => {
    const env = { ...process.env, GRAPHIFY_NO_AUTO_REFRESH: '1' };
    delete env.BRAIN_ROOT;
    const parity = (mode) => {
      const r = spawnSync(PY, [PARITY, SCRIPT, mode], { encoding: 'utf8', env });
      assert.equal(r.status, 0, r.stderr);
      return JSON.parse(r.stdout.trim().split('\n').pop());
    };
    const p = parity('prune');
    assert.equal(p.wrote, true);
    assert.equal(p.update_deleted_files, 0);
    assert.deepEqual(p.nodes, p.full_nodes);
    assert.deepEqual(p.node_sf, p.full_node_sf);
    assert.deepEqual(p.edge_sf, p.full_edge_sf);
    assert.deepEqual(p.hyper, p.full_hyper);
    assert.ok(p.hyper.some(([id, m]) => id === 'h_span' && m.length === 1), JSON.stringify(p.hyper));
    const n = parity('noprune');
    assert.equal(n.wrote, false, 'without the prune the shrink guard must refuse the update');
  });
