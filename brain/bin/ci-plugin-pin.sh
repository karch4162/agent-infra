#!/usr/bin/env bash
# ci-plugin-pin.sh: keep one rolling PR that moves a vault's CI plugin pin to the
# newest brain release (INNOV-470). Run by templates/github/workflows/brain-plugin-pin.yml.
#
# The pin is .github/brain-plugin-ref: one 40-hex release commit SHA, optionally
# followed by "# brain--vX.Y.Z". It lives outside .github/workflows/ because the
# Actions token cannot write there, and outside .brain/ because the vault gitignores
# that as machine-local state. brain-mirrors.yml holds a source-repo credential and
# merges its own PRs, so the pin stays an exact commit and every move is a PR a
# human merges. This script never merges anything.
#
#   ci-plugin-pin.sh --vault <checkout> [--dry-run]
#
# Env: PLUGIN_REPO (owner/name, default karch4162/agent-infra), BASE (PR base,
# default the checkout's branch), PIN_PUSH_AUTH (an http extraheader value applied
# to the one push only; unset = git's own auth), BRAIN_GH (gh command, default gh).
#
# Prints one PLUGIN-PIN: line. CURRENT (pin is the newest release), PENDING (the
# open PR already pins it), SKIPPED (a human closed our PR for this release unmerged;
# a later release is proposed again), UPDATED (branch pushed, PR opened or edited; with
# --dry-run, nothing pushed), REFUSED (exit 1: malformed pin, lookup or push failed, or
# a commit on the branch that changes more than the pin file, which a force-push would lose).
set -uo pipefail

PIN_FILE=.github/brain-plugin-ref
BRANCH=brain-ci/plugin-pin
REPO=${PLUGIN_REPO:-karch4162/agent-infra}
GH=${BRAIN_GH:-gh}
vault="" dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --vault) vault=${2:-}; shift 2 ;;
    --dry-run) dry=1; shift ;;
    *) echo "usage: ci-plugin-pin.sh --vault <checkout> [--dry-run]" >&2; exit 2 ;;
  esac
done
[ -n "$vault" ] || { echo "usage: ci-plugin-pin.sh --vault <checkout> [--dry-run]" >&2; exit 2; }
refuse() { echo "PLUGIN-PIN: REFUSED - $*"; exit 1; }
is_sha() { [[ "$1" =~ ^[0-9a-f]{40}$ ]]; }

# Same rule as the workflows' pin step: strip CR and # comments, exactly one 40-hex line.
read_pin() { tr -d '\r' | sed 's/#.*//' | tr -d ' \t' | grep -v '^$'; }
# Git against the vault's origin; PIN_PUSH_AUTH (if set) applies to these calls only.
origin_git() {
  if [ -n "${PIN_PUSH_AUTH:-}" ]; then
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" GIT_CONFIG_VALUE_0="$PIN_PUSH_AUTH" \
      git -C "$vault" "$@"
  else
    git -C "$vault" "$@"
  fi
}
[ -f "$vault/$PIN_FILE" ] || refuse "no $PIN_FILE in the vault"
cur=$(read_pin < "$vault/$PIN_FILE")
is_sha "$cur" || refuse "$PIN_FILE must hold one 40-hex brain release commit SHA"

url="https://github.com/$REPO.git"
refs=$(git ls-remote --tags "$url" 'refs/tags/brain--v*') || refuse "could not list tags on $REPO"
# "<maj> <min> <patch> <commit> <tag>", oldest first. Release tags only; an annotated
# tag's peeled ^{} line names its commit and wins over the tag object.
tags=$(printf '%s\n' "$refs" | tr -d '\r' | awk -F'\t' '
  { ref = $2; peeled = sub(/\^\{\}$/, "", ref); tag = ref; sub(/^refs\/tags\//, "", tag)
    if (tag !~ /^brain--v[0-9]+\.[0-9]+\.[0-9]+$/) next
    if (peeled || !(tag in sha)) sha[tag] = $1 }
  END { for (t in sha) { v = t; sub(/^brain--v/, "", v); split(v, p, "."); print p[1], p[2], p[3], sha[t], t } }' |
  sort -k1,1n -k2,2n -k3,3n)
[ -n "$tags" ] || refuse "no brain--vX.Y.Z tag on $REPO"
new_sha=$(printf '%s\n' "$tags" | tail -n 1 | cut -d' ' -f4)
new_tag=$(printf '%s\n' "$tags" | tail -n 1 | cut -d' ' -f5)
is_sha "$new_sha" || refuse "$new_tag resolved to '$new_sha', not a commit SHA"

if [ "$cur" = "$new_sha" ]; then echo "PLUGIN-PIN: CURRENT $new_tag ($cur)"; exit 0; fi
# The old version: the release tag at the pinned commit, else the pin file's comment.
old_tag=$(printf '%s\n' "$tags" | awk -v s="$cur" '$4 == s { t = $5 } END { print t }')
[ -n "$old_tag" ] || old_tag=$(tr -d '\r' < "$vault/$PIN_FILE" | grep -o 'brain--v[0-9][0-9.]*[0-9]' | head -n 1)
[ -n "$old_tag" ] || old_tag="an untagged commit"
title="chore(brain): pin the CI plugin to $new_tag"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{
  echo "Moves this vault's CI plugin pin (\`$PIN_FILE\`) from $old_tag to $new_tag."
  echo
  echo "- from: \`$cur\` ($old_tag)"
  echo "- to: \`$new_sha\` ($new_tag)"
  # Releases after the pinned one, up to the new one.
  between=$(printf '%s\n' "$tags" | awk -v s="$cur" 'seen { printf "%s%s", sep, $5; sep = ", " } $4 == s { seen = 1 }')
  [ -n "$between" ] && echo "- releases in this move: $between"
  echo
  echo "Opened by the brain plugin pin workflow, which never merges: brain-mirrors.yml runs"
  echo "this commit with the vault's source-repo credential, so review what changed under"
  echo "brain/ and merge by hand. A later release updates this PR in place."
  echo
  echo "## brain/ commits ($old_tag..$new_tag)"
  echo
  if git clone -q --bare --filter=blob:none "$url" "$work/plugin.git" 2>/dev/null &&
     log=$(git -C "$work/plugin.git" log --format='- %s' "$cur..$new_sha" -- brain/ 2>/dev/null); then
    n=$(printf '%s\n' "$log" | grep -c . || true)
    printf '%s\n' "$log" | head -n 200
    [ "$n" -gt 200 ] && echo "- ... and $((n - 200)) more"
    [ "$n" -eq 0 ] && echo "(no commits under brain/)"
  else
    echo "(commit list unavailable: could not read $cur..$new_sha from $REPO)"
  fi
} > "$work/body.md"

if [ "$dry" = 1 ]; then
  echo "PLUGIN-PIN: UPDATED $old_tag -> $new_tag (dry run: no branch pushed, no PR)"
  cat "$work/body.md"
  exit 0
fi

# Look before writing: a failed lookup must not push, and an open PR whose branch
# already pins this release is left alone (no daily force-push of identical content).
# That is decided by the branch's pin file, never by the PR's title.
# --head matches the branch name in ANY repo, so a fork PR from a branch called
# brain-ci/plugin-pin is listed too; only this repo's own branch is ours.
open=$("$GH" pr list --head "$BRANCH" --state open --json url,title,isCrossRepository \
  --jq '.[] | .url + "\t" + (.isCrossRepository | tostring) + "\t" + .title') ||
  refuse "could not list open PRs for $BRANCH"
own=$(printf '%s\n' "$open" | awk -F'\t' '$2 == "false" { print; exit }')
pr_url=$(printf '%s\n' "$own" | cut -f1)
# The branch as we saw it: the push below is leased on exactly this commit (or on the
# branch not existing), so nothing pushed after this look is ever overwritten.
remote_head=""
origin_git fetch -q origin "refs/heads/$BRANCH" 2>/dev/null && remote_head=$(git -C "$vault" rev-parse FETCH_HEAD)
if [ -n "$pr_url" ] && [ -n "$remote_head" ] &&
   [ "$(git -C "$vault" show "$remote_head:$PIN_FILE" 2>/dev/null | read_pin)" = "$new_sha" ]; then
  echo "PLUGIN-PIN: PENDING $new_tag - $pr_url"; exit 0
fi
# A human closing our PR unmerged skips that release (INNOV-490). gh's closed state
# includes merged PRs; only CLOSED counts. The release a closed PR proposed is its
# frozen head's pin file (refs/pull/<n>/head), never its title.
closed=$("$GH" pr list --head "$BRANCH" --state closed --json number,url,isCrossRepository,state \
  --jq '.[] | (.number | tostring) + "\t" + .url + "\t" + (.isCrossRepository | tostring) + "\t" + .state') ||
  refuse "could not list closed PRs for $BRANCH"
while IFS=$'\t' read -r n curl cross st; do
  [ "$cross" = false ] && [ "$st" = CLOSED ] || continue
  origin_git fetch -q origin "refs/pull/$n/head" 2>/dev/null || refuse "could not read closed PR $curl"
  if [ "$(git -C "$vault" show "FETCH_HEAD:$PIN_FILE" 2>/dev/null | read_pin)" = "$new_sha" ]; then
    echo "PLUGIN-PIN: SKIPPED $new_tag - $curl was closed unmerged"; exit 0
  fi
done <<< "$(printf '%s\n' "$closed" | tr -d '\r')"

base=${BASE:-$(git -C "$vault" rev-parse --abbrev-ref HEAD)}
# A commit on the branch that changes anything but the pin file is a human's (INNOV-491):
# the bot's branch is one pin-only commit on the base. Never force-push over it; say so
# once per branch head on the open PR. A merge commit lists no files, so it counts too.
if [ -n "$remote_head" ]; then
  extra=""
  for c in $(git -C "$vault" rev-list "HEAD..$remote_head"); do
    [ "$(git -C "$vault" diff-tree --no-commit-id --name-only -r "$c")" = "$PIN_FILE" ] || extra="$extra ${c:0:12}"
  done
  if [ -n "$extra" ]; then
    msg="$BRANCH has commit(s) that change more than $PIN_FILE:$extra. Not force-pushing $new_tag over them; land or drop them, then delete the branch or reset it to the pin commit."
    if [ -n "$pr_url" ]; then
      mark="<!-- brain-plugin-pin: refused ${remote_head:0:12} -->"
      seen=$("$GH" pr view "$pr_url" --json comments --jq '.comments[].body') || refuse "$msg (could not read $pr_url)"
      if ! printf '%s\n' "$seen" | grep -qF -- "$mark"; then
        printf '%s\n\n%s\n' "PLUGIN-PIN: REFUSED - $msg" "$mark" > "$work/comment.md"
        "$GH" pr comment "$pr_url" --body-file "$work/comment.md" >/dev/null || refuse "$msg (could not comment on $pr_url)"
      fi
    fi
    refuse "$msg"
  fi
fi
# The branch is rebuilt from the base each run, so the PR is always one commit.
git -C "$vault" switch -q -C "$BRANCH" || refuse "could not create $BRANCH"
printf '%s  # %s\n' "$new_sha" "$new_tag" > "$vault/$PIN_FILE"
git -C "$vault" add -- "$PIN_FILE" && git -C "$vault" commit -q -m "$title" || refuse "could not commit $PIN_FILE"
origin_git push -q --force-with-lease="refs/heads/$BRANCH:$remote_head" origin "HEAD:refs/heads/$BRANCH" || refuse "push of $BRANCH failed"
if [ -n "$pr_url" ]; then
  "$GH" pr edit "$pr_url" --title "$title" --body-file "$work/body.md" >/dev/null || refuse "pushed $BRANCH but could not edit $pr_url"
else
  pr_url=$("$GH" pr create --base "$base" --head "$BRANCH" --title "$title" --body-file "$work/body.md") ||
    refuse "pushed $BRANCH but could not open its PR"
fi
echo "PLUGIN-PIN: UPDATED $old_tag -> $new_tag - $pr_url"
