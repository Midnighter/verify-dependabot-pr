#!/usr/bin/env bash
#
# Says whether every status check that a branch's rules require has succeeded
# on one commit. scripts/merge_dependabot_prs.sh asks this before it pushes
# through the admin bypass, which skips the rules, so this is the only place the
# required checks gate that push.
#
#   scripts/check_required_checks.sh <owner/repo> <sha> [<branch>]
#
# It prints one line per required check: pass, fail or pending, the check's
# name, and why. The exit status is the verdict:
#
#   0  every required check succeeded
#   1  a required check ended in anything but success: failure, cancelled,
#      skipped, neutral, timed out, action required
#   2  nothing has failed, but a required check is still running or has not
#      reported yet; asking again later can change the answer
#   3  it could not tell, because the rules list no required checks, or one
#      without the app that must produce it
#
# `gh pr checks` is no stand-in. It exits 0 when checks were cancelled or
# skipped, because its exit status looks only at failed and pending checks
# (still so in GitHub CLI 2.106.1), and `--required` filters what a pull request
# reports instead of listing what the rules require.
#
# So this reads the required list from the rules and the results for the exact
# commit, not for a pull request whose head can move. A required check counts
# only when a check run of that name from the app the rules name succeeded:
# another app can use the same name. When a check ran more than once on the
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

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 <owner/repo> <sha> [<branch>]" >&2
  exit 64
fi
repo=$1
sha=$2
branch=${3:-main}

# The github-advanced-security app, which produces the "CodeQL" check.
readonly CODE_SCANNING_APP_ID=57789

required=$(gh api "repos/${repo}/rules/branches/${branch}" \
  --jq '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]] | unique')

if ! jq --exit-status 'length > 0 and all(.[]; (.integration_id | type) == "number")' \
  >/dev/null <<<"${required}"; then
  echo "cannot tell what ${branch} requires: the rules list no required status checks, or one without an integration ID" >&2
  exit 3
fi

# --paginate prints one JSON document per page, which --slurp reads as a list.
verdicts=$(gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" |
  jq --raw-output --slurp --argjson required "${required}" \
    --argjson code_scanning_app "${CODE_SCANNING_APP_ID}" '
    [.[].check_runs[]] as $runs
    | $required[]
    | . as $req
    | ([$runs[] | select(.name == $req.context and .app.id == $req.integration_id)]
        | sort_by(.id) | last) as $run
    | if $run == null then "pending\t\($req.context)\tno run reported"
      elif $run.status != "completed" then "pending\t\($req.context)\t\($run.status)"
      elif $run.conclusion == "success" then "pass\t\($req.context)\tsuccess"
      elif $run.conclusion == "neutral" and $req.context == "CodeQL"
        and $req.integration_id == $code_scanning_app
        and (($run.output.title // "") | test("^[0-9]+ configurations? not found$"))
        then "pass\t\($req.context)\tneutral, \($run.output.title)"
      else "fail\t\($req.context)\t\($run.conclusion)"
      end')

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
