// lib/vault.mjs — which vault a bundled script works on (INNOV-516). The order is
// resolveVault's (core/vaults.mjs, INNOV-462): the cwd's project binding, then
// BRAIN_ROOT; then, as the scripts always did, CLAUDE_PROJECT_DIR and the cwd.
// .mjs scripts import scriptVault(); .sh scripts source lib/vault.sh, which runs this
// file. No script reads BRAIN_ROOT on its own: tests/portable.test.mjs checks that.
import { boundVault } from '../../core/vaults.mjs';

// An override moves BRAIN_ROOT and REPOS_DIR in this process's env, so children agree.
export function scriptVault(verdict = 'error:') {
  let bound;
  try { bound = boundVault(); }
  catch (e) { console.error(`${verdict} ${e.message}`); process.exit(1); }
  if (bound) {
    process.env.BRAIN_ROOT = bound.path;
    if (bound.reposDir) process.env.REPOS_DIR = bound.reposDir;
  }
  return process.env.BRAIN_ROOT || process.env.CLAUDE_PROJECT_DIR || process.cwd();
}

// For lib/vault.sh: the bound vault's path, then its repos dir; nothing when the env
// stands. A failure prints its reason on stdout, where the caller builds a verdict.
if (process.argv[1]?.replace(/\\/g, '/').endsWith('/lib/vault.mjs')) {
  try {
    const bound = boundVault();
    if (bound) console.log(`${bound.path}\n${bound.reposDir || ''}`.replace(/\\/g, '/'));
  } catch (e) { console.log(e.message); process.exitCode = 1; }
}
