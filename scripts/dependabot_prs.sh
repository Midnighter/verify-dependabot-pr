#!/usr/bin/env bash
#
# Fast-forwards main onto Dependabot PRs you have reviewed, one at a time, so
# that dependabot's own signed commits land unchanged.
#
#   scripts/dependabot_prs.sh review <PR number>
#   scripts/dependabot_prs.sh merge <PR number>:<reviewed SHA> [...]
#
# "review" prints the diff of the PR's head and the "merge" command for exactly
# that commit, and changes nothing on GitHub. "merge" does this for each PR:
#
#   1. Comments "@dependabot rebase" on the PR if its branch is behind main, so
#      dependabot rebases and re-signs the commit itself.
#   2. Waits for dependabot to push the rebased commit, checks that it is still
#      the reviewed change, and waits for every status check that main's rules
#      require to succeed on it.
#   3. Approves that commit and fast-forwards main to it
#      (git push origin <sha>:refs/heads/main) - no merge commit, no squash,
#      preserving dependabot's original signature.
#
# It does not check that the commits came from Dependabot, and nothing else in
# this repository does either: no workflow here runs this action on this
# repository's own PRs, because an action cannot gate the PRs that change it.
# So reading the diff is the only authenticity check in the merge path, and the
# SHA you pass says which diff you read.
#
# The head of the PR must carry that same reviewed change. That means it is the
# reviewed commit, or all of these hold:
#
#   - it has one parent, and that parent is on main
#   - its tree is the one that replaying the reviewed commit's change onto that
#     parent gives, without conflicts (git merge-tree, so Git 2.40 or later)
#   - its commit message is the reviewed commit's
#   - GitHub reports its signature as verified
#
# Anything else skips the PR, and you review it again. That includes a rebase
# which dependabot resolved differently, such as a regenerated lockfile. Who
# signed a replayed commit is not checked: it lands only with the content and
# message you reviewed, but perhaps not under dependabot's name.
#
# The script deliberately keeps no copy of the action's rules. A copy drifts
# from src/policy.ts - this one twice lost rules the action had - and the
# machinery needed to stop it drifting costs more than the convenience is
# worth. If this repository ever wants the check in the merge path, the answer
# is to use its own released action, not to re-implement it here.
#
# What else it checks is mechanical, and independent of any review: that the PR
# is an open, same-repository Dependabot PR targeting main, that every required
# status check succeeded on the commit it is about to push, and that it
# approves and pushes that exact commit rather than wherever the branch has
# moved to since.
#
# main's ruleset (id 17334798) requires linear history and signed commits;
# a direct fast-forward push of an already-signed commit satisfies both. The
# push goes through the admin bypass, so the ruleset's required status checks
# do not gate it, and scripts/check_required_checks.sh does instead. It does
# not use `gh pr checks`, which exits 0 for cancelled and skipped checks.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CHECK_SCRIPT="${SCRIPT_DIR}/check_required_checks.sh"

usage() {
  echo "Usage: $0 review <PR number>" >&2
  echo "       $0 merge <PR number>:<reviewed SHA> [<PR number>:<reviewed SHA> ...]" >&2
  echo "A reviewed SHA is the full 40-character commit SHA." >&2
  exit 2
}

# Every argument is checked before anything happens, so a typo in the last one
# does not leave the batch half merged.
[[ $# -ge 2 ]] || usage
readonly COMMAND=$1
shift
case "${COMMAND}" in
  review) [[ $# -eq 1 && "$1" =~ ^[0-9]+$ ]] || usage ;;
  merge)
    for arg in "$@"; do
      [[ "${arg}" =~ ^[0-9]+:[0-9a-f]{40}$ ]] || usage
    done
    ;;
  *) usage ;;
esac

REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

REBASE_TIMEOUT="${REBASE_TIMEOUT:-300}" # seconds to wait for dependabot's rebase push
REBASE_POLL="${REBASE_POLL:-10}"        # seconds between polls
# Seconds to wait for every required check to finish on the pushed commit. CI
# takes about ten minutes, and a check that has not reported yet counts as
# unfinished.
CHECKS_TIMEOUT="${CHECKS_TIMEOUT:-1800}"
CHECKS_POLL="${CHECKS_POLL:-30}" # seconds between polls of the checks
DEPENDABOT_ID=49699333

# Sets branch to the PR's head branch, and fails for a PR this script must leave
# alone.
read_pr() { # PR number
  local pr_data author_id author_type state base_ref head_repo_id base_repo_id

  # head.repo is null when the PR comes from a deleted fork, so give it a
  # placeholder that cannot equal the base repo's ID.
  pr_data=$(gh api "repos/${REPO}/pulls/$1" \
    --jq '[.head.ref, (.user.id | tostring), .user.type, .state, .base.ref,
           (.head.repo.id // "none" | tostring), (.base.repo.id | tostring)] | @tsv') ||
    exit 1
  IFS=$'\t' read -r branch author_id author_type state base_ref head_repo_id base_repo_id <<<"${pr_data}"

  # Compare repositories by ID, because a repository can be renamed.
  [[ "${author_id}" == "${DEPENDABOT_ID}" && "${author_type}" == "Bot" && "${state}" == "open" && "${base_ref}" == "main" && "${head_repo_id}" == "${base_repo_id}" ]]
}

# Succeeds when a head carries the reviewed change, as the top of this file
# defines it. Otherwise prints why and fails. Every step returns explicitly,
# because set -e does not apply to a function called in a condition.
same_change() { # reviewed SHA, head SHA
  local reviewed=$1 head=$2 parents base tree verified

  [[ "${head}" != "${reviewed}" ]] || return 0
  # A branch that was rebased since the review no longer leads to the commit.
  git cat-file -e "${reviewed}^{commit}" 2>/dev/null ||
    git fetch --quiet origin "${reviewed}" ||
    { echo "cannot fetch the reviewed commit"; return 1; }
  read -r -a parents <<<"$(git rev-list --parents -n 1 "${head}")"
  [[ ${#parents[@]} -eq 2 ]] ||
    { echo "it does not have exactly one parent"; return 1; }
  git merge-base --is-ancestor "${parents[1]}" origin/main ||
    { echo "its parent is not on main"; return 1; }
  base=$(git merge-base "${reviewed}" origin/main) ||
    { echo "the reviewed commit shares no history with main"; return 1; }
  tree=$(git merge-tree --write-tree --merge-base="${base}" "${parents[1]}" "${reviewed}") ||
    { echo "the reviewed change does not replay onto its parent without conflicts"; return 1; }
  [[ "${tree}" == "$(git rev-parse "${head}^{tree}")" ]] ||
    { echo "its content differs"; return 1; }
  [[ "$(git log -1 --format=%B "${head}")" == "$(git log -1 --format=%B "${reviewed}")" ]] ||
    { echo "its commit message differs"; return 1; }
  verified=$(gh api "repos/${REPO}/commits/${head}" --jq '.commit.verification.verified') &&
    [[ "${verified}" == true ]] ||
    { echo "GitHub does not report its signature as verified"; return 1; }
}

if [[ "${COMMAND}" == review ]]; then
  if ! read_pr "$1"; then
    echo "PR #$1 is not an open, same-repository Dependabot PR targeting main" >&2
    exit 1
  fi
  git fetch origin -- "${branch}" main
  # Name the commit once, so the diff and the argument cannot disagree.
  sha=$(git rev-parse "origin/${branch}")
  git diff "origin/main...${sha}"
  echo "After reading the diff, merge it with: $0 merge $1:${sha}"
  exit 0
fi

for arg in "$@"; do
  pr=${arg%%:*}
  reviewed_sha=${arg#*:}
  echo "== PR #${pr} =="

  if ! read_pr "${pr}"; then
    echo "  skipping PR #${pr}: not an open, same-repository Dependabot PR targeting main"
    continue
  fi

  git fetch origin -- "${branch}" main

  # Judge progress by whether the branch contains origin/main, not by a head
  # change: dependabot may already be rebasing (e.g. after main moved), so a
  # new head does not prove our request was handled. Re-request if the head
  # changed but is still behind main.
  elapsed=0
  requested_sha=""
  recreated=false
  while true; do
    after_sha=$(git rev-parse "origin/${branch}")
    # Before asking for a rebase too: a branch that no longer carries the
    # reviewed change gets no comment.
    if ! reason=$(same_change "${reviewed_sha}" "${after_sha}"); then
      echo "  skipping PR #${pr}: head ${after_sha} is not the reviewed change of ${reviewed_sha}: ${reason}"
      echo "  review it again with: $0 review ${pr}"
      after_sha=""
      break
    fi
    if git merge-base --is-ancestor origin/main "${after_sha}"; then
      break
    fi
    if (( elapsed >= REBASE_TIMEOUT )); then
      if [[ "${recreated}" == true ]]; then
        echo "  timed out waiting for recreate; skipping PR #${pr}"
        after_sha=""
        break
      fi
      # Dependabot sometimes ignores rebase requests; recreate rebuilds the PR.
      echo "  timed out waiting for rebase; requesting recreate"
      gh pr comment "${pr}" --repo "${REPO}" --body "@dependabot recreate"
      recreated=true
      elapsed=0
    fi
    if [[ "${requested_sha}" != "${after_sha}" ]]; then
      echo "  requesting rebase (current head: ${after_sha:0:7})"
      gh pr comment "${pr}" --repo "${REPO}" --body "@dependabot rebase"
      requested_sha="${after_sha}"
    fi
    sleep "${REBASE_POLL}"
    elapsed=$((elapsed + REBASE_POLL))
    git fetch origin -- "${branch}" main
  done

  if [[ -z "${after_sha}" ]]; then
    continue
  fi
  echo "  head at ${after_sha:0:7}, waiting on required checks..."

  # Ask about the commit, never the PR: a PR's checks follow its head, which
  # can move away from after_sha and back. Exit 2 means checks are still
  # running or have not reported yet, so ask again; any other failure is final.
  elapsed=0
  while true; do
    checks_status=0
    verdicts=$("${CHECK_SCRIPT}" "${REPO}" "${after_sha}" main "${pr}" 2>&1) || checks_status=$?
    if (( checks_status != 2 || elapsed >= CHECKS_TIMEOUT )); then
      break
    fi
    sleep "${CHECKS_POLL}"
    elapsed=$((elapsed + CHECKS_POLL))
  done
  printf '    %s\n' "${verdicts//$'\n'/$'\n'    }"

  if (( checks_status != 0 )); then
    echo "  skipping PR #${pr}: required checks have not all succeeded on ${after_sha:0:7}"
    continue
  fi

  current_sha=$(gh pr view "${pr}" --repo "${REPO}" --json headRefOid --jq '.headRefOid')
  if [[ "${current_sha}" != "${after_sha}" ]]; then
    echo "  skipping PR #${pr}: PR head changed while waiting for checks (${after_sha:0:7} -> ${current_sha:0:7})"
    continue
  fi

  git fetch origin -- main

  if ! git merge-base --is-ancestor origin/main "${after_sha}"; then
    echo "  skipping PR #${pr}: ${after_sha:0:7} is not a fast-forward of main"
    continue
  fi

  # Approve and push the commit whose checks passed, not wherever the branch
  # points now.
  gh api --method POST "repos/${REPO}/pulls/${pr}/reviews" \
    -f commit_id="${after_sha}" -f event=APPROVE --silent

  git push origin "${after_sha}:refs/heads/main"
  echo "  merged."
done
