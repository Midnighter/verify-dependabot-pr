# Gives each required check one line: pass, fail or pending, the check's name,
# and why, separated by tabs. check_required_checks.sh runs it.
#
# Input: the pages of the check runs of the commit, slurped into a list.
# Arguments: $required, the status checks the branch's rules require; $expected,
# the table in workflows.json; and $jobs, the {id, path} of every job of the
# workflow runs that runs.jq picked.

# The github-advanced-security app, which produces the "CodeQL" check.
def code_scanning_app: 57789;
def actions_app: 15368;

[.[].check_runs[]] as $runs
| $required[]
| . as $req
# A required check counts only when a check run of that name from the app the
# rules name succeeded: another app can use the same name.
| [$runs[] | select(.name == $req.context and .app.id == $req.integration_id)] as $named
# The first row of the table whose pattern matches the check's name decides.
| ([$expected[] | select(.[0] as $re | $req.context | test($re))][0] | .[1]) as $path
# Naming the app is not enough for GitHub Actions. Any workflow whose token has
# `checks: write` can post a check run as GitHub Actions under any name, and
# since the newest run decides, a forged success would override a real failure.
# So a check from Actions counts only when its run is a job of a workflow run
# for this commit from the workflow file that workflows.json lists, on a pull
# request into the branch: a job's ID is its check run's ID, and a run posted
# through the checks API is no job. A run that is not bound that way is ignored,
# as if it had not been posted.
| (if $req.integration_id != actions_app then $named
   else [$named[] | select(.id as $id | any($jobs[]; .id == $id and .path == $path))]
   end) as $candidates
# When a check ran more than once on the commit, the newest run decides, as it
# does for GitHub. Run IDs only grow, so the newest is the highest ID. Start
# times would not do: a queued rerun has none yet, and would sort before the
# older run it replaces.
| ($candidates | sort_by(.id) | last) as $run
# The table, workflows.json, is kept by hand. A required check from Actions that
# is missing from it fails, with a message saying so, until someone adds it.
| if $req.integration_id == actions_app and $path == null and ($named | length) > 0
    then "fail\t\($req.context)\tno workflow is listed for this check in scripts/required_checks/workflows.json"
  elif $run == null and ($named | length) > 0
    then "pending\t\($req.context)\tno run reported from \($path)"
  elif $run == null then "pending\t\($req.context)\tno run reported"
  elif $run.status != "completed" then "pending\t\($req.context)\t\($run.status)"
  # A check counts only when it concluded success, with one exception. GitHub's
  # code scanning check, "CodeQL" from the github-advanced-security app,
  # concludes neutral on most Dependabot pull requests, titled "2 configurations
  # not found": it cannot compare alerts against main, and says so. GitHub lets
  # a neutral check satisfy the rules, and refusing it here would refuse nearly
  # every Dependabot PR. Only that notice is accepted, not any neutral result
  # from the app. No other check may be neutral, and none may be skipped.
  elif $run.conclusion == "success" then "pass\t\($req.context)\tsuccess"
  elif $run.conclusion == "neutral" and $req.context == "CodeQL"
    and $req.integration_id == code_scanning_app
    and (($run.output.title // "") | test("^[0-9]+ configurations? not found$"))
    then "pass\t\($req.context)\tneutral, \($run.output.title)"
  else "fail\t\($req.context)\t\($run.conclusion)"
  end
