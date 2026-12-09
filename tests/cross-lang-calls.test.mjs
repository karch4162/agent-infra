// tests/cross-lang-calls.test.mjs — INNOV-486: drop INFERRED Java<->Kotlin call
// links that cannot be right. Run via tests/test-cross-lang-calls.sh (node --test).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { dumpPyJson, pyFloat } from '../brain/bin/android-layouts.mjs';
import { prune } from '../brain/bin/cross-lang-calls.mjs';

const SCRIPT = join(dirname(fileURLToPath(import.meta.url)), '..', 'brain', 'bin', 'cross-lang-calls.mjs');
const F = pyFloat('1.0');
const P = 'app/src/main/java/com/ex';

// --- source files (line numbers matter: links point at them) ------------------
const SRC = {
  [`${P}/Base.java`]: `package com.ex;
public class Base {
    public void findViewById(int id) {}
    private void viewModel() {}
    public void setState(int s) {}
    public static boolean onlineMode() { return true; }
    public void setStroke(int w) {}
    public Object delegate() { return null; }
}
`,
  [`${P}/Dialog.kt`]: `package com.ex
class Dialog : AppCompatDialog() {
    fun a() { findViewById<View>(1) }
    val vm by viewModel<Foo>()
    fun b() { setState { copy() } }
    fun c() { base.findViewById(2) }
    fun d() { with(other) { setState(1) } }
    fun e() { other.apply {
        setState(2)
    } }
    fun f() { GradientDrawable().apply { setStroke(1) } }
    fun g() { Sub(ctx).apply { setStroke(1) } }
    fun h() { findViewById<View>(3) }
    fun i() { run { this.findViewById<View>(4) } }
}
`,
  [`${P}/Sub.kt`]: `package com.ex
class Sub : Base() {
    fun a() { findViewById<View>(1) }
    val x by delegate()
}
`,
  [`${P}/SubExt.kt`]: `package com.ex
fun Sub.helper() {
    findViewById<View>(9)
}
@JvmOverloads
fun Sub.annotated(x: Int = 0) {
    findViewById<View>(x)
}
`,
  [`${P}/Anon.kt`]: `package com.ex
class Holder {
    val r = object : Base() {
        override fun toString(): String { findViewById<View>(5); return "" }
    }
}
`,
  [`${P}/Imports.kt`]: `package com.ex
import com.ex.Base.onlineMode
class Imports {
    fun a() = onlineMode()
}
`,
  [`${P}/OtherImport.kt`]: `package com.ex
import com.other.Koin.onlineMode
class OtherImport {
    fun a() = onlineMode()
}
`,
  [`${P}/JStatic.java`]: `package com.ex;
import static com.ex.KBase.kbase;
public class JStatic {
    void a() { kbase(); }
}
`,
  [`${P}/Ctors.kt`]: `package com.ex
import com.other.Base
class Ctors {
    fun a() = Base()
    fun b() = com.ex.Base()
}
`,
  [`${P}/SameCtor.kt`]: `package com.ex
import com.ex.Base
class SameCtor {
    fun a() = Base()
}
`,
  [`${P}/StubSub.java`]: `package com.ex;
public class StubSub extends KBase {
    void a() { kbase(); }
}
`,
  [`${P}/Shadow.kt`]: `package com.ex
class Shadow(private val setState: (Int) -> Unit) {
    fun a() { with(x) { setState(1) } }
    fun b() { setState(2) }
    fun c() { with(x)
        { setState(3) } }
}
`,
  [`${P}/ShadowImport.kt`]: `package com.ex
import com.ex.Base.setState
class Holder(val setState: (Int) -> Unit)
fun z() { setState(4) }
`,
  [`${P}/SubShadow.kt`]: `package com.ex
class SubShadow(val findViewById: (Int) -> Unit) : Base() {
    fun a() { findViewById(1) }
}
`,
  // An extension elsewhere in the file does not give a plain top-level function a receiver.
  [`${P}/TopLevel.kt`]: `package com.ex
fun Base.ext() {}
fun top(b: Base) { findViewById(1) }
`,
  [`${P}/Lambda.kt`]: `package com.ex
class Lambda(private val onlineMode: () -> Boolean) {
    fun a() = onlineMode()
}
`,
  [`${P}/Widget.kt`]: `package com.ex
class Widget {
    fun show() {
        val r = object : Runnable {
            override fun run() {}
        }
    }
    fun go() {}
}
`,
  [`${P}/Caller.java`]: `package com.ex;
public class Caller {
    void a() { new Runnable() { public void run() {} }; }
    void b() { new Widget(); }
    void c() { widget.go(); }
    void d() {}
    void e() { kbase(); }
    void f() {
        go(); }
}
`,
  // Receivers are per FILE: a `new KBase() {` anywhere in a file makes KBase a
  // possible receiver for every unqualified call in it, so this case has its own file.
  [`${P}/AnonCaller.java`]: `package com.ex;
public class AnonCaller {
    void d() { new KBase() { void x() { kbase(); } }; }
}
`,
  [`${P}/KBase.kt`]: `package com.ex
open class KBase {
    fun kbase() {}
}
`,
};

const n = (id, label, sf, line, extra = {}) => ({ id, label, _origin: 'ast', community: 0, file_type: 'code', source_file: sf, source_location: `L${line}`, ...extra });
const cls = { _callable: true, _callable_class: true };
const fn = { _callable: true };
const ast = (source, target, relation) => ({ source, target, relation, _origin: 'ast', confidence: 'EXTRACTED', confidence_score: F, source_file: '', source_location: 'L1', weight: F });
const inf = (source, target, sf, line) => ({ source, target, relation: 'calls', _origin: 'ast', confidence: 'INFERRED', confidence_score: pyFloat('0.85'), context: 'call', source_file: sf, source_location: `L${line}`, weight: F });

function graph() {
  const nodes = [
    n('base', 'Base', `${P}/Base.java`, 2, cls),
    n('base_fvb', '.findViewById()', `${P}/Base.java`, 3, fn),
    n('base_vm', '.viewModel()', `${P}/Base.java`, 4, fn),
    n('base_ss', '.setState()', `${P}/Base.java`, 5, fn),
    n('base_om', '.onlineMode()', `${P}/Base.java`, 6, fn),
    n('base_st', '.setStroke()', `${P}/Base.java`, 7, fn),
    n('base_dg', '.delegate()', `${P}/Base.java`, 8, fn),
    n('dialog', 'Dialog', `${P}/Dialog.kt`, 2, cls),
    n('dialog_a', '.a()', `${P}/Dialog.kt`, 3, fn),
    n('sub', 'Sub', `${P}/Sub.kt`, 2, cls),
    n('sub_a', '.a()', `${P}/Sub.kt`, 3, fn),
    n('subext_helper', 'helper()', `${P}/SubExt.kt`, 2, fn),
    n('subext_annotated', 'annotated()', `${P}/SubExt.kt`, 5, fn),
    n('holder', 'Holder', `${P}/Anon.kt`, 2, cls),
    n('holder_object_base_l3', 'Base', `${P}/Anon.kt`, 3, cls),
    n('imports_a', '.a()', `${P}/Imports.kt`, 4, fn),
    n('lambda_a', '.a()', `${P}/Lambda.kt`, 3, fn),
    n('stubsub', 'StubSub', `${P}/StubSub.java`, 2, cls),
    n('stubsub_a', '.a()', `${P}/StubSub.java`, 3, fn),
    n('com_ex_kbase', 'com.ex.KBase', '', 1, cls),
    n('shadow_a', '.a()', `${P}/Shadow.kt`, 3, fn),
    n('shadow_b', '.b()', `${P}/Shadow.kt`, 4, fn),
    n('shadow_c', '.c()', `${P}/Shadow.kt`, 5, fn),
    n('shimp_z', 'z()', `${P}/ShadowImport.kt`, 4, fn),
    n('subshadow', 'SubShadow', `${P}/SubShadow.kt`, 2, cls),
    n('subshadow_a', '.a()', `${P}/SubShadow.kt`, 3, fn),
    n('toplevel_top', 'top()', `${P}/TopLevel.kt`, 3, fn),
    n('otherimport_a', '.a()', `${P}/OtherImport.kt`, 4, fn),
    n('jstatic_a', '.a()', `${P}/JStatic.java`, 4, fn),
    n('ctors_a', '.a()', `${P}/Ctors.kt`, 4, fn),
    n('samector_a', '.a()', `${P}/SameCtor.kt`, 4, fn),
    n('widget', 'Widget', `${P}/Widget.kt`, 2, cls),
    n('widget_show_object_runnable_l4', 'Runnable', `${P}/Widget.kt`, 4, cls),
    n('widget_go', '.go()', `${P}/Widget.kt`, 8, fn),
    n('caller', 'Caller', `${P}/Caller.java`, 2, cls),
    n('caller_a', '.a()', `${P}/Caller.java`, 3, fn),
    n('anoncaller_d', '.d()', `${P}/AnonCaller.java`, 3, fn),
    n('kbase', 'KBase', `${P}/KBase.kt`, 2, cls),
    n('kbase_kbase', '.kbase()', `${P}/KBase.kt`, 3, fn),
  ];
  const D = `${P}/Dialog.kt`, C = `${P}/Caller.java`;
  const links = [
    ast('base', 'base_fvb', 'method'), ast('base', 'base_vm', 'method'), ast('base', 'base_ss', 'method'),
    ast('base', 'base_om', 'method'), ast('base', 'base_st', 'method'), ast('base', 'base_dg', 'method'),
    ast('dialog', 'dialog_a', 'method'), ast('dialog', 'appcompatdialog', 'inherits'),
    ast('sub', 'sub_a', 'method'), ast('sub', 'base', 'inherits'),
    ast('holder_object_base_l3', 'base', 'inherits'),
    // a stub ancestor labelled with the qualified name, as graphify emits
    ast('stubsub', 'com_ex_kbase', 'inherits'), ast('subshadow', 'base', 'inherits'),
    ast('widget', 'widget_go', 'method'), ast('kbase', 'kbase_kbase', 'method'), ast('caller', 'caller_a', 'method'),
    // EXTRACTED cross-language call: never touched
    { ...ast('dialog_a', 'base_fvb', 'calls'), source_file: D, source_location: 'L3' },
  ];
  const cases = {
    'drop:receiver-own-findViewById': inf('dialog_a', 'base_fvb', D, 3),
    'drop:private+delegate-viewModel': inf('dialog_a', 'base_vm', D, 4),
    'drop:receiver-trailing-lambda-setState': inf('dialog_a', 'base_ss', D, 5),
    'keep:qualified': inf('dialog_a', 'base_fvb', D, 6),
    'keep:with-scope': inf('dialog_a', 'base_ss', D, 7),
    'keep:apply-scope-nested-line': inf('dialog_a', 'base_ss', D, 9),
    'drop:typed-scope-unrelated': inf('dialog_a', 'base_st', D, 11),
    'keep:typed-scope-related': inf('dialog_a', 'base_st', D, 12),
    'keep:name-not-on-line': inf('dialog_a', 'base_fvb', D, 2),
    'keep:run-scope-this': inf('dialog_a', 'base_fvb', D, 14),
    'keep:subclass': inf('sub_a', 'base_fvb', `${P}/Sub.kt`, 3),
    'keep:inherited-delegate': inf('sub_a', 'base_dg', `${P}/Sub.kt`, 4),
    'keep:extension-of-subclass': inf('subext_helper', 'base_fvb', `${P}/SubExt.kt`, 3),
    'keep:annotated-extension': inf('subext_annotated', 'base_fvb', `${P}/SubExt.kt`, 7),
    'keep:anonymous-object-caller': inf('holder', 'base_fvb', `${P}/Anon.kt`, 4),
    'keep:kotlin-import': inf('imports_a', 'base_om', `${P}/Imports.kt`, 4),
    'drop:constructor-property-lambda': inf('lambda_a', 'base_om', `${P}/Lambda.kt`, 3),
    'keep:subclass-via-qualified-stub': inf('stubsub_a', 'kbase_kbase', `${P}/StubSub.java`, 3),
    // with()'s receiver resolves before the outer property: unknown, so kept
    'keep:function-typed-property-but-inside-with': inf('shadow_a', 'base_ss', `${P}/Shadow.kt`, 3),
    'drop:function-typed-property': inf('shadow_b', 'base_ss', `${P}/Shadow.kt`, 4),
    'keep:with-on-the-line-above-its-brace': inf('shadow_c', 'base_ss', `${P}/Shadow.kt`, 6),
    'keep:owner-import-beats-another-class-property': inf('shimp_z', 'base_ss', `${P}/ShadowImport.kt`, 4),
    'keep:inherited-member-beats-property': inf('subshadow_a', 'base_fvb', `${P}/SubShadow.kt`, 3),
    'drop:top-level-function-beside-an-extension': inf('toplevel_top', 'base_fvb', `${P}/TopLevel.kt`, 3),
    'drop:import-of-another-class': inf('otherimport_a', 'base_om', `${P}/OtherImport.kt`, 4),
    'keep:java-static-import-of-owner': inf('jstatic_a', 'kbase_kbase', `${P}/JStatic.java`, 4),
    'drop:constructor-of-another-imported-class': inf('ctors_a', 'base', `${P}/Ctors.kt`, 4),
    'keep:constructor-fully-qualified': inf('ctors_a', 'base', `${P}/Ctors.kt`, 5),
    'keep:constructor-name-not-on-line': inf('ctors_a', 'base', `${P}/Ctors.kt`, 3),
    'keep:constructor-import-same-package': inf('samector_a', 'base', `${P}/SameCtor.kt`, 4),
    'drop:anonymous-object-target': inf('caller_a', 'widget_show_object_runnable_l4', C, 3),
    'keep:constructor': inf('caller_a', 'widget', C, 4),
    'keep:java-qualified': inf('caller_a', 'widget_go', C, 5),
    'keep:java-anonymous-subclass': inf('anoncaller_d', 'kbase_kbase', `${P}/AnonCaller.java`, 3),
    'drop:java-unrelated-self-call': inf('caller_a', 'kbase_kbase', C, 7),
    'drop:java-self-call-next-line': inf('caller_a', 'widget_go', C, 9),
  };
  for (const [k, e] of Object.entries(cases)) e._case = k;
  // same-language INFERRED: out of scope, never touched
  const same = inf('sub_a', 'kbase_kbase', `${P}/Sub.kt`, 3);
  same._case = 'keep:same-language';
  return { directed: true, multigraph: false, graph: {}, nodes, links: [...links, ...Object.values(cases), same], built_at_commit: '' };
}

const reader = (files, seen = []) => (rel) => { seen.push(rel); return Object.hasOwn(files, rel) ? files[rel] : null; };
const crlf = (files) => Object.fromEntries(Object.entries(files).map(([k, v]) => [k, v.replace(/\n/g, '\r\n')]));

for (const [variant, files] of [['LF', SRC], ['CRLF', crlf(SRC)]]) {
  test(`each case is dropped or kept (${variant})`, () => {
    const g = graph();
    const before = g.links.filter((e) => e._case);
    const stats = prune(g, reader(files));
    const kept = new Set(g.links.filter((e) => e._case).map((e) => e._case));
    for (const e of before) {
      const want = e._case.startsWith('keep:');
      assert.equal(kept.has(e._case), want, `${e._case} should be ${want ? 'kept' : 'dropped'}`);
    }
    assert.equal(stats.anonymous, 1);
    assert.equal(stats.private, 1);
    assert.equal(stats.import, 1);
    assert.equal(stats.receiver, before.filter((e) => e._case.startsWith('drop:')).length - 3);
    assert.ok(g.links.some((e) => e.confidence === 'EXTRACTED' && e.relation === 'calls'), 'EXTRACTED calls untouched');
  });
}

test('a second run drops nothing', () => {
  const g = graph();
  prune(g, reader(SRC));
  const after = g.links.length;
  const s = prune(g, reader(SRC));
  assert.equal(s.anonymous + s.private + s.receiver + s.import, 0);
  assert.equal(g.links.length, after);
});

test('unreadable source keeps every link it would need to read', () => {
  const g = graph();
  const s = prune(g, reader({}));
  // only the anonymous-object rule needs no source
  assert.equal(s.anonymous, 1);
  assert.equal(s.private + s.receiver + s.import, 0);
});

test('paths outside the checkout are never read and their links are kept', () => {
  for (const bad of ['/etc/passwd', 'C:/Windows/x.kt', '../outside/Dialog.kt', 'app/../../x.kt', `${P}/Dialog.kt\nHEAD:secret.kt`]) {
    const g = graph();
    for (const e of g.links) if (e._case === 'drop:receiver-own-findViewById') e.source_file = bad;
    for (const nd of g.nodes) if (nd.id === 'dialog_a') nd.source_file = bad;
    const seen = [];
    prune(g, reader({ ...SRC, [bad]: SRC[`${P}/Dialog.kt`] }, seen));
    assert.ok(!seen.includes(bad), `${bad} was read`);
    assert.ok(g.links.some((e) => e._case === 'drop:receiver-own-findViewById'), `${bad}: link should be kept`);
  }
});

// --- CLI over a real git checkout ----------------------------------------------
function git(cwd, ...args) {
  const r = spawnSync('git', ['-C', cwd, ...args], { encoding: 'utf8' });
  assert.equal(r.status, 0, `git ${args.join(' ')}: ${r.stderr}`);
  return r.stdout.trim();
}
function repo() {
  const root = mkdtempSync(join(tmpdir(), 'cross-lang-calls-'));
  git(root, 'init', '-q');
  git(root, 'config', 'core.autocrlf', 'false');
  // the build dir is a subdirectory, as POS is inside the monorepo
  const build = join(root, 'android', 'POS');
  for (const [rel, text] of Object.entries(SRC)) {
    mkdirSync(dirname(join(build, rel)), { recursive: true });
    writeFileSync(join(build, rel), text);
  }
  git(root, 'add', '-A');
  git(root, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'src');
  const g = graph();
  for (const e of g.links) delete e._case;
  g.built_at_commit = git(root, 'rev-parse', 'HEAD');
  mkdirSync(join(build, 'graphify-out'));
  const gp = join(build, 'graphify-out', 'graph.json');
  writeFileSync(gp, dumpPyJson(g) + '\n');
  return { root, build, gp };
}
const run = (...args) => spawnSync(process.execPath, [SCRIPT, ...args], { encoding: 'utf8' });

test('CLI: reads the build commit, skips files dirty against it, writes only removals, then is unchanged', () => {
  const { root, build, gp } = repo();
  try {
    // A file edited after the build is not judged from either version: its three
    // receiver drops (Dialog.kt lines 3, 5, 11) are kept. The private rule reads
    // the target file (Base.java, clean), so line 4 still drops.
    writeFileSync(join(build, P, 'Dialog.kt'), SRC[`${P}/Dialog.kt`].replace('fun a() { findViewById', 'fun a() { x.findViewById'));
    const before = readFileSync(gp, 'utf8');
    const dry = run(build, '--dry-run');
    assert.match(dry.stdout, /^CROSS-LANG-CALLS: OK - dropped 9 of 36 inferred Java\/Kotlin call link\(s\) \(anonymous 1, private 1, receiver 6, import 1\) \(dry run\)/);
    assert.equal(readFileSync(gp, 'utf8'), before, 'dry run wrote');
    const r = run(build);
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.match(r.stdout, /\(written\)$/m);
    const after = readFileSync(gp, 'utf8');
    // removals only: every line of the new file appears, in order, in the old one
    const old = before.split('\n');
    let i = 0;
    for (const line of after.split('\n')) { while (i < old.length && old[i] !== line) i++; assert.ok(i < old.length, `added line: ${line}`); i++; }
    assert.match(after, /"confidence_score": 1\.0/, 'floats keep their Python form');
    const again = run(build);
    assert.match(again.stdout, /^CROSS-LANG-CALLS: OK - dropped 0 of 27 .*\(unchanged\)$/m);
    assert.equal(readFileSync(gp, 'utf8'), after);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('CLI: SKIPPED without a build commit or outside git, ERROR without the commit, graph untouched', () => {
  const { root, build, gp } = repo();
  try {
    const text = readFileSync(gp, 'utf8');
    writeFileSync(gp, text.replace(/"built_at_commit": "[0-9a-f]+"/, '"built_at_commit": ""'));
    const before = readFileSync(gp, 'utf8');
    assert.match(run(build).stdout, /^CROSS-LANG-CALLS: SKIPPED - graph.json carries no built_at_commit/);
    assert.equal(readFileSync(gp, 'utf8'), before);
    // A checkout that lacks the build commit is a failure the caller must hear about.
    writeFileSync(gp, text.replace(/"built_at_commit": "[0-9a-f]+"/, '"built_at_commit": "' + 'a'.repeat(40) + '"'));
    const missing = readFileSync(gp, 'utf8');
    const m = run(build);
    assert.equal(m.status, 2, m.stdout);
    assert.match(m.stdout, /^CROSS-LANG-CALLS: ERROR - git diff against aaaaaaaaaaaa failed/);
    assert.equal(readFileSync(gp, 'utf8'), missing);
    const other = mkdtempSync(join(tmpdir(), 'cross-lang-calls-nogit-'));
    try {
      writeFileSync(join(other, 'g.json'), text);
      assert.match(run(other, '--graph', join(other, 'g.json')).stdout, /^CROSS-LANG-CALLS: SKIPPED - .* is not a git checkout/);
      assert.equal(readFileSync(join(other, 'g.json'), 'utf8'), text);
    } finally { rmSync(other, { recursive: true, force: true }); }
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('CLI: SKIPPED on a graph with no Java/Kotlin inferred calls; ERROR on bad JSON', () => {
  const d = mkdtempSync(join(tmpdir(), 'cross-lang-calls-'));
  try {
    writeFileSync(join(d, 'g.json'), '{"nodes": [], "links": []}\n');
    assert.match(run(d, '--graph', join(d, 'g.json')).stdout, /^CROSS-LANG-CALLS: SKIPPED - no inferred Java\/Kotlin call links/);
    writeFileSync(join(d, 'bad.json'), '{nope');
    const r = run(d, '--graph', join(d, 'bad.json'));
    assert.equal(r.status, 2);
    assert.match(r.stdout, /^CROSS-LANG-CALLS: ERROR - /);
  } finally { rmSync(d, { recursive: true, force: true }); }
});
