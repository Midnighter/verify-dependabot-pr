#!/usr/bin/env bash
#
# Shows what a Dependabot PR's head changes beyond the commit you reviewed, for
# a PR that scripts/merge_dependabot_prs.sh skipped as "not the reviewed
# change". It only reads: it fetches the two commits and prints, in order,
#
#   1. both commits, one line each, and the head's commits that main lacks
#   2. for a head with one parent: the diff between replaying the reviewed
#      change onto that parent (as the merge script does) and the head, which
#      is exactly what nobody has reviewed yet; or the conflicting files when
#      the replay conflicts
#   3. the difference between the two commit messages, if any
#   4. git range-diff of the two changes, for a second view of the same thing
#
#   .agents/skills/merge-dependabot-pr/scripts/show_new_change.sh <reviewed SHA> <head SHA>
#
# Needs Git 2.40 or later for `git merge-tree --write-tree`, like the merge
# script, and an `origin` remote pointing at GitHub.
set -euo pipefail

usage() {
  echo "Usage: $0 <reviewed SHA> <head SHA>  (full 40-character SHAs)" >&2
  exit 2
}
[[ "${1:-}" == -h || "${1:-}" == --help ]] && usage
[[ $# -eq 2 && "$1" =~ ^[0-9a-f]{40}$ && "$2" =~ ^[0-9a-f]{40}$ ]] || usage
reviewed=$1
head=$2

for sha in "${reviewed}" "${head}"; do
  git cat-file -e "${sha}^{commit}" 2>/dev/null || git fetch --quiet origin "${sha}" || {
    echo "Cannot fetch ${sha} from origin. Check the SHA, or run: git fetch origin" >&2
    exit 1
  }
done

echo "== Commits"
git log -1 --format='reviewed %H  parent %P  %s' "${reviewed}"
git log -1 --format='head     %H  parent %P  %s' "${head}"

# A genuine rebase leaves one commit on top of main; more means someone stacked
# commits on the branch.
main_ref=${MAIN_REF:-origin/main}
if git fetch --quiet origin main 2>/dev/null || git rev-parse -q --verify "${main_ref}" >/dev/null; then
  echo
  echo "== Commits on the head that ${main_ref} does not have:"
  git log --format='%H %an <%ae> %s' "${main_ref}..${head}"
fi

read -r -a parents <<<"$(git rev-list --parents -n 1 "${head}")"
base=$(git merge-base "${reviewed}" "${head}") || {
  echo "The two commits share no history; review the head from scratch." >&2
  exit 1
}

echo
if [[ ${#parents[@]} -ne 2 ]]; then
  echo "== The head has $(( ${#parents[@]} - 1 )) parents, so it is no replay of one commit."
  echo "== Commits on the head since the reviewed commit's base:"
  git log --format='%H %an <%ae> %s' "${base}..${head}"
  range_old="${reviewed}^..${reviewed}"
  range_new="${base}..${head}"
else
  range_old="${reviewed}^..${reviewed}"
  range_new="${head}^..${head}"
  replay_base=$(git merge-base "${reviewed}" "${parents[1]}")
  if expected=$(git merge-tree --write-tree --merge-base="${replay_base}" "${parents[1]}" "${reviewed}" 2>/dev/null); then
    if git diff --quiet "${expected}" "${head}"; then
      echo "== Content: identical to replaying the reviewed change onto the head's parent."
    else
      echo "== Content the head adds or changes beyond the reviewed change:"
      git diff --stat "${expected}" "${head}"
      git diff "${expected}" "${head}"
    fi
  else
    echo "== The reviewed change conflicts when replayed onto the head's parent, in:"
    git merge-tree --write-tree --name-only --merge-base="${replay_base}" "${parents[1]}" "${reviewed}" |
      sed -n '2,/^$/p' | sed '/^$/d' || true
  fi
fi

echo
if [[ "$(git log -1 --format=%B "${reviewed}")" == "$(git log -1 --format=%B "${head}")" ]]; then
  echo "== Commit message: unchanged."
else
  echo "== Commit message differs:"
  diff <(git log -1 --format=%B "${reviewed}") <(git log -1 --format=%B "${head}") || true
fi

echo
echo "== git range-diff ${range_old} ${range_new}"
git range-diff --no-color "${range_old}" "${range_new}" || true
