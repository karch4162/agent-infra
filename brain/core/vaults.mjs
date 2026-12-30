import { existsSync, mkdirSync, readFileSync, writeFileSync, realpathSync, lstatSync, symlinkSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { normalizeRemote } from '../bin/resolve-repos.mjs';
import { home, digest, readJson, writeJson, locked, git, bashScript, pluginRoot } from './runtime.mjs';

// Plain realpathSync leaves a Windows 8.3 short name and its casing exactly as given,
// while git always reports the long, canonically-cased path — so under a short path
// such as C:\Users\RUNNER~1\ the two never compare equal. native resolves both forms.
const real = p => realpathSync.native(p);

export function remoteIdentity(value) {
  if (/^https?:\/\//i.test(value)) {
    const url = new URL(value);
    if (url.username || url.password || url.search || url.hash) throw new Error('Use a repository URL without credentials, query parameters, or fragments. Authenticate through Git.');
    if (url.protocol !== 'https:') throw new Error('Use HTTPS or SSH for remote vaults.');
  }
  if (/^file:\/\//.test(value)) return `local:${real(fileURLToPath(value))}`;
  if (!/^(https:\/\/|ssh:\/\/|git@[^:]+:)/.test(value)) throw new Error('Expected a local vault directory, HTTPS repository URL, or SSH Git remote.');
  if (/\s|[\r\n]/.test(value)) throw new Error('Invalid repository URL.');
  if (value.startsWith('ssh://') && new URL(value).password) throw new Error('Do not put credentials in repository URLs.');
  return normalizeRemote(value);
}
export function assertVault(path) {
  path = real(resolve(path));
  if (!existsSync(join(path, 'wiki')) || !existsSync(join(path, '.saveinclude'))) throw new Error('Expected a Brain vault containing wiki/ and .saveinclude. Scaffold a new vault with the init skill first.');
  const top = git(path, ['rev-parse', '--show-toplevel']);
  if (real(top) !== path) throw new Error('Vault must be the root of its own Git checkout.');
  git(path, ['rev-parse', '--verify', 'HEAD']);
  return path;
}
function identityForPath(path) {
  const remote = git(path, ['config', '--get', 'remote.origin.url'], true);
  // No remote: the identity is the base checkout, so a session worktree matches it (INNOV-416).
  if (!remote) return `local:${real(dirname(resolve(path, git(path, ['rev-parse', '--git-common-dir']))))}`;
  return existsSync(remote) ? `local:${real(remote)}` : remoteIdentity(remote);
}
function projectBinding(project) {
  let at = resolve(project);
  for (;;) {
    const config = readJson(join(at, '.brain/config.json'));
    if (config) return config;
    if (existsSync(join(at, '.git')) || dirname(at) === at) break;
    at = dirname(at);
  }
  // .brain/ is gitignored, so a linked worktree (wave, Orca, git worktree add) has none:
  // read the main checkout's binding, found through the shared git dir.
  const common = git(project, ['rev-parse', '--path-format=absolute', '--git-common-dir'], true);
  const main = common && readJson(join(dirname(common), '.brain/config.json'));
  if (main) return main;
  // Read-only migration path. Never rewrite the old Claude settings.
  const legacy = readJson(join(project, '.claude/settings.local.json'))?.env;
  return legacy?.BRAIN_ROOT ? { path: legacy.BRAIN_ROOT, reposDir: legacy.REPOS_DIR, legacy: true } : null;
}
function sameVault(a, b) {
  try { return (a.identity || identityForPath(resolve(a.path))) === (b.identity || identityForPath(resolve(b.path))); }
  catch { return resolve(a.path) === resolve(b.path); } // not a Git checkout: only the path can tell
}
// INNOV-462: --vault > project binding > BRAIN_ROOT > nothing. A machine-wide BRAIN_ROOT
// is the default for unbound projects, not an override of a project's own binding. It
// is kept when it is a checkout of the bound vault (a session worktree, say), because
// it is also how a caller hands a script that more specific checkout.
function selectVault(options) {
  const project = resolve(options.project || process.cwd());
  const binding = projectBinding(project);
  const registry = readJson(join(home(), 'registry.json'), { version: 1, vaults: [] });
  const lookup = requested => existsSync(requested) ? { path: requested }
    : registry.vaults.find(v => v.id === requested || v.name === requested || v.remote === requested);
  const env = process.env.BRAIN_ROOT;
  let record, kept = false;
  if (options.vault) record = lookup(options.vault);
  else if (binding) {
    const bound = registry.vaults.find(v => v.id === binding.vault) || (binding.path ? binding : null);
    // Never fall through to BRAIN_ROOT here: that is the wrong-vault write this guards.
    if (!bound) throw new Error(`This project is bound to vault ${binding.vault}, which is not in ${join(home(), 'registry.json')}. Re-run brain init --vault <URL-or-local-path>.`);
    const fromEnv = env && lookup(env);
    if (fromEnv && sameVault(fromEnv, bound)) { record = { ...fromEnv, reposDir: bound.reposDir || fromEnv.reposDir }; kept = true; }
    else {
      if (env) process.stderr.write(`VAULT: binding ${bound.name || basename(resolve(bound.path))} overrides BRAIN_ROOT=${env}\n`);
      record = bound;
    }
  }
  else if (env) record = lookup(env);
  // A repos dir belongs to one vault. Take the binding's only for the binding's vault, and
  // REPOS_DIR only when BRAIN_ROOT does not say it is another vault's.
  const own = v => v && record && sameVault(v, record);
  const fromBinding = binding?.reposDir && (!options.vault || own(binding)) ? binding.reposDir : undefined;
  const foreignEnv = env && (options.vault ? !own(lookup(env)) : binding && !kept);
  return { record, binding, kept, reposDir: record?.reposDir || fromBinding || (foreignEnv ? undefined : process.env.REPOS_DIR) };
}
function openVault({ record, reposDir }) {
  if (!record) throw new Error('No vault binding. Run brain init --vault <URL-or-local-path>.');
  const path = assertVault(record.path);
  if (record.identity && identityForPath(path) !== record.identity) throw new Error('Vault remote changed since registration; re-register the intended vault.');
  return { ...record, path, id: record.id || digest(identityForPath(path)), reposDir };
}
export function resolveVault(options = {}) { return openVault(selectVault(options)); }
// INNOV-516: the same answer for the bundled scripts (bin/lib/vault.mjs). Null: the
// cwd's project is unbound and their env stands. No path: BRAIN_ROOT stands, being a
// checkout of the bound vault. Both skip assertVault, because the doctor scripts must
// still run on a vault that lacks the files it demands. An override does not: moving a
// save to a broken vault must refuse. Doctor reaches that vault by naming it in BRAIN_ROOT.
export function boundVault() {
  const project = process.cwd();
  if (!projectBinding(project)) return null;
  const selected = selectVault({ project });
  return selected.kept ? { reposDir: selected.reposDir } : openVault(selected);
}
export function initVault(options) {
  const requested = options.vault;
  if (!requested) throw new Error('init requires --vault <URL-or-local-path>.');
  const project = resolve(options.project || process.cwd());
  if (!existsSync(project)) throw new Error('Project directory does not exist.');
  const local = existsSync(requested);
  const identity = local ? identityForPath(assertVault(requested)) : remoteIdentity(requested);
  const id = digest(identity);
  return locked(join(home(), 'registry.lock'), () => {
    const registryPath = join(home(), 'registry.json');
    const registry = readJson(registryPath, { version: 1, vaults: [] });
    if (registry.version !== 1 || !Array.isArray(registry.vaults)) throw new Error('Unsupported registry schema.');
    const prior = registry.vaults.find(v => v.id === id);
    let path = local ? resolve(requested) : resolve(options.checkout || prior?.path || join(home(), 'vaults', id));
    if (!existsSync(path)) {
      mkdirSync(dirname(path), { recursive: true });
      git(dirname(path), ['clone', '--', requested, path]);
    }
    path = assertVault(path);
    if (identityForPath(path) !== identity) throw new Error('Checkout remote does not match the requested vault.');
    const { governance: _retired, ...kept } = prior || {}; // INNOV-297: the registry carries no governance
    const vault = { ...kept, id, name: options.name || prior?.name || basename(path), identity,
      remote: git(path, ['config', '--get', 'remote.origin.url'], true), path,
      ...(options.reposDir ? { reposDir: resolve(options.reposDir) } : {}) };
    registry.vaults = registry.vaults.filter(v => v.id !== id).concat(vault);
    // Import only the matching legacy vault's tracker, not unrelated credentials/config.
    // Its `governance` block is retired (INNOV-297): policy lives in the vault's brain.json.
    const legacy = readJson(join(homedir(), '.claude/brain/registry.json'), { vaults: [] });
    const match = legacy.vaults?.find(v => v.path && resolve(v.path) === path);
    if (!vault.tracker && match?.tracker) vault.tracker = match.tracker;
    writeJson(registryPath, registry);
    const ignore = join(project, '.gitignore');
    const text = existsSync(ignore) ? readFileSync(ignore, 'utf8') : '';
    if (!text.split(/\r?\n/).some(line => line.trim() === '.brain/')) writeFileSync(ignore, `${text}${text && !text.endsWith('\n') ? '\n' : ''}\n# Brain machine-local binding and state\n.brain/\n`);
    writeJson(join(project, '.brain/config.json'), { version: 1, vault: id, remote: vault.remote });
    return { state: 'bound', vault, project };
  });
}
// INNOV-416: the remote is the landing setting. Same rule as land-save.sh.
export function landingMode(path) {
  const remote = git(path, ['config', '--get', 'remote.origin.url'], true);
  if (!remote) return 'local';
  return (process.env.LAND_GITHUB_HOSTS || 'github.com').split(/\s+/).some(h => h && remote.includes(h)) ? 'github-pr' : 'fast-forward';
}
export function vaultStatus(vault, upstream) {
  const branch = git(vault.path, ['symbolic-ref', '--short', 'HEAD'], true);
  const head = git(vault.path, ['rev-parse', 'HEAD']);
  const dirty = !!git(vault.path, ['status', '--porcelain']);
  const ref = upstream || git(vault.path, ['rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}'], true);
  let ahead = null, behind = null;
  if (ref && git(vault.path, ['rev-parse', '--verify', ref], true)) {
    [ahead, behind] = git(vault.path, ['rev-list', '--left-right', '--count', `HEAD...${ref}`]).split(/\s+/).map(Number);
  }
  return { state: dirty ? 'local-changes' : !branch ? 'detached' : ahead && behind ? 'diverged' : behind ? 'behind' : ahead ? 'ahead' : ahead === 0 ? 'current' : 'no-upstream', branch, head, dirty, upstream: ref, ahead, behind, path: vault.path, landing: landingMode(vault.path) };
}
export function syncVault(vault) {
  return locked(join(vault.path, '.brain/write.lock'), () => {
    let status = vaultStatus(vault);
    if (status.dirty || !status.branch) return status;
    if (!git(vault.path, ['config', '--get', 'remote.origin.url'], true)) return status;
    if (git(vault.path, ['fetch', '--prune', 'origin'], true) === null) return { ...status, state: 'offline-snapshot' };
    status = vaultStatus(vault);
    if (status.state !== 'behind') return status;
    git(vault.path, ['merge', '--ff-only', status.upstream]);
    return { ...vaultStatus(vault), state: 'updated' };
  });
}
function sessionFile(vault, id) { return join(home(), 'sessions', vault.id, `${digest(id)}.json`); }
export function getSession(vault, id) {
  if (!id || !/^[A-Za-z0-9._-]{1,160}$/.test(id)) throw new Error('Supply a stable --session ID using letters, numbers, dots, hyphens or underscores.');
  const record = readJson(sessionFile(vault, id));
  if (record) {
    assertVault(record.path);
    if (record.id !== id || record.vault !== vault.id || identityForPath(record.path) !== identityForPath(vault.path) || git(record.path, ['symbolic-ref', '--short', 'HEAD'], true) !== record.branch) throw new Error('Session checkout identity or branch changed; inspect it before continuing.');
  }
  return record;
}
// INNOV-471: wiki/graphify-out/ is gitignored, so a fresh session worktree has no
// semantic cache and a 5c build there re-extracts every note. Link the base
// checkout's: entries are content-hashed, so both checkouts can share one
// directory, and extractions made in the session stay for the next one. Only the
// semantic/ leaf is linked (stat-index.json beside it is per-checkout), and never
// over an existing path. A base with no cache yet gets an empty one, but only when
// the vault ignores it: an unignored one would dirty the base and block sessions.
// A junction needs no Windows privilege, and git worktree remove, rm -rf and
// rmSync unlink it without touching the base's files (checked on Git for Windows).
// If linking fails the session keeps its own cache, as before: no copy, since
// a copy would never flow back.
function shareSemanticCache(base, session) {
  const rel = 'wiki/graphify-out/cache/semantic';
  const src = join(base, rel), dst = join(session, rel);
  try { lstatSync(dst); return; } catch { /* absent: link it */ }
  if (!existsSync(src)) {
    if (git(base, ['check-ignore', '-q', rel], true) === null) return;
    mkdirSync(src, { recursive: true });
  }
  mkdirSync(dirname(dst), { recursive: true });
  try { symlinkSync(src, dst, 'junction'); } catch { /* keep the session's own cache */ }
}
export function startSession(vault, id) {
  getSession(vault, id); // validate before deriving filesystem paths
  return locked(join(home(), 'sessions', vault.id, 'start.lock'), () => {
    let record = getSession(vault, id);
    if (!record) {
      const sync = syncVault(vault);
      if (!['current', 'updated', 'offline-snapshot', 'no-upstream'].includes(sync.state)) {
        // INNOV-415: 'resolve it' alone was read as 'make it clean' and the work was discarded.
        const remedy = sync.state === 'local-changes'
          ? `Uncommitted work sits in the base checkout at ${vault.path}. Do not discard it (no git clean, reset --hard or checkout --). Commit it on a branch, or set it aside recoverably with 'git stash push --include-untracked', then start the session. An untracked graphify/<repo>/ mirror is rebuilt by graph build, which commits on the session branch.`
          : `The base checkout at ${vault.path} is ${sync.state} of its upstream. Push or open a PR for local commits, pull with --ff-only for remote ones; never reset or force-push.`;
        throw new Error(`Vault is ${sync.state}; resolve it before starting a new isolated session. ${remedy}`);
      }
      const path = join(home(), 'worktrees', vault.id, digest(id));
      const branch = `brain/session-${digest(id)}`;
      mkdirSync(dirname(path), { recursive: true });
      git(vault.path, ['worktree', 'add', '-b', branch, path, 'HEAD']);
      record = { version: 1, id, vault: vault.id, path, branch, startedAt: new Date().toISOString(), base: sync.head, syncState: sync.state };
      // Persist before invoking legacy guards, so interrupted starts can be resumed.
      writeJson(sessionFile(vault, id), record);
    }
    shareSemanticCache(vault.path, record.path);
    const message = locked(join(record.path, '.brain/write.lock'), () => bashScript('session.sh', ['--start', 'portable'], record.path, id));
    record.endedAt = null; writeJson(sessionFile(vault, id), record);
    return { ...record, state: 'active', message, env: { BRAIN_ROOT: record.path, BRAIN_SESSION_ID: id } };
  });
}
export function endSession(vault, id) {
  const record = getSession(vault, id);
  if (!record) throw new Error('Session does not exist.');
  const message = locked(join(record.path, '.brain/write.lock'), () => bashScript('session.sh', ['--end'], record.path, id));
  record.endedAt = new Date().toISOString(); writeJson(sessionFile(vault, id), record);
  return { ...record, state: 'retained', message, note: 'Checkout and branch retained, including uncommitted work.' };
}

export function publishSession(vault, id) {
  const session = getSession(vault, id);
  if (!session) throw new Error('Session does not exist.');
  return locked(join(session.path, '.brain/write.lock'), () => {
    const status = vaultStatus({ ...vault, path: session.path });
    if (status.dirty) {
      // INNOV-511: name the files and the remedy. A bare 'commit it' got answered with
      // 'add CLAUDE.md to .saveinclude', which lets every save commit the vault's rules.
      const files = git(session.path, ['status', '--porcelain', '-z', '--no-renames', '--untracked-files=all']).split('\0').filter(Boolean).map(line => line.slice(3));
      const shown = files.slice(0, 20).join(', ') + (files.length > 20 ? `, and ${files.length - 20} more` : '');
      throw new Error(`Session has uncommitted work; commit or resolve it before publishing. Uncommitted: ${shown}. `
        + `Commit governance files (CLAUDE.md, .gitignore, brain.json) and reviewed notes on the session branch by name: node "${join(pluginRoot, 'bin/brain.mjs').replace(/\\/g, '/')}" run vault-commit.sh --session ${id} -- -m "MESSAGE" --pr-paths FILE. `
        + 'Never add them to .saveinclude to get past this; they ship through the reviewed PR.');
    }
    if (!/^brain\/session-[a-f0-9]{24}$/.test(status.branch)) throw new Error('Only a managed session branch may be published.');
    git(session.path, ['push', '--set-upstream', 'origin', `${status.branch}:refs/heads/${status.branch}`]);
    return { state: 'pushed', branch: status.branch, commit: status.head, merged: false, note: 'Open and review a PR before merging trusted knowledge. Other default-branch checkouts will see this after merge.' };
  });
}
