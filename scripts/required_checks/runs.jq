# Picks the workflow runs whose jobs count for the required checks, one
# "<run ID> <workflow path>" line each. check_required_checks.sh runs it.
#
# Input: the pages of the workflow runs of the commit, slurped into a list.
# Arguments: $sha, $pr (a PR number or "merged"), $branch, $repo (owner/repo),
# and $expected, the table in workflows.json.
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
# does.

[.[].workflow_runs[]
  | select(.head_sha == $sha and .event == "pull_request"
      and (.path as $path | any($expected[]; .[1] == $path))
      and ($pr == "merged"
        or any(.pull_requests[]?;
             (.number | tostring) == $pr and .base.ref == $branch
             and ((.base.repo.url // "") | ascii_downcase | endswith("/repos/" + ($repo | ascii_downcase))))))
  | "\(.id) \(.path)"] | unique | .[]
