#!/usr/bin/env bash
#
# Says whether every status check that a branch's rules require has succeeded
# on one commit. scripts/merge_dependabot_prs.sh asks this before it pushes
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
#      check that the table below lists no workflow for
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
# commit, not for a pull request whose head can move. A required check counts
# only when a check run of that name from the app the rules name succeeded:
# another app can use the same name.
#
# Naming the app is not enough for GitHub Actions. Any workflow whose token has
# `checks: write` can post a check run as GitHub Actions under any name, and
# since the newest run decides, a forged success would override a real failure.
# So a check from Actions counts only when its run is a job of a workflow run
# for this commit from the workflow file below, on a pull request into the
# branch: a job's ID is its check run's ID, and a run posted through the checks
# API is no job. A run that is not bound that way is ignored, as if it had not
# been posted.
#
# The pull request matters because a `pull_request` run uses the workflow files
# of the merge commit. Someone could push a branch whose ci.yml reports success
# whatever happens, open a pull request from the Dependabot branch into it, and
# get a run with this commit as its head and the listed path, but the wrong
# base. So the run must list the pull request given, and its base must be this
# repository's branch. The argument "merged" skips that, for the pull requests
# that were merged already: GitHub lists none for their runs. Only the live job
# passes it, and only to read history; it must never gate a push.
#
# That binds a check to a workflow file in a pull request into the branch, not
# to what the file holds. A pull request into the branch can edit ci.yml itself
# and decide what the job reports; this cannot see that, and reading the diff of
# the pull request, workflow files included, before running the merge script
# does. The table is kept here by hand. A required check from Actions that is
# missing from it fails, with a message saying so, until someone adds it.
#
# When a check ran more than once on the
# commit, the newest run decides, as it does for GitHub. Run IDs only grow, so
# the newest is the highest ID. Start times would not do: a queued rerun has
# none yet, and would sort before the older run it replaces.
#
# A check counts only when it concluded success, with one exception. GitHub's
# code scanning check, "CodeQL" from the github-advanced-security app, concludes
# neutral on most Dependabot pull requests, titled "2 configurations not
# found": it cannot compare alerts against main, and says so. GitHub lets a
# neutral check satisfy the rules, and refusing it here would refuse nearly
# every Dependabot PR. Only that notice is accepted, not any neutral result
# from the app. No other check may be neutral, and none may be skipped.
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

# Says why it could not read something, and ends with the verdict "cannot tell".
cannot_read() { # what
  echo "cannot tell: GitHub did not answer a request for $1" >&2
  exit 3
}

# The github-advanced-security app, which produces the "CodeQL" check.
readonly CODE_SCANNING_APP_ID=57789
readonly ACTIONS_APP_ID=15368

# The workflow file that produces each required check from GitHub Actions: a
# regular expression for the check's name, and the file's path.
readonly EXPECTED_WORKFLOWS='[
  ["^zizmor$", ".github/workflows/zizmor.yml"],
  ["^dependency-review$", ".github/workflows/dependency-review.yml"],
  ["^checks / ", ".github/workflows/ci.yml"]
]'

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
  --arg branch "${branch}" --arg repo "${repo}" --argjson expected "${EXPECTED_WORKFLOWS}" '
  [.[].workflow_runs[]
    | select(.head_sha == $sha and .event == "pull_request"
        and (.path as $path | any($expected[]; .[1] == $path))
        and ($pr == "merged"
          or any(.pull_requests[]?;
               (.number | tostring) == $pr and .base.ref == $branch
               and ((.base.repo.url // "") | ascii_downcase | endswith("/repos/" + ($repo | ascii_downcase))))))
    | "\(.id) \(.path)"] | unique | .[]' <<<"${workflow_runs}") ||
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
    --argjson code_scanning_app "${CODE_SCANNING_APP_ID}" \
    --argjson actions_app "${ACTIONS_APP_ID}" \
    --argjson expected "${EXPECTED_WORKFLOWS}" --argjson jobs "${jobs}" '
    [.[].check_runs[]] as $runs
    | $required[]
    | . as $req
    | [$runs[] | select(.name == $req.context and .app.id == $req.integration_id)] as $named
    | ([$expected[] | select(.[0] as $re | $req.context | test($re))][0] | .[1]) as $path
    | (if $req.integration_id != $actions_app then $named
       else [$named[] | select(.id as $id | any($jobs[]; .id == $id and .path == $path))]
       end) as $candidates
    | ($candidates | sort_by(.id) | last) as $run
    | if $req.integration_id == $actions_app and $path == null and ($named | length) > 0
        then "fail\t\($req.context)\tno workflow is listed for this check in check_required_checks.sh"
      elif $run == null and ($named | length) > 0 and $path != null
        then "pending\t\($req.context)\tno run reported from \($path)"
      elif $run == null then "pending\t\($req.context)\tno run reported"
      elif $run.status != "completed" then "pending\t\($req.context)\t\($run.status)"
      elif $run.conclusion == "success" then "pass\t\($req.context)\tsuccess"
      elif $run.conclusion == "neutral" and $req.context == "CodeQL"
        and $req.integration_id == $code_scanning_app
        and (($run.output.title // "") | test("^[0-9]+ configurations? not found$"))
        then "pass\t\($req.context)\tneutral, \($run.output.title)"
      else "fail\t\($req.context)\t\($run.conclusion)"
      end' <<<"${check_runs}") || cannot_read "the check runs of ${sha}, which were not JSON"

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
