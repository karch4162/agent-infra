#!/usr/bin/env bash
# test-repos-entry.sh — init writes a repo's repos.json entry, doctor finds the
# repos that have none (INNOV-514).
#
#   resolve-repos.mjs --add-entry <name> --root <dir> ...   (/brain:init step 6b)
#   resolve-repos.mjs --check-entries                       (/brain:doctor check 4e)
#
# WHY THIS EXISTS. Nothing in the plugin wrote repos.json, so a repo onboarded by
# following init exactly was missing from it: no source: anchor could resolve into
# the repo and the CI mirror workflow never rebuilt it. Both failures are silent.
#
# Run:  bash tests/test-repos-entry.sh   (from anywhere)
# No network, no real vault: every call passes --vault <scratch>.
set -uo pipefail
unset BRAIN_ROOT CLAUDE_PROJECT_DIR REPOS_DIR  # never the real vault; see test-suite-isolation.sh

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd /  # outside this checkout, whose own vault binding beats BRAIN_ROOT (INNOV-516)
RESOLVE="$REPO_ROOT/brain/bin/resolve-repos.mjs"

PASSED=0
FAILED=0
TMPROOT="$(mktemp -d)"
cleanup() { rm -rf "$TMPROOT" 2>/dev/null || true; }
trap cleanup EXIT

pass() { PASSED=$((PASSED + 1)); echo "PASS $1"; }
fail() {
  FAILED=$((FAILED + 1))
  echo "FAIL $1"
  shift
  local l
  for l in "$@"; do echo "     $l"; done
}
assert_eq() { # name expected actual
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "expected: [$2]" "actual:   [$3]"; fi
}
assert_contains() { # name haystack needle
  if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1" "expected to contain: [$3]" "actual: [$2]"; fi
}

command -v node >/dev/null 2>&1 || { echo "FAIL node is required"; exit 1; }

# One checkout, one vault; each case resets only the files it reads.
REPO="$TMPROOT/checkout"
VAULT="$TMPROOT/vault"
mkdir -p "$REPO/src" "$REPO/services/auth/src" "$VAULT/graphify"
git -C "$REPO" init -q
git -C "$REPO" remote add origin 'https://user:s3cret@github.com/Acme/Web.git'
git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$VAULT" init -q
printf 'repos.local.json\n' >"$VAULT/.gitignore"

add() { # args... -> sets OUT, ST
  OUT="$(node "$RESOLVE" --vault "$VAULT" "$@" 2>&1)"; ST=$?
  OUT="${OUT//$'\r'/}"
}
entry() { # name -> compact JSON of the entry
  node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).repos;process.stdout.write(JSON.stringify(r[process.argv[2]])||"none")' "$VAULT/repos.json" "$1"
}
sum() { cksum <"$VAULT/repos.json"; }
reset() { rm -f "$VAULT/repos.json" "$VAULT/repos.local.json"; }

echo "--- A. --add-entry on a new repo ---"

# 1. No repos.json yet: created. The remote is canonical, with no credential.
reset
add --add-entry web --root "$REPO" --scope src/
assert_eq "add/new-vault-exit" "0" "$ST"
assert_contains "add/new-vault-verdict" "$OUT" "REPOS-ENTRY: ADDED web"
assert_eq "add/new-vault-entry" '{"remote":"github.com/acme/web","scopes":["src"]}' "$(entry web)"
assert_eq "add/no-credential" "0" "$(grep -c s3cret "$VAULT/repos.json")"
# The resolver, on this machine, now finds the checkout with no search hint.
got="$(node "$RESOLVE" --vault "$VAULT" --repos-dir "$TMPROOT/nowhere" --print-paths | tr -d '\r')"
assert_contains "add/local-cache-resolves" "$got" "/checkout"

# 2. Sub-folder scope: subPath comes from --root, a non-default branch is kept.
add --add-entry web-auth --root "$REPO/services/auth" --scope src --branch development
assert_eq "add/subpath-branch" \
  '{"remote":"github.com/acme/web","subPath":"services/auth","branch":"development","scopes":["src"]}' "$(entry web-auth)"

# 3. A branch equal to the remote's default is not recorded.
reset
add --add-entry web --root "$REPO" --scope . --branch main
assert_eq "add/default-branch-dropped" '{"remote":"github.com/acme/web","scopes":["."]}' "$(entry web)"

# 4. Everything else in the file survives byte for byte: other keys, hand
# formatting, CRLF (the vault is autocrlf).
reset
printf '{\r\n  "note": "a } brace and \\"repos\\": {",\r\n  "repos": {\r\n    "api": { "remote": "github.com/acme/api", "scopes": ["src"] }\r\n  },\r\n  "zz": [1, 2]\r\n}\r\n' >"$VAULT/repos.json"
add --add-entry web --root "$REPO" --scope src
want="$(printf '{\r\n  "note": "a } brace and \\"repos\\": {",\r\n  "repos": {\r\n    "api": { "remote": "github.com/acme/api", "scopes": ["src"] },\r\n    "web": {\r\n      "remote": "github.com/acme/web",\r\n      "scopes": [\r\n        "src"\r\n      ]\r\n    }\r\n  },\r\n  "zz": [1, 2]\r\n}\r\n.')"
assert_eq "add/preserves-formatting-crlf" "$want" "$(cat "$VAULT/repos.json"; printf .)"

# 5. An empty repos object.
printf '{"repos":{}}' >"$VAULT/repos.json"
add --add-entry web --root "$REPO" --scope src
assert_eq "add/empty-repos" '{"remote":"github.com/acme/web","scopes":["src"]}' "$(entry web)"

# 6. A vault that does not ignore repos.local.json: no machine path is left there
# to be committed (or to block a session worktree from publishing).
reset
: >"$VAULT/.gitignore"
add --add-entry web --root "$REPO" --scope src
assert_eq "add/cache-needs-gitignore" "0:absent" "$ST:$([[ -e "$VAULT/repos.local.json" ]] && echo present || echo absent)"
printf 'repos.local.json\n' >"$VAULT/.gitignore"

# 6b. The entry is in but the cache cannot be written: say ADDED, never "not changed".
reset
mkdir "$VAULT/repos.local.json"
add --add-entry web --root "$REPO" --scope src
assert_eq "add/cache-write-fails-exit" "0" "$ST"
assert_contains "add/cache-write-fails-still-added" "$OUT" "REPOS-ENTRY: ADDED web"
assert_contains "add/cache-write-fails-reported" "$OUT" "repos.local.json not written"
rmdir "$VAULT/repos.local.json"

echo "--- B. --add-entry on an already-listed repo ---"

# 7. Listed and matching: byte-identical.
printf '{"repos":{"web":{"remote":"git@github.com:acme/web.git","scopes":["src"],"extra":1}}}' >"$VAULT/repos.json"
before="$(sum)"
add --add-entry web --root "$REPO" --scope src
assert_eq "listed/unchanged" "0:$before" "$ST:$(sum)"
assert_contains "listed/verdict" "$OUT" "REPOS-ENTRY: KEPT web"

# 7b. ... and a second machine still gets its checkout cached.
rm -f "$VAULT/repos.local.json"
add --add-entry web --root "$REPO" --scope src
assert_eq "listed/caches-checkout" "present" "$([[ -e "$VAULT/repos.local.json" ]] && echo present || echo absent)"

# 7c. A name that belongs to another repo must not be pointed at this checkout.
printf '{"repos":{"web":{"remote":"github.com/acme/other"}}}' >"$VAULT/repos.json"
rm -f "$VAULT/repos.local.json"
add --add-entry web --root "$REPO" --scope src
assert_eq "listed/other-repo-not-cached" "absent" "$([[ -e "$VAULT/repos.local.json" ]] && echo present || echo absent)"

# 8. Listed with different and absent fields: still unchanged, each one named.
printf '{"repos":{"web":{"remote":"github.com/acme/web","branch":"release"}}}' >"$VAULT/repos.json"
before="$(sum)"
add --add-entry web --root "$REPO" --scope src --branch development
assert_eq "listed/differs-unchanged" "0:$before" "$ST:$(sum)"
assert_contains "listed/differs-verdict" "$OUT" "REPOS-ENTRY: DIFFERS web"
assert_contains "listed/differs-branch" "$OUT" 'branch: listed "release", detected "development"'
assert_contains "listed/differs-scopes" "$OUT" 'scopes: listed (none), detected ["src"]'

# 9. The same remote + subPath under another name: a twin makes the mirror name
# ambiguous (core/graph-inputs.mjs repoRow), so refuse and name the listed one.
printf '{"repos":{"store":{"remote":"github.com/acme/web"}}}' >"$VAULT/repos.json"
before="$(sum)"
add --add-entry web --root "$REPO" --scope src
assert_eq "listed/twin-refused" "1:$before" "$ST:$(sum)"
assert_contains "listed/twin-names-it" "$OUT" "store"

echo "--- C. --add-entry refusals write nothing ---"

refused() { # name args...
  local n="$1"; shift
  reset
  add "$@"
  assert_eq "refuse/$n" "1:absent" "$ST:$([[ -e "$VAULT/repos.json" ]] && echo present || echo absent)"
  assert_contains "refuse/$n-verdict" "$OUT" "REPOS-ENTRY: REFUSED"
}
refused bad-name --add-entry ../web --root "$REPO" --scope src
refused scope-escapes --add-entry web --root "$REPO" --scope ../src
refused scope-missing-dir --add-entry web --root "$REPO" --scope nope
refused bad-branch --add-entry web --root "$REPO" --scope src --branch '-x y'
refused unknown-flag --add-entry web --root "$REPO" --scopes src
refused no-root --add-entry web --scope src
refused not-a-checkout --add-entry web --root "$VAULT/graphify" --scope .
for url in "$TMPROOT/origin.git" 'C:/Users/me/web.git' 'C:\Users\me\web.git' 'file:///srv/web.git' '../web.git' '//server/share/web.git'; do
  git -C "$REPO" config remote.origin.url "$url"
  refused "local-remote[$url]" --add-entry web --root "$REPO" --scope src
done
# A token in the query string would be committed. The message must not echo it.
git -C "$REPO" config remote.origin.url 'https://github.com/acme/web.git?token=s3cret'
refused query-string --add-entry web --root "$REPO" --scope src
assert_eq "refuse/query-string-not-echoed" "0" "$(printf '%s' "$OUT" | grep -c s3cret)"
# insteadOf: remoteOf() reads the configured URL, so an entry with the rewritten one
# would never match this checkout again.
git -C "$REPO" config remote.origin.url 'gh:acme/web.git'
git -C "$REPO" config url.https://github.com/.insteadOf gh:
refused rewritten-url --add-entry web --root "$REPO" --scope src
git -C "$REPO" config --unset url.https://github.com/.insteadOf
git -C "$REPO" config remote.origin.url 'git@github.com:acme/web.git'
add --add-entry web --root "$REPO" --scope src
assert_eq "refuse/control-scp-remote-accepted" '{"remote":"github.com/acme/web","scopes":["src"]}' "$(entry web)"

# A repos.json that does not parse is never replaced.
printf '{"repos":{"api":' >"$VAULT/repos.json"
before="$(sum)"
add --add-entry web --root "$REPO" --scope src
assert_eq "refuse/corrupt-file-kept" "1:$before" "$ST:$(sum)"

echo "--- D. --check-entries: doctor check 4e ---"

claude_md() { # eol -> CLAUDE.md with a listed row, an unlisted row, a docs-only row, a placeholder
  printf "# V$1$1## Repos this brain covers$1$1| Area | Repo | Scope | Carve-out | Graph |$1|---|---|---|---|---|$1| a | \`C:\\\\x\\\\agent\` | see \`graphify/other/graph.json\` | \`graphify/api/.graphifyignore\` | \`graphify/api/graph.json\` |$1| b | \`/x/web-checkout\` | \`src/\` | \`graphify/web/.graphifyignore\` | \`graphify/web/graph.json\` |$1| c | \`C:\\\\x\\\\standards\` | docs-only | — | — |$1| {{area}} | \`{{path/to/repo}}\` | x | \`graphify/{{repo}}/.graphifyignore\` | \`graphify/{{repo}}/graph.json\` |$1$1## Other$1$1| Area | Repo |$1|---|---|$1| z | \`/x/unrelated\` |$1" >"$VAULT/CLAUDE.md"
}
mkdir -p "$VAULT/graphify/mirror-only" "$VAULT/graphify/leftover"
printf '{}' >"$VAULT/graphify/mirror-only/graph.json"
printf '{"repos":{"api":{"remote":"github.com/acme/api"}}}' >"$VAULT/repos.json"
want='NO-ENTRY mirror-only
NO-ENTRY standards
NO-ENTRY web'
for eol in '\n' '\r\n'; do
  claude_md "$eol"
  add --check-entries
  assert_eq "check/flags-rows-and-mirrors[$eol]" "0:$want" "$ST:$(printf '%s\n' "$OUT" | cut -d' ' -f1,2)"
done
assert_contains "check/remedy" "$OUT" "--add-entry"

# Negative control: the same vault with the entries present is OK.
printf '{"repos":{"api":{},"web":{},"standards":{},"mirror-only":{}}}' >"$VAULT/repos.json"
add --check-entries
assert_eq "check/all-listed" "0:REPOS-ENTRIES: OK - 4 covered repos, all listed in repos.json" "$ST:$OUT"

# No repos.json flags every covered repo; an unreadable one is never an OK.
rm -f "$VAULT/repos.json"
add --check-entries
assert_eq "check/no-file-flags-all" "4" "$(printf '%s\n' "$OUT" | grep -c '^NO-ENTRY ')"
printf '{"repos":' >"$VAULT/repos.json"
add --check-entries
assert_contains "check/unreadable" "$OUT" "REPOS-ENTRIES: UNREADABLE"

echo "--- E. the skills run it ---"

has() { # name file needle
  if grep -qF -- "$3" "$REPO_ROOT/$2"; then pass "$1"; else fail "$1" "$2 must contain: $3"; fi
}
has "init/adds-entry" brain/skills/init/SKILL.md 'resolve-repos.mjs" --vault "<vault>" --add-entry'
has "init/commits-entry" brain/skills/init/SKILL.md '--pr-paths CLAUDE.md repos.json'
has "portable/adds-entry" brain/references/portable.md 'run resolve-repos.mjs --session ID -- --add-entry'
has "portable/commits-entry" brain/references/portable.md '--pr-paths CLAUDE.md repos.json'
has "doctor/checks-entries" brain/skills/doctor/SKILL.md '--check-entries'
if grep -q 'repos\.json' "$REPO_ROOT/brain/templates/saveinclude"; then
  fail "saveinclude/no-repos-json" "repos.json is a governance file: it ships through a PR, never a save"
else pass "saveinclude/no-repos-json"; fi
has "gitignore/template-ignores-cache" brain/templates/gitignore 'repos.local.json'

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
