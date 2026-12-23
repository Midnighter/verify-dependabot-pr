#!/usr/bin/env bash
#
# Says whether every status check that a branch's rules require has succeeded
# on one commit. scripts/dependabot_prs.sh asks this before it pushes
# through the admin bypass, which skips the rules, so this is the only place the
# required checks gate that push.
#
#   scripts/check_required_checks.sh <owner/repo> <sha> <branch> <PR number>
#   scripts/check_required_checks.sh <owner/repo> <sha> <branch> merged
#
# It prints one line per required check: pass, fail or pending, the check's
# name, and why. The exit status is the verdict:
#
#   0  every required check succeeded
#   1  a required check ended in anything but success: failure, cancelled,
#      skipped, neutral, timed out, action required; or it is a GitHub Actions
#      check that required_checks/workflows.json lists no workflow for
#   2  nothing has failed, but a required check is still running or has not
#      reported yet; asking again later can change the answer
#   3  it could not tell, because the rules list no required checks, or one
#      without the app that must produce it, or GitHub did not answer a request
#
# `gh pr checks` is no stand-in. It exits 0 when checks were cancelled or
# skipped, because its exit status looks only at failed and pending checks
# (still so in GitHub CLI 2.106.1), and `--required` filters what a pull request
# reports instead of listing what the rules require.
#
# So this reads the required list from the rules and the results for the exact
# commit, not for a pull request whose head can move.
#
# The rules that decide are in scripts/required_checks/, each explained next to
# its code: runs.jq picks the workflow runs whose jobs count, verdicts.jq gives
# each required check its line, and workflows.json lists the workflow file that
# produces each required check from GitHub Actions.
#
# Only check runs are understood. A required check without an integration ID
# could be a commit status, which this does not read, so it is refused.
#
set -euo pipefail

if [[ $# -ne 4 || ! "$4" =~ ^([0-9]+|merged)$ ]]; then
  echo "Usage: $0 <owner/repo> <sha> <branch> <PR number | merged>" >&2
  exit 64
fi
repo=$1
sha=$2
branch=$3
pr=$4

RULES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/required_checks"
readonly RULES_DIR

# Says why it could not read something, and ends with the verdict "cannot tell".
cannot_read() { # what
  echo "cannot tell: GitHub did not answer a request for $1" >&2
  exit 3
}

# The workflow file that produces each required check from GitHub Actions: a
# regular expression for the check's name, and the file's path.
expected=$(jq --compact-output --exit-status 'if type == "array" then . else error end' \
  "${RULES_DIR}/workflows.json" 2>/dev/null) || {
  echo "cannot tell: ${RULES_DIR}/workflows.json is missing or not a JSON list" >&2
  exit 3
}

required=$(gh api "repos/${repo}/rules/branches/${branch}" \
  --jq '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]] | unique') ||
  cannot_read "the rules of ${branch}"

if ! jq --exit-status 'length > 0 and all(.[]; (.integration_id | type) == "number")' \
  >/dev/null <<<"${required}"; then
  echo "cannot tell what ${branch} requires: the rules list no required status checks, or one without an integration ID" >&2
  exit 3
fi

# The jobs of every listed workflow's pull request run on this commit, as
# {id, path}. All attempts count: the newest check run decides below. Each
# request is read into a variable first, because a failure inside a process
# substitution or a pipeline's first command would go unseen and read as no
# runs, which looks like checks that have not started.
# --paginate prints one JSON document per page, which --slurp reads as a list.
workflow_runs=$(gh api --paginate "repos/${repo}/actions/runs?head_sha=${sha}&event=pull_request&per_page=100") ||
  cannot_read "the workflow runs of ${sha}"
runs_to_read=$(jq --raw-output --slurp --arg sha "${sha}" --arg pr "${pr}" \
  --arg branch "${branch}" --arg repo "${repo}" --argjson expected "${expected}" \
  --from-file "${RULES_DIR}/runs.jq" <<<"${workflow_runs}") ||
  cannot_read "the workflow runs of ${sha}, which were not JSON"

jobs='[]'
while read -r run_id run_path; do
  [[ -n "${run_id}" ]] || continue
  more=$(gh api --paginate "repos/${repo}/actions/runs/${run_id}/jobs?filter=all&per_page=100" |
    jq --compact-output --slurp --arg path "${run_path}" '[.[].jobs[] | {id, path: $path}]') ||
    cannot_read "the jobs of workflow run ${run_id}"
  jobs=$(jq --compact-output --argjson more "${more}" '. + $more' <<<"${jobs}")
done <<<"${runs_to_read}"

check_runs=$(gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100") ||
  cannot_read "the check runs of ${sha}"

verdicts=$(jq --raw-output --slurp --argjson required "${required}" \
  --argjson expected "${expected}" --argjson jobs "${jobs}" \
  --from-file "${RULES_DIR}/verdicts.jq" <<<"${check_runs}") ||
  cannot_read "the check runs of ${sha}, which were not JSON"

printf '%s\n' "${verdicts}"

if grep -q '^fail' <<<"${verdicts}"; then
  exit 1
fi
if grep -q '^pending' <<<"${verdicts}"; then
  exit 2
fi
# Each required check yields one line, so success means all of them passed.
# Anything else is a bug here, and must not read as success.
if [[ "$(grep -c '^pass' <<<"${verdicts}" || true)" != "$(jq length <<<"${required}")" ]]; then
  exit 3
fi
