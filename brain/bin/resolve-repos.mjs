#!/usr/bin/env node
// resolve-repos.mjs — map canonical repo names to local checkouts, portably.
//
// THE PROBLEM THIS SOLVES
// A note's `source:` anchor names a repo ("nodejs/foo/bar.js"). Turning that into
// a file on disk used to mean `join(REPOS_DIR, 'nodejs', ...)`, which silently
// assumes every covered repo is a directory sitting directly under one shared
// parent. Two things break that:
//
//   1. Repos that live at a SUB-PATH of a checkout. Five of one real vault's
//      nine covered "repos" (repo-k, repo-l, repo-m, repo-n, repo-o) are all
//      inside a single `monorepo` clone. No value of REPOS_DIR resolves those
//      AND the standalone repos at the same time.
//   2. Engineers laying out checkouts differently — `monorepo` vs `monorepo-4`,
//      nested vs flat, or on another drive entirely. Standardising that across a
//      team does not scale.
//
// THE MODEL: the vault stores IDENTITY; each machine stores LOCATION.
//
//   repos.json        committed, machine-independent, zero local paths:
//                       { "repos": { "<name>": { "remote": "...", "subPath": "...", "branch": "..." } } }
//                     `branch` is optional: the ONE long-running branch a shared
//                     graph mirror of this repo must be built from (INNOV-353).
//                     Absent, the repo's detected default branch is used.
//                     `scopes` is the machine-readable code-graph scope the CI
//                     mirror build reads. --add-entry writes an entry (INNOV-514).
//   repos.local.json  gitignored, generated, per-repo absolute paths:
//                       { "<name>": "/abs/path/to/checkout[/subPath]" }
//
// Because locations are PER REPO, there is no requirement that they share a
// parent — REPOS_DIR demotes from a structural constraint to a search hint used
// only during discovery.
//
// Matching is by git REMOTE, never by folder name, so a rename or a different
// clone directory changes nothing.
//
// Pure Node, no deps. Read-only unless called with --write or --add-entry.

import { readFileSync, readdirSync, existsSync, writeFileSync } from 'node:fs';
import { join, resolve, isAbsolute } from 'node:path';
import { execFileSync } from 'node:child_process';
import { isDeepStrictEqual } from 'node:util';
import { scriptVault } from './lib/vault.mjs';

/**
 * Canonicalize a git remote to `host/owner/name`, so these all compare equal:
 *   https://github.com/<org>/monorepo.git
 *   git@github.com:<org>/monorepo.git
 *   ssh://git@github.com/<org>/monorepo
 * Nested GitLab groups (a/b/c) are preserved — they are part of the identity.
 */
export function normalizeRemote(url) {
  if (!url) return null;
  let s = String(url).trim().replace(/\.git$/, '').replace(/\/+$/, '');
  s = s.replace(/^[a-z+]+:\/\//i, '');   // strip scheme
  s = s.replace(/^[^@/]+@/, '');          // strip user@
  s = s.replace(/:(?!\d)/, '/');          // scp-style host:path → host/path (not a port)
  return s.toLowerCase() || null;
}

function readJson(file) {
  if (!existsSync(file)) return null;
  try {
    return JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return null; // a corrupt cache must never be fatal — we just re-detect
  }
}

/**
 * The reference branch a repos.json entry configures, or '' when it sets none.
 * Anything that is not a plain ref-safe name reads as "not configured" — the
 * caller then falls back to the detected default and says so, which is a louder
 * failure than checking against a branch name nobody can have meant.
 */
export function branchOf(spec) {
  const b = typeof spec?.branch === 'string' ? spec.branch.trim() : '';
  return /^[A-Za-z0-9._/-]+$/.test(b) && !b.startsWith('-') ? b : '';
}

/** Let Git resolve linked-worktree metadata and the specific origin remote. */
export function remoteOf(dir) {
  if (!existsSync(join(dir, '.git'))) return null;
  try {
    return normalizeRemote(execFileSync('git', ['-C', dir, 'config', '--get', 'remote.origin.url'],
      { encoding: 'utf8', timeout: 5000, stdio: ['ignore', 'pipe', 'pipe'] }).trim());
  } catch { return null; }
}

/**
 * Find every git checkout under the search roots, keyed by normalized remote.
 * Depth 2 catches the common `~/Projects/<org>/<repo>` nesting without turning
 * into a full filesystem crawl.
 */
export function discoverCheckouts(searchRoots, maxDepth = 2) {
  const byRemote = new Map();
  const seen = new Set();
  const visit = (dir, depth) => {
    if (depth > maxDepth || seen.has(dir) || !existsSync(dir)) return;
    seen.add(dir);
    let entries;
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return; // unreadable dir (permissions, junction) — skip, never throw
    }
    for (const e of entries) {
      if (!e.isDirectory() || e.name === 'node_modules' || e.name.startsWith('.')) continue;
      const sub = join(dir, e.name);
      const remote = remoteOf(sub);
      if (remote) {
        if (!byRemote.has(remote)) byRemote.set(remote, sub);
        continue; // a checkout's children are not separate checkouts
      }
      visit(sub, depth + 1);
    }
  };
  for (const root of searchRoots) visit(root, 1);
  return byRemote;
}

/** Covered repo names = the graphify/ mirror folders in the vault. */
export function mirrorNames(vault) {
  const dir = join(vault, 'graphify');
  if (!existsSync(dir)) return [];
  return readdirSync(dir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name);
}

/**
 * Resolve every repo named in repos.json to an absolute local path.
 *
 * Order per repo: trust the cached local path (only if it still exists AND its
 * remote still matches — a moved or repurposed directory must not silently keep
 * resolving), else re-discover by remote.
 *
 * Returns paths already including subPath, so callers can join anchor-relative
 * paths onto them directly.
 */
export function resolveRepos(vault, searchRoots = []) {
  const identity = readJson(join(vault, 'repos.json'))?.repos || null;
  const cache = readJson(join(vault, 'repos.local.json')) || {};
  const paths = new Map();
  // name → { root, subPath }. Callers verifying a pinned revision need the
  // CHECKOUT ROOT (to run git in) and the subPath (to rebuild a repo-relative
  // path) separately — the joined path in `paths` cannot be split back apart
  // reliably on Windows.
  const meta = new Map();
  const unresolved = [];
  let cacheChanged = false;

  if (!identity) return { identity: null, paths, meta, unresolved, cache, cacheChanged, discovered: null };

  let discovered = null; // built lazily — scanning is the expensive part
  const discover = () => (discovered ??= discoverCheckouts(searchRoots));

  for (const [name, spec] of Object.entries(identity)) {
    const want = normalizeRemote(spec?.remote);
    const sub = spec?.subPath || '';

    const cached = cache[name];
    if (cached && existsSync(cached)) {
      // Validate against the checkout root, not the subPath dir.
      const root = sub ? cached.slice(0, cached.length - sub.length - 1) : cached;
      if (!want || remoteOf(root) === want) {
        paths.set(name, cached);
        meta.set(name, { root, subPath: sub, branch: branchOf(spec) });
        continue;
      }
    }

    const root = want ? discover().get(want) : null;
    if (!root) {
      unresolved.push(name);
      if (cache[name]) { delete cache[name]; cacheChanged = true; }
      continue;
    }
    const full = sub ? join(root, sub) : root;
    if (!existsSync(full)) {
      // Checkout found, but the declared subPath is not in it — a real config
      // error (bad subPath, or a branch where that directory does not exist).
      unresolved.push(name);
      continue;
    }
    paths.set(name, full);
    meta.set(name, { root, subPath: sub, branch: branchOf(spec) });
    if (cache[name] !== full) { cache[name] = full; cacheChanged = true; }
  }

  return { identity, paths, meta, unresolved, cache, cacheChanged, discovered };
}

/**
 * Seed a repos.json from what is knowable automatically: every graphify/ mirror
 * whose name matches a discovered checkout's folder name or remote name.
 *
 * Everything else comes back in `needsMapping` for the caller to ask about ONCE
 * and then persist forever. Two distinct reasons a mirror lands there, and the
 * prompt must allow for both:
 *
 *   - **sub-path repo** — the mirror is a directory inside a larger checkout.
 *     Nothing on disk says the mirror "repo-k" means `android/applications/repo-k`
 *     inside the monorepo clone.
 *   - **renamed repo** — the mirror name matches neither the folder nor the
 *     remote. A vault's `mirror-x` mirror can be the repo `<org>/other-name`,
 *     cloned as `other-name/`. Guessing here would be worse than asking.
 *
 * `candidates` lists the discovered checkouts that matched nothing, which is
 * almost always where the answer is.
 */
export function seedIdentity(vault, searchRoots = []) {
  const found = discoverCheckouts(searchRoots);
  const byFolder = new Map();
  for (const [remote, dir] of found) byFolder.set(dir.split(/[\\/]/).pop(), { remote, dir });

  const repos = {};
  const needsMapping = [];
  const claimed = new Set();
  for (const name of mirrorNames(vault)) {
    const key = name.toLowerCase();
    const byName = byFolder.get(name);
    const byRemote = byName ? null : [...found.keys()].find((r) => r.split('/').pop() === key);
    if (byName) {
      repos[name] = { remote: byName.remote };
      claimed.add(byName.remote);
    } else if (byRemote) {
      repos[name] = { remote: byRemote };
      claimed.add(byRemote);
    } else {
      needsMapping.push(name);
    }
  }
  const candidates = [...found].filter(([r]) => !claimed.has(r)).map(([remote, dir]) => ({ remote, dir }));
  return { repos, needsMapping, candidates };
}

export function writeIdentity(vault, repos) {
  writeFileSync(join(vault, 'repos.json'), JSON.stringify({ repos }, null, 2) + '\n', 'utf8');
}

export function writeCache(vault, cache) {
  writeFileSync(join(vault, 'repos.local.json'), JSON.stringify(cache, null, 2) + '\n', 'utf8');
}

const fwdPath = (p) => (typeof p === 'string' ? p : '').replace(/\\/g, '/').replace(/^\.\//, '').replace(/\/+$/, '');

// A remote every machine can use: a URL with a host, or scp-style host:path. A drive
// letter, a filesystem path and file:// are one machine's location, never identity.
const isHostedRemote = (url) => /^(https?|ssh|git|git\+ssh):\/\/[^/]/i.test(url) || /^([^@/\\\s]+@)?[^@:/\\\s]{2,}:(?!\/\/)[^\\]+$/.test(url);

/** Insert one entry at the end of `repos` as text, so the rest of the file keeps its bytes. */
function insertEntry(text, name, entry) {
  let depth = 0;
  let inRepos = false;
  let close = -1;
  for (const m of text.matchAll(/"(?:[^"\\]|\\.)*"|[{}[\]]/g)) {
    if (m[0] === '{' || m[0] === '[') depth++;
    else if (m[0] === '}' || m[0] === ']') {
      if (--depth === 1 && inRepos) { close = m.index; break; }
    } else if (depth === 1 && m[0] === '"repos"' && /^\s*:/.test(text.slice(m.index + m[0].length))) inRepos = true;
  }
  if (close < 0) return null;
  const eol = text.includes('\r\n') ? '\r\n' : '\n';
  const unit = /^[ \t]+(?=")/m.exec(text)?.[0] || '  ';
  const head = text.slice(0, close).trimEnd();
  const body = `${JSON.stringify(name)}: ${JSON.stringify(entry, null, unit)}`.split('\n').map((l) => eol + unit + unit + l).join('');
  return `${head}${head.endsWith('{') ? '' : ','}${body}${eol}${unit}${text.slice(close)}`;
}

/**
 * Record a covered repo's identity in repos.json (INNOV-514). `root` is the directory
 * whose graph is built: the checkout, or the sub-folder that becomes `subPath`.
 * An entry that is already listed is never edited; what differs is reported so the
 * caller can ask. Returns the lines to print, and throws on anything it refuses.
 */
export function addEntry(vault, name, { root, scopes = [], branch } = {}) {
  // The name becomes graphify/<name>/: never a path (same rule as repoRow).
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name || '')) throw new Error(`${JSON.stringify(name)} is not a valid mirror name`);
  if (!root) throw new Error('pass --root <checkout, or the sub-folder the scope lives in>');
  const git = (...args) => {
    try {
      return execFileSync('git', ['-C', root, ...args], { encoding: 'utf8', timeout: 5000, stdio: ['ignore', 'pipe', 'pipe'] }).trim();
    } catch { return ''; }
  };
  const top = git('rev-parse', '--show-toplevel');
  if (!top) throw new Error(`${root} is not in a git checkout`);
  const url = git('remote', 'get-url', 'origin');
  if (!url) throw new Error(`${top} has no origin remote, and repos.json identifies a repo by its remote`);
  if (!isHostedRemote(url)) throw new Error(`the origin of ${top} is a local path, which means nothing on another machine`);
  if (/[?#]/.test(url)) throw new Error(`the origin URL of ${top} has a query string, which can carry a token into a committed file`);

  const entry = { remote: normalizeRemote(url) };
  // An insteadOf rewrite: every lookup compares the configured URL (remoteOf), so the
  // entry would never match this checkout.
  if (remoteOf(top) !== entry.remote) throw new Error(`git rewrites the origin of ${top} (insteadOf) to ${entry.remote}; set origin to the shared URL itself`);
  const subPath = fwdPath(git('rev-parse', '--show-prefix'));
  if (subPath) entry.subPath = subPath;
  if (branch !== undefined) {
    if (!branchOf({ branch })) throw new Error(`${JSON.stringify(branch)} is not a plain branch name`);
    // The default branch is what an absent `branch` already means.
    if (git('symbolic-ref', '--short', 'refs/remotes/origin/HEAD') !== `origin/${branch}`) entry.branch = branch;
  }
  if (scopes.length) {
    entry.scopes = scopes.map((s) => fwdPath(s) || s);
    for (const s of entry.scopes) {
      if (!s || isAbsolute(s) || /^[-:]|^[A-Za-z]:/.test(s) || s.split('/').includes('..') || !existsSync(join(root, s))) {
        throw new Error(`scope ${JSON.stringify(s)} is not a path inside ${root} (scopes are relative to --root)`);
      }
    }
  }

  const file = join(vault, 'repos.json');
  const text = existsSync(file) ? readFileSync(file, 'utf8') : '{\n  "repos": {}\n}\n';
  let json;
  try { json = JSON.parse(text); } catch { throw new Error('repos.json does not parse; fix it by hand first'); }
  const repos = json?.repos;
  if (!repos || typeof repos !== 'object' || Array.isArray(repos)) throw new Error('repos.json has no "repos" object');

  // This machine's location, for a checkout discovery would not find. Only where git
  // ignores it: a machine path must never be committable.
  const cacheLocation = () => {
    try {
      execFileSync('git', ['-C', vault, 'check-ignore', '-q', 'repos.local.json'], { timeout: 5000, stdio: 'ignore' });
    } catch { return ['  repos.local.json not written: the vault .gitignore does not cover it (/brain:doctor check 9)']; }
    // repos.json may already be written: a failure here is reported, never thrown as a refusal.
    try { writeCache(vault, { ...readJson(join(vault, 'repos.local.json')), [name]: resolve(top, subPath) }); }
    catch (e) { return [`  repos.local.json not written: ${e.message}`]; }
    return [];
  };

  if (Object.hasOwn(repos, name)) {
    const have = repos[name] || {};
    const same = {
      remote: normalizeRemote(have.remote) === entry.remote,
      subPath: fwdPath(have.subPath) === subPath,
      branch: branch === undefined || branchOf(have) === (entry.branch || '') || have.branch === branch,
      scopes: !entry.scopes || (Array.isArray(have.scopes) && isDeepStrictEqual(have.scopes.map((s) => fwdPath(s) || s), entry.scopes)),
    };
    const show = (v) => (v === undefined ? '(none)' : JSON.stringify(v));
    const diffs = Object.keys(same).filter((k) => !same[k]).map((k) => `  ${k}: listed ${show(have[k])}, detected ${show(entry[k])}`);
    const cached = same.remote && same.subPath ? cacheLocation() : [];
    if (diffs.length) return [`REPOS-ENTRY: DIFFERS ${name} - already in repos.json, left unchanged; ask before editing it`, ...diffs, ...cached];
    return [`REPOS-ENTRY: KEPT ${name} - already in repos.json, left unchanged`, ...cached];
  }
  // A second name for one remote + subPath leaves graph build no single row to pick.
  const twin = Object.keys(repos).find((n) => normalizeRemote(repos[n]?.remote) === entry.remote && fwdPath(repos[n]?.subPath) === subPath);
  if (twin) throw new Error(`this repo is already listed as ${JSON.stringify(twin)}; use that name for its scope row and graphify/ folder`);

  const next = insertEntry(text, name, entry);
  let ok = false;
  try { ok = isDeepStrictEqual(JSON.parse(next), { ...json, repos: { ...repos, [name]: entry } }); } catch { /* ok stays false */ }
  if (!ok) throw new Error('could not add the entry without disturbing the rest of repos.json; add it by hand');
  writeFileSync(file, next, 'utf8');

  const lines = [`REPOS-ENTRY: ADDED ${name} - ${JSON.stringify(entry)}`];
  if (!entry.scopes) lines.push('  no scopes recorded: the CI mirror build needs them unless this repo is docs-only');
  return [...lines, ...cacheLocation()];
}

/**
 * Repos named by the vault CLAUDE.md "Repos this brain covers" table. The name is the
 * graphify/<name>/ folder in the row's last such cell; the Repo cell is one machine's
 * path, so its basename is used only for a row with no graph (docs-only).
 */
export function scopeRowNames(vault) {
  const file = join(vault, 'CLAUDE.md');
  if (!existsSync(file)) return [];
  const names = [];
  let inSection = false;
  let repoCol = -1;
  let inTable = false;
  for (const line of readFileSync(file, 'utf8').split(/\r?\n/)) {
    if (/^#{1,6}\s/.test(line)) { inSection = /^#+\s+Repos this brain covers/i.test(line); inTable = false; continue; }
    if (!inSection) continue;
    if (!line.trim().startsWith('|')) { inTable = false; continue; }
    const cells = line.trim().split(/(?<!\\)\|/).map((c) => c.trim());
    if (!inTable) { inTable = true; repoCol = cells.findIndex((c) => /^repo$/i.test(c)); continue; }
    if (repoCol < 0 || line.includes('{{') || /^[|\s:-]+$/.test(line)) continue;
    const mirror = [...line.matchAll(/graphify\/([A-Za-z0-9][A-Za-z0-9._-]*)\/(?:graph\.json|\.graphifyignore)/g)].pop()?.[1];
    const name = mirror || fwdPath((cells[repoCol] || '').replace(/`/g, '').trim()).split('/').pop();
    if (name) names.push(name);
  }
  return names;
}

// ---- CLI -----------------------------------------------------------------
// Used by /brain:init and /brain:doctor. Prints JSON so a skill can read the
// result and prompt for the subPaths detection cannot infer.
if (import.meta.url === `file://${process.argv[1]}` || process.argv[1]?.endsWith('resolve-repos.mjs')) {
  const argv = process.argv.slice(2);
  const argVal = (f) => (argv.indexOf(f) >= 0 ? argv[argv.indexOf(f) + 1] : undefined);
  const vault = argVal('--vault') || scriptVault();
  const home = process.env.HOME || process.env.USERPROFILE || '';
  const hint = (argVal('--repos-dir') || process.env.REPOS_DIR || join(vault, '..')).replace(/^~/, home);
  const roots = [isAbsolute(hint) ? hint : resolve(hint), resolve(join(vault, '..'))];
  const write = argv.includes('--write');

  if (argv.includes('--seed')) {
    const { repos, needsMapping, candidates } = seedIdentity(vault, roots);
    if (write && Object.keys(repos).length) writeIdentity(vault, repos);
    console.log(JSON.stringify({ action: 'seed', written: write, repos, needsMapping, candidates }, null, 2));
    process.exit(0);
  }

  // --print-paths: `name<TAB>path`, one line per resolved repo. Exists so shell
  // callers (bin/sync-graph.sh) can consume the alias map without a JSON parser.
  //
  // Paths are emitted with FORWARD SLASHES. repos.local.json stores native
  // Windows paths (`C:\Users\...`), and `[[ -f "C:\Users\...\graph.json" ]]` in
  // Git Bash silently fails — the backslashes are eaten as escapes. Converting
  // once here beats getting it right in every consumer.
  //
  // A vault with no repos.json prints NOTHING and exits 0, deliberately: to a
  // shell caller "this vault has no aliases" and "this vault has none I can
  // resolve" are the same instruction — fall back to the flat layout. Only the
  // JSON mode below treats a missing repos.json as an error, because there a
  // human is asking a question and deserves the answer.
  if (argv.includes('--print-paths')) {
    const r = resolveRepos(vault, roots);
    if (write && r.cacheChanged) writeCache(vault, r.cache);
    for (const [name, p] of r.paths) {
      if (name.includes('\t') || name.includes('\n')) continue; // never emit a line that cannot be parsed
      console.log(`${name}\t${String(p).replace(/\\/g, '/')}`);
    }
    process.exit(0);
  }

  // --print-branches: `name<TAB>branch`, one line per repos.json entry that
  // CONFIGURES a reference branch (INNOV-353). A separate mode rather than a
  // third --print-paths column, because every --print-paths reader does
  // `read -r name path` and would fold the extra column into the path. It reads
  // identity only, never location: a repo this machine cannot resolve still has a
  // configured branch, and a caller handed its checkout explicitly must not fall
  // back to the detected default for it.
  if (argv.includes('--print-branches')) {
    const repos = readJson(join(vault, 'repos.json'))?.repos || {};
    for (const [name, spec] of Object.entries(repos)) {
      const branch = branchOf(spec);
      if (!branch || name.includes('\t') || name.includes('\n')) continue;
      console.log(`${name}\t${branch}`);
    }
    process.exit(0);
  }

  // --check-branches: doctor check 4d (INNOV-366). Advisory, always exit 0.
  // Entries sharing one remote each carry their own `branch` and the publish gate
  // reads each independently, so nothing makes them agree. Reports two things:
  //   BRANCH-REJECTED <name> - a configured value branchOf() drops (the gate
  //                            silently falls back to the detected default)
  //   BRANCH-MISMATCH <remote> - entries on one normalized remote whose EFFECTIVE
  //                            branches differ (absent or rejected = "(none)")
  // Identity only, like --print-branches: no location lookup, no cache write.
  if (argv.includes('--check-branches')) {
    const repos = readJson(join(vault, 'repos.json'))?.repos;
    if (!repos) {
      console.log('BRANCHES: SKIPPED - no repos.json in vault');
      process.exit(0);
    }
    // Doctor relays these lines verbatim by first token, so a name or remote with
    // a control character is quoted rather than allowed to forge a line.
    const show = (s) => (/[\x00-\x1f\x7f]/.test(s) ? JSON.stringify(s) : s);
    const names = Object.keys(repos).sort();
    const lines = [];
    const byRemote = new Map();
    for (const name of names) {
      const spec = repos[name];
      const raw = spec?.branch;
      if (raw !== undefined && raw !== null && !branchOf(spec)) {
        lines.push(`BRANCH-REJECTED ${show(name)} - configured branch ${JSON.stringify(raw)} is not a plain ref name; the gate uses the detected default`);
      }
      const remote = normalizeRemote(spec?.remote);
      if (!remote) continue;
      if (!byRemote.has(remote)) byRemote.set(remote, []);
      byRemote.get(remote).push(name);
    }
    let shared = 0;
    for (const remote of [...byRemote.keys()].sort()) {
      const group = byRemote.get(remote);
      if (group.length < 2) continue;
      shared++;
      if (new Set(group.map((n) => branchOf(repos[n]))).size < 2) continue;
      const list = group.map((n) => `${show(n)}=${branchOf(repos[n]) || '(none: detected default)'}`).join(', ');
      lines.push(`BRANCH-MISMATCH ${show(remote)} - ${list}`);
    }
    if (!lines.length) lines.push(`BRANCHES: OK - ${names.length} entries, ${shared} shared remote${shared === 1 ? '' : 's'}`);
    console.log(lines.join('\n'));
    process.exit(0);
  }

  // --add-entry NAME --root DIR [--scope S]... [--branch B]: /brain:init step 6b.
  // First token ADDED | KEPT | DIFFERS (exit 0) or REFUSED (exit 1, nothing written).
  if (argv.includes('--add-entry')) {
    try {
      const opts = { scope: [] };
      for (let i = 0; i < argv.length; i += 2) {
        const key = argv[i].replace(/^--/, '');
        if (!['--add-entry', '--root', '--scope', '--branch', '--vault', '--repos-dir'].includes(argv[i])) throw new Error(`unknown argument ${JSON.stringify(argv[i])}`);
        if (argv[i + 1] === undefined) throw new Error(`${argv[i]} needs a value`);
        if (key === 'scope') opts.scope.push(argv[i + 1]);
        else opts[key] = argv[i + 1];
      }
      console.log(addEntry(vault, opts['add-entry'], { root: opts.root, scopes: opts.scope, branch: opts.branch }).join('\n'));
      process.exit(0);
    } catch (e) {
      console.error(`REPOS-ENTRY: REFUSED - ${e.message}. repos.json was not changed.`);
      process.exit(1);
    }
  }

  // --check-entries: doctor check 4e. Advisory, always exit 0. A covered repo (a scope
  // row, or a published mirror) with no repos.json entry fails silently: its source:
  // anchors do not resolve and the CI mirror build never rebuilds it.
  if (argv.includes('--check-entries')) {
    const file = join(vault, 'repos.json');
    const repos = readJson(file)?.repos;
    if (existsSync(file) && (!repos || typeof repos !== 'object')) {
      console.log('REPOS-ENTRIES: UNREADABLE - repos.json does not parse or has no "repos" object; every reader treats it as absent');
      process.exit(0);
    }
    const rows = new Set(scopeRowNames(vault));
    const mirrors = new Set(mirrorNames(vault).filter((n) => existsSync(join(vault, 'graphify', n, 'graph.json'))));
    const covered = [...new Set([...rows, ...mirrors])].sort();
    const lines = covered.filter((n) => !Object.hasOwn(repos || {}, n)).map((n) => {
      const why = [rows.has(n) && 'a CLAUDE.md scope row', mirrors.has(n) && `a graphify/${n}/ mirror`].filter(Boolean).join(' and ');
      return `NO-ENTRY ${n} - has ${why} but no repos.json entry; add it: resolve-repos.mjs --add-entry ${n} --root <checkout or scope sub-folder> --scope <root>`;
    });
    if (!lines.length) lines.push(`REPOS-ENTRIES: OK - ${covered.length} covered repo${covered.length === 1 ? '' : 's'}, all listed in repos.json`);
    console.log(lines.join('\n'));
    process.exit(0);
  }

  const r = resolveRepos(vault, roots);
  if (!r.identity) {
    console.log(JSON.stringify({ error: 'no repos.json in vault — run with --seed first' }, null, 2));
    process.exit(1);
  }
  if (write && r.cacheChanged) writeCache(vault, r.cache);
  console.log(
    JSON.stringify(
      { action: 'resolve', resolved: Object.fromEntries(r.paths), unresolved: r.unresolved, cacheUpdated: write && r.cacheChanged },
      null,
      2
    )
  );
  process.exit(0);
}
