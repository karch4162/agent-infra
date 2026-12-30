import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readdirSync, writeFileSync, readFileSync, existsSync, rmSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawnSync } from 'node:child_process';
import { remoteOf, resolveRepos } from '../brain/bin/resolve-repos.mjs';
import { assertVault } from '../brain/core/vaults.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const cli = join(root, 'brain/bin/brain.mjs');
const bash = process.platform === 'win32' ? 'C:/Program Files/Git/bin/bash.exe' : 'bash';
function git(cwd, ...args) {
  const r = spawnSync('git', ['-C', cwd, ...args], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  return r.stdout.trim();
}
function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'brain-portable-'));
  t.after(() => rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }));
  const source = join(dir, 'source');
  mkdirSync(join(source, 'wiki'), { recursive: true });
  writeFileSync(join(source, 'wiki/hot.md'), 'Initial context\n');
  writeFileSync(join(source, '.gitignore'), '.brain/\nrepos.local.json\nchats/\n');
  writeFileSync(join(source, '.saveinclude'), readFileSync(join(root, 'brain/templates/saveinclude')));
  git(source, 'init', '-b', 'main');
  git(source, 'config', 'user.name', 'Test'); git(source, 'config', 'user.email', 'test@example.invalid');
  git(source, 'add', '.'); git(source, 'commit', '-m', 'seed');
  const remote = join(dir, 'remote.git');
  git(dir, 'clone', '--bare', source, remote);
  git(source, 'remote', 'add', 'origin', remote);
  const project = join(dir, 'project'); mkdirSync(project);
  const home = join(dir, 'brain-home');
  const env = { ...process.env, BRAIN_HOME: home, BRAIN_ROOT: '', BRAIN_SESSION_ID: '', CLAUDE_PROJECT_DIR: '',
    GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 'test@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 'test@example.invalid' };
  const run = (...args) => {
    const extra = typeof args.at(-1) === 'object' ? args.pop() : {};
    const r = spawnSync(process.execPath, [cli, ...args], { cwd: project, env: { ...env, ...extra }, encoding: 'utf8' });
    let data; try { data = JSON.parse(r.stdout); } catch { data = { output: r.stdout, error: r.stderr }; }
    return { ...data, exit: r.status };
  };
  return { dir, source, remote, project, home, run };
}

test('repo resolution uses origin and accepts linked worktrees', t => {
  const f = fixture(t);
  git(f.source, 'remote', 'add', 'upstream', 'https://github.com/elsewhere/wrong.git');
  const wt = join(f.dir, 'linked'); git(f.source, 'worktree', 'add', '-b', 'test-linked', wt);
  assert.equal(remoteOf(wt), remoteOf(f.source));
  writeFileSync(join(f.source, 'repos.json'), JSON.stringify({ repos: { app: { remote: f.remote } } }));
  writeFileSync(join(f.source, 'repos.local.json'), JSON.stringify({ app: wt }));
  assert.equal(resolveRepos(f.source).paths.get('app'), wt);
  // A repository's first remote in config is not necessarily origin.
  git(f.source, 'remote', 'remove', 'origin'); git(f.source, 'remote', 'add', 'origin', f.remote);
  assert.notEqual(remoteOf(f.source), 'github.com/elsewhere/wrong');
});

test('URL init is repeatable and stores only a local binding in the project', t => {
  const f = fixture(t);
  const a = f.run('init', '--vault', pathToFileURL(f.remote).href);
  assert.equal(a.exit, 0, JSON.stringify(a));
  assert.ok(existsSync(join(a.vault.path, 'wiki/hot.md')));
  assert.equal(f.run('init', '--vault', pathToFileURL(f.remote).href).vault.path, a.vault.path);
  assert.ok(existsSync(join(f.project, '.brain/config.json')));
  assert.equal(existsSync(join(f.project, '.claude')), false);
  assert.match(readFileSync(join(f.project, '.gitignore'), 'utf8'), /\.brain\//);
});

test('a linked worktree outside the project uses the main checkout binding', t => {
  const f = fixture(t);
  git(f.project, 'init', '-b', 'main');
  const a = f.run('init', '--vault', f.source);
  assert.equal(a.exit, 0, JSON.stringify(a));
  git(f.project, 'add', '.gitignore'); git(f.project, '-c', 'user.name=T', '-c', 'user.email=t@example.invalid', 'commit', '-m', 'seed');
  const wt = join(f.dir, 'elsewhere', 'worker'); git(f.project, 'worktree', 'add', '-b', 'worker', wt);
  assert.equal(existsSync(join(wt, '.brain')), false);
  const s = f.run('status', '--project', wt);
  assert.equal(s.exit, 0, JSON.stringify(s));
  assert.equal(resolve(s.vault?.path ?? s.path), resolve(a.vault.path));
});

// INNOV-462: a machine-wide BRAIN_ROOT is the default for unbound projects, not an
// override of a project's own binding.
const canon = p => realpathSync.native(resolve(p)); // a Windows 8.3 short path and its long form compare equal
function vaultOf(f, cwd, env, ...args) {
  const r = spawnSync(process.execPath, [cli, 'status', ...args], { cwd, encoding: 'utf8',
    env: { ...process.env, BRAIN_HOME: f.home, BRAIN_ROOT: '', BRAIN_SESSION_ID: '', CLAUDE_PROJECT_DIR: '', ...env } });
  let data = {}; try { data = JSON.parse(r.stdout); } catch {}
  return { path: data.path && canon(data.path), exit: r.status, err: r.stderr, out: r.stdout };
}
function boundProject(t) {
  const f = fixture(t);
  const other = fixture(t).source; // a second, unrelated vault: the global BRAIN_ROOT
  git(f.project, 'init', '-b', 'main');
  const a = f.run('init', '--vault', f.source);
  assert.equal(a.exit, 0, JSON.stringify(a));
  git(f.project, 'add', '.gitignore'); git(f.project, '-c', 'user.name=T', '-c', 'user.email=t@example.invalid', 'commit', '-m', 'seed');
  return { f, other, bound: canon(a.vault.path) };
}

test('a project binding wins over a global BRAIN_ROOT naming another vault, and says so once (INNOV-462)', t => {
  const { f, other, bound } = boundProject(t);
  const r = vaultOf(f, f.project, { BRAIN_ROOT: other });
  assert.equal(r.exit, 0, r.err);
  assert.equal(r.path, bound);
  const warned = r.err.split(/\r?\n/).filter(l => l.startsWith('VAULT: binding '));
  assert.equal(warned.length, 1, r.err);
  assert.match(warned[0], /overrides BRAIN_ROOT=/);
  // negative control: no BRAIN_ROOT, no warning
  assert.doesNotMatch(vaultOf(f, f.project, {}).err, /VAULT:/);
});

test('a linked worktree with no .brain/ uses the main checkout binding over BRAIN_ROOT (INNOV-462)', t => {
  const { f, other, bound } = boundProject(t);
  const wt = join(f.dir, 'elsewhere', 'worker'); git(f.project, 'worktree', 'add', '-b', 'worker', wt);
  const r = vaultOf(f, wt, { BRAIN_ROOT: other });
  assert.equal(r.exit, 0, r.err);
  assert.equal(r.path, bound);
});

test('an unbound project still honours BRAIN_ROOT, and --vault overrides a binding (INNOV-462)', t => {
  const { f, other, bound } = boundProject(t);
  const loose = join(f.dir, 'loose'); mkdirSync(loose);
  const r = vaultOf(f, loose, { BRAIN_ROOT: other });
  assert.equal(r.exit, 0, r.err);
  assert.equal(r.path, canon(other));
  const v = vaultOf(f, f.project, { BRAIN_ROOT: bound }, '--vault', other);
  assert.equal(v.exit, 0, v.err);
  assert.equal(v.path, canon(other));
  assert.doesNotMatch(v.err, /VAULT:/);
});

test('BRAIN_ROOT at a session worktree of the bound vault is kept, not overridden (INNOV-462)', t => {
  const { f, bound } = boundProject(t);
  const s = f.run('session', 'start', '--session', 'kept-462');
  assert.equal(s.exit, 0, JSON.stringify(s));
  const r = vaultOf(f, f.project, { BRAIN_ROOT: s.path });
  assert.equal(r.exit, 0, r.err);
  assert.equal(r.path, canon(s.path));
  assert.notEqual(r.path, bound);
  assert.doesNotMatch(r.err, /VAULT:/);
});

test('a binding whose vault is not registered fails instead of falling back to BRAIN_ROOT (INNOV-462)', t => {
  const { f, other } = boundProject(t);
  writeFileSync(join(f.project, '.brain/config.json'), JSON.stringify({ version: 1, vault: 'not-registered' }));
  const r = vaultOf(f, f.project, { BRAIN_ROOT: other });
  assert.notEqual(r.exit, 0);
  assert.equal(r.path, undefined);
  assert.match(r.out, /not-registered/);
});

// INNOV-516: the bundled scripts use resolveVault's order too, so a save run from a
// bound project cannot land in the vault a machine-wide BRAIN_ROOT names.
function runScript(f, cwd, name, args = [], env = {}) {
  const r = spawnSync(bash, [join(root, 'brain/bin', name).replace(/\\/g, '/'), ...args], { cwd, encoding: 'utf8',
    env: { ...process.env, BRAIN_HOME: f.home, BRAIN_ROOT: '', REPOS_DIR: '', CLAUDE_PROJECT_DIR: '', CLAUDE_CODE_SESSION_ID: '',
      BRAIN_SESSION_ID: 'save-516', GIT_AUTHOR_NAME: 'T', GIT_AUTHOR_EMAIL: 't@example.invalid', GIT_COMMITTER_NAME: 'T', GIT_COMMITTER_EMAIL: 't@example.invalid', ...env } });
  return { exit: r.status, out: r.stdout, err: r.stderr, warned: r.stderr.split(/\r?\n/).filter(l => l.startsWith('VAULT: binding ')) };
}
const snapshot = vault => [git(vault, 'symbolic-ref', 'HEAD'), git(vault, 'for-each-ref'), git(vault, 'status', '--porcelain', '--ignored')].join('\n');

test('the save flow writes to the bound vault, never the one BRAIN_ROOT names (INNOV-516)', t => {
  const { f, other, bound } = boundProject(t);
  const env = { BRAIN_ROOT: other };
  // Something vault-commit.sh would happily commit if it were pointed at B.
  mkdirSync(join(other, 'logs')); writeFileSync(join(other, 'logs/stray.md'), 'stray\n');
  const before = snapshot(other);

  const start = runScript(f, f.project, 'session.sh', ['--start', 'save'], env);
  assert.equal(start.exit, 0, start.err);
  assert.match(start.out, /^SESSION: OK/, 'the VAULT: line must not displace the verdict on stdout');
  assert.equal(start.warned.length, 1, start.err);
  assert.ok(existsSync(join(bound, '.brain/session.json')), 'session registered in A');

  mkdirSync(join(bound, 'logs')); writeFileSync(join(bound, 'logs/mine.md'), 'mine\n');
  const pin = runScript(f, f.project, 'session.sh', ['--print-pin'], env).out.match(/^ {2}pin: (.+)$/m)[1].trim();
  const commit = runScript(f, f.project, 'vault-commit.sh', ['-m', 'save: test', '--pin', pin], env);
  assert.equal(commit.exit, 0, commit.err);
  assert.equal(commit.warned.length, 1, 'children inherit the resolved vault and stay quiet: ' + commit.err);
  assert.match(git(bound, 'show', '--name-only', '--format=', 'HEAD'), /logs\/mine\.md/);
  assert.equal(snapshot(other), before, 'B is untouched');
});

test('scripts honour BRAIN_ROOT from an unbound directory and at a session worktree of the bound vault (INNOV-516)', t => {
  const { f, other, bound } = boundProject(t);
  const loose = join(f.dir, 'loose'); mkdirSync(loose);
  const a = runScript(f, loose, 'session.sh', ['--start', 'save'], { BRAIN_ROOT: other });
  assert.equal(a.exit, 0, a.err);
  assert.equal(a.warned.length, 0);
  assert.ok(existsSync(join(other, '.brain/session.json')));
  // From inside a vault with no binding and no BRAIN_ROOT, the vault is the cwd.
  assert.match(runScript(f, other, 'session.sh', ['--status']).out, /^SESSION: OK/);

  const s = f.run('session', 'start', '--session', 'kept-516');
  assert.equal(s.exit, 0, JSON.stringify(s));
  writeFileSync(join(s.path, 'wiki/in-session.md'), 'x\n');
  const kept = runScript(f, f.project, 'changed-wiki-notes.sh', [], { BRAIN_ROOT: s.path });
  assert.equal(kept.warned.length, 0, kept.err);
  assert.match(kept.out, /wiki\/in-session\.md/);
  assert.equal(existsSync(join(bound, 'wiki/in-session.md')), false);
});

test('an unresolvable binding stops every save script in its own verdict, CRLF config included (INNOV-516)', t => {
  const { f, other } = boundProject(t);
  writeFileSync(join(f.project, '.brain/config.json'), '{"version":1,\r\n"vault":"not-registered"}\r\n');
  const before = snapshot(other);
  const env = { BRAIN_ROOT: other };
  const expect = { 'session.sh': [['--start', 'save'], 1, /^SESSION: REFUSED - .*not-registered/], 'check-freshness.sh': [[], 1, /^FRESHNESS: BLOCKED - .*not-registered/],
    'write-hot.sh': [['--pin'], 1, /^HOT-WRITE: REFUSED - .*not-registered/], 'vault-commit.sh': [['-m', 'x'], 1, /^VAULT-COMMIT: REFUSED - .*not-registered/],
    'land-save.sh': [[], 0, /^LAND: SKIPPED - .*not-registered/], 'reap-branches.sh': [[], 1, /^REAP: REFUSED - .*not-registered/] };
  for (const [name, [args, exit, first]] of Object.entries(expect)) {
    const r = runScript(f, f.project, name, args, env);
    assert.equal(r.exit, exit, `${name}: ${r.out}${r.err}`);
    assert.match(name === 'land-save.sh' ? r.out : r.err, first, name);
  }
  assert.equal(snapshot(other), before, 'B is untouched');
});

test('an overridden BRAIN_ROOT takes its REPOS_DIR with it, for .mjs scripts too (INNOV-516)', t => {
  const { f, other, bound } = boundProject(t);
  const repos = join(f.dir, 'repos'); mkdirSync(repos);
  assert.equal(f.run('init', '--vault', f.source, '--repos-dir', repos).exit, 0);
  // The save skill copies into repo checkouts, so status must say where the bound vault's are.
  const st = spawnSync(process.execPath, [cli, 'status', '--project', '.'], { cwd: f.project, encoding: 'utf8',
    env: { ...process.env, BRAIN_HOME: f.home, BRAIN_ROOT: other, REPOS_DIR: other } });
  assert.equal(canon(JSON.parse(st.stdout).reposDir), canon(repos));
  const lib = pathToFileURL(join(root, 'brain/bin/lib/vault.mjs')).href;
  const probe = env => {
    const r = spawnSync(process.execPath, ['--input-type=module', '-e', `import { scriptVault } from ${JSON.stringify(lib)}; console.log(JSON.stringify([scriptVault(), process.env.REPOS_DIR]))`],
      { cwd: f.project, encoding: 'utf8', env: { ...process.env, BRAIN_HOME: f.home, CLAUDE_PROJECT_DIR: '', ...env } });
    assert.equal(r.status, 0, r.stderr);
    return JSON.parse(r.stdout);
  };
  const [vault, dir] = probe({ BRAIN_ROOT: other, REPOS_DIR: other });
  assert.equal(canon(vault), bound); assert.equal(canon(dir), canon(repos));
  // The skills prefix BRAIN_ROOT=<bound vault>: its registered repos dir must still apply.
  const [kept, keptDir] = probe({ BRAIN_ROOT: bound, REPOS_DIR: other });
  assert.equal(kept, bound); assert.equal(canon(keptDir), canon(repos));

  // No repos dir registered: another vault's is dropped, one nobody contradicts stands.
  const registry = join(f.home, 'registry.json'), data = JSON.parse(readFileSync(registry, 'utf8'));
  for (const v of data.vaults) delete v.reposDir;
  writeFileSync(registry, JSON.stringify(data));
  assert.equal(probe({ BRAIN_ROOT: other, REPOS_DIR: other })[1], null);
  assert.equal(probe({ BRAIN_ROOT: bound, REPOS_DIR: other })[1], other);
  assert.equal(probe({ BRAIN_ROOT: '', REPOS_DIR: other })[1], other);
  const sh = env => spawnSync(bash, ['-c', '. "$1/brain/bin/lib/vault.sh"; resolve_vault X; echo "${REPOS_DIR-unset}"', '_', root.replace(/\\/g, '/')],
    { cwd: f.project, encoding: 'utf8', env: { ...process.env, BRAIN_HOME: f.home, CLAUDE_PROJECT_DIR: '', REPOS_DIR: 'ambient', ...env } }).stdout.trim();
  assert.equal(sh({ BRAIN_ROOT: other }), 'unset');
  assert.equal(sh({ BRAIN_ROOT: bound }), 'ambient');
});

test('the env pair the skills pass keeps another vault\'s repos dir out, and so does --vault (INNOV-516)', t => {
  const { f, other, bound } = boundProject(t);
  const status = (cwd, env, ...args) => {
    const r = spawnSync(process.execPath, [cli, 'status', ...args], { cwd, encoding: 'utf8', env: { ...process.env, BRAIN_HOME: f.home, CLAUDE_PROJECT_DIR: '', ...env } });
    assert.equal(r.status, 0, r.stdout); return JSON.parse(r.stdout);
  };
  const sh = (cwd, env) => spawnSync(bash, ['-c', '. "$1/brain/bin/lib/vault.sh"; resolve_vault X; echo "[${REPOS_DIR:-}]"', '_', root.replace(/\\/g, '/')],
    { cwd, encoding: 'utf8', env: { ...process.env, BRAIN_HOME: f.home, CLAUDE_PROJECT_DIR: '', ...env } }).stdout.trim();
  const ambient = { BRAIN_ROOT: other, REPOS_DIR: other };
  const s = status(f.project, ambient);
  assert.equal(s.reposDir, undefined);
  for (const cwd of [f.project, bound]) assert.equal(sh(cwd, { BRAIN_ROOT: s.path, REPOS_DIR: s.reposDir || '' }), '[]', cwd);
  for (const name of readdirSync(join(root, 'brain/skills'))) {
    const text = readFileSync(join(root, 'brain/skills', name, 'SKILL.md'), 'utf8');
    if (text.includes('Resolve the vault root first')) assert.match(text, /`BRAIN_ROOT=<vault> REPOS_DIR=<repos>`/, name);
  }

  // A legacy binding carries its own repos dir; --vault naming another vault must not take it.
  const legacy = join(f.dir, 'legacy'); mkdirSync(join(legacy, '.claude'), { recursive: true });
  writeFileSync(join(legacy, '.claude/settings.local.json'), JSON.stringify({ env: { BRAIN_ROOT: bound, REPOS_DIR: 'A-repos' } }));
  assert.equal(status(legacy, { BRAIN_ROOT: bound, REPOS_DIR: 'A-repos' }, '--vault', other).reposDir, undefined);
  assert.equal(status(legacy, { BRAIN_ROOT: '', REPOS_DIR: '' }, '--vault', other).reposDir || undefined, undefined);
  // controls: --vault naming the bound vault keeps the binding's; an ambient one nobody contradicts stands
  assert.equal(status(legacy, { BRAIN_ROOT: '', REPOS_DIR: '' }, '--vault', bound).reposDir, 'A-repos');
  assert.equal(status(f.dir, { BRAIN_ROOT: '', REPOS_DIR: 'mine' }, '--vault', other).reposDir, 'mine');
});

test('a vault whose remote changed since registration is refused even when BRAIN_ROOT names its path (INNOV-516)', t => {
  const { f, bound } = boundProject(t);
  const registered = JSON.parse(readFileSync(join(f.home, 'registry.json'), 'utf8')).vaults[0].path;
  assert.equal(runScript(f, f.project, 'session.sh', ['--status'], { BRAIN_ROOT: registered }).exit, 0); // control
  git(bound, 'remote', 'set-url', 'origin', 'https://github.com/elsewhere/replacement.git');
  const s = vaultOf(f, f.project, { BRAIN_ROOT: registered });
  assert.notEqual(s.exit, 0); assert.match(s.out, /remote changed since registration/);
  const r = runScript(f, f.project, 'session.sh', ['--status'], { BRAIN_ROOT: registered });
  assert.equal(r.exit, 1, r.out); assert.match(r.err, /SESSION: REFUSED - .*remote changed since registration/);
});

test('a broken bound vault refuses an override, and doctor still reaches it by name (INNOV-516)', t => {
  const { f, other, bound } = boundProject(t);
  rmSync(join(bound, '.saveinclude'));
  const save = runScript(f, f.project, 'session.sh', ['--start', 'save'], { BRAIN_ROOT: other });
  assert.equal(save.exit, 1); assert.match(save.err, /SESSION: REFUSED - Expected a Brain vault/);
  assert.equal(existsSync(join(other, '.brain')), false);
  const doctor = runScript(f, f.project, 'check-allowlist.sh', [], { BRAIN_ROOT: bound });
  assert.equal(doctor.exit, 1); assert.match(doctor.err, /^ALLOWLIST: INCOMPLETE - .*\.saveinclude/);
  assert.doesNotMatch(doctor.err, /Expected a Brain vault/);
});

test('without node a script keeps its env unless the project shows a binding (INNOV-516)', t => {
  const { f, other } = boundProject(t);
  const loose = join(f.dir, 'loose'); mkdirSync(loose);
  // An empty function named node still satisfies command -v, so hide it from command itself.
  const sh = cwd => spawnSync(bash, ['-c', 'command() { [[ "$2" == node ]] && return 1; builtin command "$@"; }; . "$1/brain/bin/lib/vault.sh"; resolve_vault "X: REFUSED"; echo "$VAULT"', '_', root.replace(/\\/g, '/')],
    { cwd, encoding: 'utf8', env: { ...process.env, BRAIN_HOME: f.home, CLAUDE_PROJECT_DIR: '', BRAIN_ROOT: other } });
  const free = sh(loose);
  assert.equal(free.status, 0, free.stderr); assert.equal(free.stdout.trim(), other);
  const wt = join(f.dir, 'elsewhere', 'worker'); git(f.project, 'worktree', 'add', '-b', 'worker', wt);
  const sub = join(f.project, 'src'); mkdirSync(sub);
  const legacy = join(f.dir, 'legacy'); mkdirSync(join(legacy, '.claude'), { recursive: true });
  writeFileSync(join(legacy, '.claude/settings.local.json'), JSON.stringify({ env: { BRAIN_ROOT: f.source } }));
  for (const cwd of [f.project, sub, wt, legacy]) {
    const r = sh(cwd);
    assert.equal(r.status, 1, cwd + r.stdout); assert.match(r.stderr, /^X: REFUSED - .*node is not on PATH/);
  }
});

test('no bundled script resolves the vault around lib/vault (INNOV-516)', () => {
  const direct = /BRAIN_ROOT:-\$\{?(CLAUDE_PROJECT_DIR|PWD)|process\.env\.BRAIN_ROOT \|\|/;
  assert.match('VAULT="${BRAIN_ROOT:-${CLAUDE_PROJECT_DIR:-$PWD}}"', direct); // the shapes it must catch
  assert.match('process.env.BRAIN_ROOT || process.cwd()', direct);
  const bin = join(root, 'brain/bin');
  assert.deepEqual(readdirSync(bin).filter(n => /\.(sh|mjs)$/.test(n) && direct.test(readFileSync(join(bin, n), 'utf8'))), []);
});

test('sync advances clean snapshots and preserves dirty or diverged work', t => {
  const f = fixture(t); const a = f.run('init', '--vault', pathToFileURL(f.remote).href);
  assert.equal(a.exit, 0, JSON.stringify(a));
  writeFileSync(join(f.source, 'wiki/hot.md'), 'Updated context\n');
  git(f.source, 'add', '.'); git(f.source, 'commit', '-m', 'update'); git(f.source, 'push', 'origin', 'main');
  assert.equal(f.run('sync').state, 'updated');
  assert.equal(readFileSync(join(a.vault.path, 'wiki/hot.md'), 'utf8').trim(), 'Updated context');
  writeFileSync(join(a.vault.path, 'wiki/hot.md'), 'Unpublished\n');
  assert.equal(f.run('sync').state, 'local-changes');
  assert.equal(readFileSync(join(a.vault.path, 'wiki/hot.md'), 'utf8'), 'Unpublished\n');
  git(a.vault.path, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-am', 'local');
  writeFileSync(join(f.source, 'wiki/hot.md'), 'Remote edit\n');
  git(f.source, 'commit', '-am', 'remote'); git(f.source, 'push', 'origin', 'main');
  assert.equal(f.run('sync').state, 'diverged');
});

test('independent sessions get isolated indexes and repeatable worktrees', t => {
  const f = fixture(t); const init = f.run('init', '--vault', pathToFileURL(f.remote).href);
  assert.equal(init.exit, 0, JSON.stringify(init));
  const a = f.run('session', 'start', '--session', 'codex-one');
  const b = f.run('session', 'start', '--session', 'grok-two');
  assert.equal(a.exit, 0, JSON.stringify(a)); assert.equal(b.exit, 0, JSON.stringify(b));
  assert.notEqual(a.path, b.path); assert.notEqual(git(a.path, 'rev-parse', '--git-path', 'index'), git(b.path, 'rev-parse', '--git-path', 'index'));
  writeFileSync(join(a.path, 'wiki/hot.md'), 'A work in progress\n');
  assert.equal(readFileSync(join(b.path, 'wiki/hot.md'), 'utf8').trim(), 'Initial context');
  assert.equal(f.run('session', 'start', '--session', 'codex-one').path, a.path);
  assert.equal(f.run('session', 'end', '--session', 'codex-one').state, 'retained');
  assert.ok(existsSync(join(a.path, 'wiki/hot.md')));
});

// INNOV-471: wiki/graphify-out/ is gitignored, so a session worktree started cold
// and a 5c build there re-extracted every note. The session must see the base
// checkout's semantic cache, write back into it, and stay clean.
test('a session worktree shares the base checkout semantic cache', t => {
  const f = fixture(t);
  writeFileSync(join(f.source, '.gitignore'), '.brain/\nrepos.local.json\nchats/\nwiki/graphify-out/\n');
  git(f.source, 'commit', '-am', 'ignore the wiki cache'); git(f.source, 'push', 'origin', 'main');
  const init = f.run('init', '--vault', pathToFileURL(f.remote).href);
  assert.equal(init.exit, 0, JSON.stringify(init));
  const rel = 'wiki/graphify-out/cache/semantic';
  mkdirSync(join(init.vault.path, rel), { recursive: true });
  writeFileSync(join(init.vault.path, rel, 'base.json'), '{}');
  const s = f.run('session', 'start', '--session', 'cache-one');
  assert.equal(s.exit, 0, JSON.stringify(s));
  assert.ok(existsSync(join(s.path, rel, 'base.json')), 'session sees the base cache entry');
  writeFileSync(join(s.path, rel, 'session.json'), '{}');
  assert.ok(existsSync(join(init.vault.path, rel, 'session.json')), 'a session extraction lands in the base cache');
  assert.equal(git(s.path, 'status', '--porcelain'), '', 'the link leaves the session clean');
  assert.equal(f.run('session', 'start', '--session', 'cache-one').exit, 0, 'resuming over the link is idempotent');
  // The documented cleanup must unlink the junction, never walk it into the base.
  git(init.vault.path, 'worktree', 'remove', s.path);
  assert.ok(existsSync(join(init.vault.path, rel, 'base.json')), 'git worktree remove leaves the base cache intact');
  assert.ok(existsSync(join(init.vault.path, rel, 'session.json')));
});

// The first session on a vault with no cache yet must still share: otherwise its
// extractions stay in its own worktree and every later session starts cold.
test('the first session creates the shared cache when the base has none', t => {
  const f = fixture(t);
  writeFileSync(join(f.source, '.gitignore'), '.brain/\nrepos.local.json\nchats/\nwiki/graphify-out/\n');
  git(f.source, 'commit', '-am', 'ignore the wiki cache'); git(f.source, 'push', 'origin', 'main');
  const init = f.run('init', '--vault', pathToFileURL(f.remote).href);
  const rel = 'wiki/graphify-out/cache/semantic';
  const s = f.run('session', 'start', '--session', 'cache-first');
  assert.equal(s.exit, 0, JSON.stringify(s));
  writeFileSync(join(s.path, rel, 'first.json'), '{}');
  assert.ok(existsSync(join(init.vault.path, rel, 'first.json')), 'the first extraction lands in the base cache');
  assert.equal(git(init.vault.path, 'status', '--porcelain'), '', 'the created base cache is ignored');
  const next = f.run('session', 'start', '--session', 'cache-next');
  assert.ok(existsSync(join(next.path, rel, 'first.json')), 'the next session starts warm');
});

// Without the ignore, creating a base cache would dirty the base and block sessions.
test('a vault that does not ignore the wiki cache gets no base cache created', t => {
  const f = fixture(t); const init = f.run('init', '--vault', pathToFileURL(f.remote).href);
  const s = f.run('session', 'start', '--session', 'cache-unignored');
  assert.equal(s.exit, 0, JSON.stringify(s));
  assert.equal(existsSync(join(init.vault.path, 'wiki/graphify-out')), false);
  assert.equal(git(s.path, 'status', '--porcelain'), '');
});

test('bad vaults and credential-bearing URLs do not bind a project', t => {
  const f = fixture(t);
  assert.equal(f.run('init', '--vault', f.project).exit, 1);
  assert.equal(f.run('init', '--vault', 'https://secret:token@github.com/org/vault').exit, 1);
  assert.equal(existsSync(join(f.project, '.brain/config.json')), false);
});

// INNOV-297: a legacy registry entry still carrying the retired governance block
// (egress/access/graphifyignore) migrates: its tracker comes over, the block does not.
test('a legacy registry entry with a governance block still migrates, without it', t => {
  const f = fixture(t);
  const legacyHome = join(f.dir, 'legacy-home');
  mkdirSync(join(legacyHome, '.claude/brain'), { recursive: true });
  writeFileSync(join(legacyHome, '.claude/brain/registry.json'), JSON.stringify({ vaults: [{
    path: assertVault(f.source), tracker: { type: 'jira', project: 'X' },
    governance: { egress: 'off', access: 'eng-only', graphifyignore: 'strict' } }] }));
  const r = f.run('init', '--vault', f.source, { HOME: legacyHome, USERPROFILE: legacyHome });
  assert.equal(r.exit, 0, JSON.stringify(r));
  const entry = JSON.parse(readFileSync(join(f.home, 'registry.json'), 'utf8')).vaults[0];
  assert.deepEqual(entry.tracker, { type: 'jira', project: 'X' });
  assert.equal('governance' in entry, false);
});

// A Windows short name (C:\Users\RUNNER~1\) or off-case path must still bind: git
// reports the long canonical path, so a non-canonical compare refuses the vault
// outright. Case is the portable stand-in for the 8.3 name the CI runner supplies.
test('a non-canonical vault path still binds', { skip: process.platform !== 'win32' && 'Windows path canonicalization' }, t => {
  const f = fixture(t);
  const offCase = f.source.replace(/source$/, 'SOURCE');
  assert.notEqual(offCase, f.source);
  assert.equal(assertVault(offCase), assertVault(f.source));
});

test('hot pins belong to sessions and concurrent writes honor a lock', t => {
  const f = fixture(t);
  const hot = (id, ...args) => spawnSync(bash, [join(root, 'brain/bin/write-hot.sh').replace(/\\/g, '/'), ...args], {
    encoding: 'utf8', env: { ...process.env, BRAIN_ROOT: f.source.replace(/\\/g, '/'), BRAIN_SESSION_ID: id },
  });
  const next = join(f.dir, 'next.md').replace(/\\/g, '/'); writeFileSync(next, 'First edit\n');
  assert.equal(hot('a', '--pin').status, 0);
  assert.equal(hot('b', '--pin').status, 0);
  assert.equal(hot('b', '--write', next).status, 0);
  writeFileSync(next, 'Stale edit\n');
  assert.equal(hot('a', '--write', next).status, 1, 'B must not advance A pin');
  assert.equal(readFileSync(join(f.source, 'wiki/hot.md'), 'utf8'), 'First edit\n');
  mkdirSync(join(f.source, '.brain/hot-write.lock'));
  assert.equal(hot('b', '--write', next).status, 1, 'writer must refuse while lock exists');
  assert.equal(readFileSync(join(f.source, 'wiki/hot.md'), 'utf8'), 'First edit\n');
});

test('save applies once, keeps trust boundaries, and can be resumed by another host', t => {
  const f = fixture(t); assert.equal(f.run('init', '--vault', pathToFileURL(f.remote).href).exit, 0);
  const prep = f.run('save', 'prepare', '--session', 'writer');
  assert.equal(prep.exit, 0, JSON.stringify(prep));
  const payload = join(f.dir, 'save.json');
  writeFileSync(payload, JSON.stringify({ preparation: prep.preparation, title: 'Portable memory', summary: 'Implemented shared routing.',
    decisions: ['Identify vaults by Git remote.'], pending: ['Verify cloud installation.'], files: ['brain/core/vaults.mjs'], hot: '# Current focus\nShared routing is ready.\n' }));
  const saved = f.run('save', 'apply', '--session', 'writer', '--input', payload);
  assert.equal(saved.exit, 0, JSON.stringify(saved)); assert.equal(saved.state, 'saved-locally');
  assert.equal(f.run('save', 'apply', '--session', 'writer', '--input', payload).commit, saved.commit);
  const context = f.run('context', '--session', 'writer', '--task', 'routing');
  assert.equal(context.exit, 0, JSON.stringify(context));
  assert.match(JSON.stringify(context), /Identify vaults by Git remote/);
  assert.equal(git(prep.path, 'status', '--porcelain'), '');
  assert.equal(git(f.source, 'rev-parse', 'HEAD'), git(f.source, 'rev-parse', 'main'));
});

test('save refuses an externally changed hot cache and never overwrites it', t => {
  const f = fixture(t); f.run('init', '--vault', pathToFileURL(f.remote).href);
  const prep = f.run('save', 'prepare', '--session', 'writer'); assert.equal(prep.exit, 0, JSON.stringify(prep));
  writeFileSync(join(prep.path, 'wiki/hot.md'), 'Other writer\n');
  const payload = join(f.dir, 'save.json');
  writeFileSync(payload, JSON.stringify({ preparation: prep.preparation, title: 'Stale', summary: 'stale', hot: 'Overwrite\n' }));
  assert.equal(f.run('save', 'apply', '--session', 'writer', '--input', payload).exit, 1);
  assert.equal(readFileSync(join(prep.path, 'wiki/hot.md'), 'utf8'), 'Other writer\n');
});

// INNOV-339: the portable resume carries the same Backlog: line /brain:resume
// prints, from the one copy of the counting rules in resume-brief.sh --backlog.
test('resume reports the harvest backlog, omits it when empty, and survives a failing helper', t => {
  const f = fixture(t);
  mkdirSync(join(f.source, 'logs'), { recursive: true });
  writeFileSync(join(f.source, 'logs/2026-11-18-seed.md'), 'Seed log\n');
  git(f.source, 'add', 'logs/2026-11-18-seed.md'); git(f.source, 'commit', '-m', 'add resume log'); git(f.source, 'push', 'origin', 'main');
  const a = f.run('init', '--vault', pathToFileURL(f.remote).href);
  assert.equal(a.exit, 0, JSON.stringify(a));
  const empty = f.run('resume');
  assert.equal(empty.exit, 0, JSON.stringify(empty));
  assert.equal('backlog' in empty, false, 'no digests and no drafts: the field is omitted');
  assert.deepEqual(empty.logs, [{ path: 'logs/2026-11-18-seed.md', saver: 'Test', date: '11-18' }]);
  mkdirSync(join(a.vault.path, 'chats/app'), { recursive: true });
  // CRLF: the vault is autocrlf, so an LF-only digest would be a false green.
  writeFileSync(join(a.vault.path, 'chats/app/x.md'), '---\r\nstatus: raw\r\ndate: 2020-01-01\r\n---\r\n');
  const full = f.run('resume');
  assert.equal(full.exit, 0, JSON.stringify(full));
  assert.match(full.backlog, /^Harvest: 1 raw \/ 0 ingested, newest 2020-01-01 \(\d+ days old\)$/);
  assert.equal('backlog' in f.run('context'), false, 'context stays a purely local read');
  // Negative control: the line is context, never a gate. Drop the catch and this fails.
  const broken = f.run('resume', { BRAIN_BASH: join(f.dir, 'no-such-bash') });
  assert.equal(broken.exit, 0, JSON.stringify(broken));
  assert.equal(broken.state, 'context');
  assert.equal('backlog' in broken, false);
  assert.equal('logs' in broken, false, 'a failed helper drops attribution, not resume');
});

test('graph build without --session commits the mirror on a managed session branch and leaves the base clean (INNOV-415)', t => {
  const f = fixture(t);
  const bound = f.run('init', '--vault', pathToFileURL(f.remote).href); assert.equal(bound.exit, 0, JSON.stringify(bound));
  const base = bound.vault.path; // the clone under BRAIN_HOME, not the fixture source
  mkdirSync(join(f.project, 'src')); writeFileSync(join(f.project, 'src/a.js'), 'export const a = 1;'); writeFileSync(join(f.project, '.gitignore'), 'graphify-out/\n.graphifyignore\n');
  git(f.project, 'init', '-b', 'main'); git(f.project, 'add', '.'); git(f.project, 'commit', '-m', 'seed');
  const fake = join(f.dir, 'fake-graphify.mjs');
  writeFileSync(fake, `import { mkdirSync, writeFileSync } from 'node:fs';
if (process.argv[2] === '--version') { console.log('graphify 0.0.0-fake'); process.exit(0); }
mkdirSync('graphify-out', { recursive: true });
writeFileSync('graphify-out/graph.json', JSON.stringify({ nodes: [{ id: 'a', label: 'a', source_file: 'src/a.js', community: 0 }], links: [] }));`);
  const env = { BRAIN_GRAPHIFY: JSON.stringify([process.execPath, fake]) };
  const built = f.run('graph', 'build', '--root', f.project, '--stack', 'node-ts', env);
  assert.equal(built.state, 'built', JSON.stringify(built));
  assert.equal(built.sync.state, 'synced', built.sync.output);
  assert.equal(built.commit.state, 'committed', built.commit.output);
  assert.match(built.session.id, /^[0-9a-f-]{36}$/); assert.match(built.session.branch, /^brain\/session-/);
  assert.equal(git(base, 'status', '--porcelain'), '', 'base checkout untouched');
  assert.match(git(base, 'branch', '--list', 'brain/session-*'), /brain\/session-/);
  assert.match(git(built.session.path, 'log', '-1', '--format=%s'), /graph mirror/);
  assert.ok(existsSync(join(built.session.path, 'graphify/project/graph.json')));
  assert.equal(git(built.session.path, 'status', '--porcelain'), '', 'nothing left uncommitted in the worktree');
  // The returned id carries the conversation into the save.
  assert.equal(f.run('save', 'prepare', '--session', built.session.id).state, 'prepared');
  // A dirty base refuses with a non-destructive remedy, never a bare 'resolve it'.
  writeFileSync(join(base, 'stray.md'), 'x');
  const refused = f.run('session', 'start', '--session', 'another');
  assert.equal(refused.state, 'error');
  assert.match(refused.error, /local-changes/); assert.match(refused.error, /Do not discard/); assert.match(refused.error, /stash push --include-untracked/);
});

test('graph build takes a subPath folder of a checkout and publishes under its repos.json name (INNOV-451)', t => {
  const f = fixture(t);
  // hub: one checkout, a bare row plus subPath rows. CRLF on purpose: the vault is autocrlf.
  const remote = 'https://github.com/acme/hub.git';
  writeFileSync(join(f.source, 'repos.json'), JSON.stringify({ repos: { hub: { remote }, 'hub-frontend': { remote, subPath: 'frontend' }, 'hub-core': { remote, subPath: 'services/core' }, 'hub-docs': { remote, subPath: 'docs' } } }, null, 2).replace(/\n/g, '\r\n'));
  git(f.source, 'add', 'repos.json'); git(f.source, 'commit', '-m', 'repos'); git(f.source, 'push', 'origin', 'main');
  const bound = f.run('init', '--vault', pathToFileURL(f.remote).href); assert.equal(bound.exit, 0, JSON.stringify(bound));
  for (const d of ['frontend/src', 'services/core/src']) mkdirSync(join(f.project, d), { recursive: true });
  writeFileSync(join(f.project, 'frontend/src/a.js'), 'export const a = 1;'); writeFileSync(join(f.project, 'services/core/src/b.js'), 'export const b = 1;');
  writeFileSync(join(f.project, '.gitignore'), 'graphify-out/\n.graphifyignore\n');
  // An scp-style origin: the match is on the normalized remote, not the spelling.
  git(f.project, 'init', '-b', 'main'); git(f.project, 'remote', 'add', 'origin', 'git@github.com:acme/hub.git'); git(f.project, 'add', '.'); git(f.project, 'commit', '-m', 'seed');
  const fake = join(f.dir, 'fake-graphify.mjs');
  writeFileSync(fake, `import { mkdirSync, writeFileSync } from 'node:fs';
if (process.argv[2] === '--version') { console.log('graphify 0.0.0-fake'); process.exit(0); }
mkdirSync('graphify-out', { recursive: true });
writeFileSync('graphify-out/graph.json', JSON.stringify({ nodes: [{ id: 'a', label: 'a', source_file: 'src/a.js', community: 0 }], links: [] }));`);
  const env = { BRAIN_GRAPHIFY: JSON.stringify([process.execPath, fake]) };
  const built = f.run('graph', 'build', '--root', join(f.project, 'frontend'), '--stack', 'node-ts', env);
  assert.equal(built.state, 'built', JSON.stringify(built));
  assert.equal(built.name, 'hub-frontend');
  assert.equal(built.sync.state, 'synced', built.sync.output);
  assert.equal(built.commit.state, 'committed', built.commit.output);
  const wt = built.session.path;
  assert.ok(existsSync(join(wt, 'graphify/hub-frontend/graph.json')), 'published under the repos.json name');
  assert.ok(existsSync(join(wt, 'graphify/hub-frontend/.graphifyignore')), 'carve-out under the repos.json name');
  assert.ok(!existsSync(join(wt, 'graphify/frontend')), 'never under the folder basename');
  assert.ok(!existsSync(join(wt, 'repos.local.json')), 'the sync hint is not left behind');
  assert.equal(git(wt, 'status', '--porcelain'), '', 'worktree left clean');
  // A nested subPath resolves the same way, in the same session.
  const core = f.run('graph', 'build', '--root', join(f.project, 'services/core'), '--stack', 'node-ts', '--session', built.session.id, env);
  assert.equal(core.name, 'hub-core', JSON.stringify(core));
  assert.equal(core.sync.state, 'synced', core.sync.output);
  assert.ok(existsSync(join(wt, 'graphify/hub-core/graph.json')));
  // The checkout root of mirrored subPath rows is not a mirror: name them instead of seeding graphify/hub.
  const top = f.run('graph', 'build', '--root', f.project, '--session', built.session.id, env);
  assert.equal(top.state, 'error', JSON.stringify(top));
  assert.match(top.error, /hub-frontend/); assert.match(top.error, /services\/core/);
  assert.doesNotMatch(top.error, /hub-docs/, 'a subPath row with no mirror is an anchor alias, not a build target');
  assert.ok(!existsSync(join(wt, 'graphify/hub')), 'no bogus root mirror');
  // Not a checkout at all is still refused.
  mkdirSync(join(f.dir, 'loose'));
  assert.match(f.run('graph', 'build', '--root', join(f.dir, 'loose'), '--stack', 'node-ts', '--vault', bound.vault.path, env).error, /git checkout/);
});

test('land puts a session save on the default branch without GitHub: fast-forward push with a bare origin, local fast-forward with none (INNOV-416)', t => {
  const f = fixture(t);
  const save = (id, title) => {
    assert.equal(f.run('session', 'start', '--session', id).state, 'active');
    const prep = f.run('save', 'prepare', '--session', id); assert.equal(prep.state, 'prepared', JSON.stringify(prep));
    const payload = join(f.dir, `${id}.json`);
    writeFileSync(payload, JSON.stringify({ preparation: prep.preparation, title, summary: 'summary', hot: 'Current focus\n' }));
    const saved = f.run('save', 'apply', '--session', id, '--input', payload); assert.equal(saved.state, 'saved-locally', JSON.stringify(saved));
    return saved.commit;
  };
  // 1. The fixture remote is a local bare repo: not GitHub, so the landing is a fast-forward push.
  const bound = f.run('init', '--vault', pathToFileURL(f.remote).href); assert.equal(bound.exit, 0, JSON.stringify(bound));
  assert.equal(f.run('status').landing, 'fast-forward');
  const commit = save('writer', 'Landed over a bare origin');
  const landed = f.run('land', '--session', 'writer');
  assert.equal(landed.state, 'merged', JSON.stringify(landed));
  assert.match(landed.verdict, /^LAND: MERGED \(fast-forward\)/);
  assert.equal(git(f.remote, 'rev-parse', 'main'), commit, 'origin main is the save');
  assert.equal(landed.sync.state, 'updated', JSON.stringify(landed.sync));
  assert.equal(git(bound.vault.path, 'rev-parse', 'HEAD'), commit, 'base checkout followed');
  assert.equal(f.run('land', '--session', 'missing').state, 'error');
  // 2. A vault that is just a folder under git, no origin at all: the base checkout is fast-forwarded.
  const folder = join(f.dir, 'folder-vault'); mkdirSync(join(folder, 'wiki'), { recursive: true });
  writeFileSync(join(folder, 'wiki/hot.md'), 'Initial\n'); writeFileSync(join(folder, '.gitignore'), '.brain/\n');
  writeFileSync(join(folder, '.saveinclude'), readFileSync(join(root, 'brain/templates/saveinclude')));
  git(folder, 'init', '-b', 'main'); git(folder, 'config', 'user.name', 'Test'); git(folder, 'config', 'user.email', 'test@example.invalid');
  git(folder, 'add', '.'); git(folder, 'commit', '-m', 'seed');
  const project2 = join(f.dir, 'project2'); mkdirSync(project2);
  const run2 = (...args) => { const r = spawnSync(process.execPath, [cli, ...args], { cwd: project2, env: { ...process.env, BRAIN_HOME: f.home, BRAIN_ROOT: '', BRAIN_SESSION_ID: '', CLAUDE_PROJECT_DIR: '', GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 'test@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 'test@example.invalid' }, encoding: 'utf8' }); try { return JSON.parse(r.stdout); } catch { return { output: r.stdout, error: r.stderr, state: 'error' }; } };
  assert.equal(run2('init', '--vault', folder).state, 'bound');
  assert.equal(run2('status').landing, 'local');
  assert.equal(run2('session', 'start', '--session', 'solo').state, 'active', 'a no-origin vault can start a session');
  const prep = run2('save', 'prepare', '--session', 'solo'); assert.equal(prep.state, 'prepared', JSON.stringify(prep));
  const payload = join(f.dir, 'solo.json');
  writeFileSync(payload, JSON.stringify({ preparation: prep.preparation, title: 'Landed locally', summary: 'summary', hot: 'Current focus\n' }));
  const saved = run2('save', 'apply', '--session', 'solo', '--input', payload); assert.equal(saved.state, 'saved-locally', JSON.stringify(saved));
  const local = run2('land', '--session', 'solo');
  assert.equal(local.state, 'merged', JSON.stringify(local));
  assert.match(local.verdict, /^LAND: MERGED \(local\)/);
  assert.equal(git(folder, 'rev-parse', 'main'), saved.commit, 'the folder vault main is the save');
  assert.equal(git(folder, 'status', '--porcelain'), '');
});

// INNOV-418: the portable resume gates on `version`, which reads no host registry. It
// compares this copy's manifest against the release tags on a remote: behind, current,
// or unknown. Unknown (offline, no tags) is never reported as current.
test('version compares the installed manifest against release tags and never guesses', t => {
  const f = fixture(t);
  const installed = JSON.parse(readFileSync(join(root, 'brain/.claude-plugin/plugin.json'), 'utf8')).version;
  git(f.remote, 'tag', 'brain--v999.0.0', 'main');
  git(f.remote, 'tag', 'brain--v0.0.1', 'main');
  git(f.remote, 'tag', 'wave--v999.0.0', 'main');   // another plugin's tag is not ours
  const behind = f.run('version', '--remote', f.remote);
  assert.deepEqual([behind.installed, behind.latest, behind.state], [installed, '999.0.0', 'behind'], JSON.stringify(behind));
  git(f.remote, 'tag', '-d', 'brain--v999.0.0');
  const current = f.run('version', '--remote', f.remote);
  assert.deepEqual([current.latest, current.state], ['0.0.1', 'current'], JSON.stringify(current));
  git(f.remote, 'tag', '-d', 'brain--v0.0.1');
  const untagged = f.run('version', '--remote', f.remote);
  assert.deepEqual([untagged.latest, untagged.state], [undefined, 'unknown'], JSON.stringify(untagged));
  const offline = f.run('version', '--remote', join(f.dir, 'missing.git'));
  assert.equal(offline.state, 'unknown', JSON.stringify(offline));
  assert.ok(offline.reason);
});

test('maintenance dispatch refuses --vault so a script cannot write outside the locked vault (INNOV-505)', t => {
  const f = fixture(t); f.run('init', '--vault', f.source);
  const s = f.run('session', 'start', '--session', 'm-505');
  const other = join(f.dir, 'other'); mkdirSync(join(other, 'wiki'), { recursive: true }); mkdirSync(join(other, 'logs'));
  for (const args of [['--vault', other], [`--vault=${other}`]]) {
    const r = f.run('run', 'freshness.mjs', '--session', 'm-505', '--args', JSON.stringify(args));
    assert.equal(r.exit, 1, JSON.stringify(r));
    assert.match(r.error, /--vault/);
    const plain = f.run('run', 'freshness.mjs', '--session', 'm-505', '--', ...args);
    assert.equal(plain.exit, 1, JSON.stringify(plain));
    assert.match(plain.error, /--vault is not accepted/);
  }
  assert.deepEqual(readdirSync(join(other, 'logs')), [], 'the other vault was written');
  mkdirSync(join(s.path, 'logs'), { recursive: true });
  const ok = f.run('run', 'freshness.mjs', '--session', 'm-505', '--args', '[]');
  assert.equal(ok.exit, 0, JSON.stringify(ok));
  assert.equal(readdirSync(join(s.path, 'logs')).length, 1, 'freshness wrote into the selected vault');
});

test('list arguments go plainly after --, and the JSON form still works (INNOV-512)', t => {
  const f = fixture(t); const bound = f.run('init', '--vault', f.source);
  const repo = join(f.dir, 'repo'); mkdirSync(join(repo, 'src'), { recursive: true }); mkdirSync(join(repo, 'my lib'));
  writeFileSync(join(repo, 'src/a.js'), 'a'); writeFileSync(join(repo, 'my lib/b.js'), 'b');
  git(repo, 'init', '-b', 'main');
  const prepare = (...args) => f.run('graph', 'prepare', '--root', repo, '--extractor', '1', ...args);
  assert.deepEqual(prepare('--scopes', '["src","my lib"]').scopes, ['src', 'my lib']);
  assert.deepEqual(prepare('--', 'src', 'my lib').scopes, ['src', 'my lib']);
  for (const [r, why] of [
    [prepare('--scopes', '["src"]', '--', 'src'), /not both/],
    [prepare('--'), /At least one/],
    [f.run('status', '--', 'x'), /takes no arguments after --/],
    [prepare('--scopes', '[src]'), /--scopes is not valid JSON.*after --/],
  ]) { assert.equal(r.exit, 1, JSON.stringify(r)); assert.match(r.error, why); }
  // A rejected scope list must not have rewritten the repo's own ignore file first.
  writeFileSync(join(repo, '.graphifyignore'), 'mine\n');
  for (const args of [['--'], ['--', '--src'], ['--scopes', '[]']]) {
    const r = f.run('graph', 'build', '--root', repo, '--vault', bound.vault.path, '--stack', 'node-ts', '--session', 'm-512', ...args);
    assert.equal(r.exit, 1, JSON.stringify(r)); assert.match(r.error, /scope/i);
    assert.equal(readFileSync(join(repo, '.graphifyignore'), 'utf8'), 'mine\n', args.join(' '));
  }
});

// Only a real PowerShell shows the quote stripping: spawnSync argv never passes through a shell.
test('Windows PowerShell 5.1 delivers a spaced value after -- (INNOV-512)', { skip: process.platform !== 'win32' }, t => {
  const f = fixture(t); f.run('init', '--vault', f.source);
  const s = f.run('session', 'start', '--session', 'ps-512');
  mkdirSync(join(s.path, 'logs'), { recursive: true });
  writeFileSync(join(s.path, 'logs/2026-01-01-ps.md'), 'log\n');
  const script = join(f.dir, 'call.ps1');
  writeFileSync(script, `param($node, $cli)\n& $node $cli run vault-commit.sh --session ps-512 -- -m 'chore: record x'\nexit $LASTEXITCODE\n`);
  const r = spawnSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, process.execPath, cli], {
    cwd: f.project, encoding: 'utf8', env: { ...process.env, BRAIN_HOME: f.home, BRAIN_ROOT: '', BRAIN_SESSION_ID: '', CLAUDE_PROJECT_DIR: '',
      GIT_AUTHOR_NAME: 'Test', GIT_AUTHOR_EMAIL: 'test@example.invalid', GIT_COMMITTER_NAME: 'Test', GIT_COMMITTER_EMAIL: 'test@example.invalid' } });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.equal(git(s.path, 'log', '-1', '--format=%s'), 'chore: record x');
});

// INNOV-511: init and doctor edit governance files (CLAUDE.md, .gitignore) that are off
// .saveinclude. In a session worktree nobody commits those by hand, so publish must name
// them and the pinned --pr-paths commit must be enough to clear it.
test('a session dirtied by governance edits publishes after a --pr-paths commit, .saveinclude unchanged (INNOV-511)', t => {
  const f = fixture(t);
  writeFileSync(join(f.source, 'CLAUDE.md'), '| Repo | Scope |\n|---|---|\n');
  git(f.source, 'add', 'CLAUDE.md'); git(f.source, 'commit', '-m', 'rules'); git(f.source, 'push', f.remote, 'main');
  const a = f.run('init', '--vault', pathToFileURL(f.remote).href);
  assert.equal(a.exit, 0, JSON.stringify(a));
  const s = f.run('session', 'start', '--session', 'gov-1');
  assert.equal(s.exit, 0, JSON.stringify(s));
  const allow = readFileSync(join(s.path, '.saveinclude'));
  // CRLF row: autocrlf vaults check CLAUDE.md out that way.
  writeFileSync(join(s.path, 'CLAUDE.md'), '| Repo | Scope |\r\n|---|---|\r\n| app | src/ |\r\n');
  writeFileSync(join(s.path, '.gitignore'), '.brain/\nrepos.local.json\nchats/\nwiki/graphify-out/\n');
  writeFileSync(join(s.path, 'brain.json'), '{"tracker":{"type":"none"}}\n');

  const refused = f.run('publish', '--session', 'gov-1');
  assert.equal(refused.exit, 1, JSON.stringify(refused));
  for (const name of [' .gitignore', ' CLAUDE.md', ' brain.json', 'brain.mjs" run vault-commit.sh --session gov-1', ' -- -m ', '--pr-paths']) assert.ok(refused.error.includes(name), `${name}: ${refused.error}`);
  assert.match(refused.error, /never add .*\.saveinclude/i);

  // Negative control: the default mode cannot carry them, so the session stays unpublishable.
  const plain = f.run('run', 'vault-commit.sh', '--session', 'gov-1', '--args', '["-m","save"]');
  assert.equal(plain.exit, 0, JSON.stringify(plain));
  assert.equal(f.run('publish', '--session', 'gov-1').exit, 1);

  const commit = f.run('run', 'vault-commit.sh', '--session', 'gov-1', '--args',
    JSON.stringify(['-m', 'chore: governance', '--pr-paths', 'CLAUDE.md', '.gitignore', 'brain.json']));
  assert.equal(commit.exit, 0, JSON.stringify(commit));
  const published = f.run('publish', '--session', 'gov-1');
  assert.equal(published.state, 'pushed', JSON.stringify(published));
  assert.equal(git(s.path, 'diff', '--name-only', 'origin/main...HEAD'), '.gitignore\nCLAUDE.md\nbrain.json');
  assert.deepEqual(readFileSync(join(s.path, '.saveinclude')), allow);
  // Governance never auto-lands: land leaves it to the reviewed PR.
  const land = f.run('land', '--session', 'gov-1');
  assert.equal(land.state, 'skipped', JSON.stringify(land));
  assert.match(land.verdict, /outside origin\/main's \.saveinclude/);
});
