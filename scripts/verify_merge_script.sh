#!/usr/bin/env bash
#
# Runs scripts/merge_dependabot_prs.sh against crafted pull requests and checks
# that it merges or skips each one as intended.
#
# The merge script keeps no copy of the action's commit rules, so there is
# nothing here about signatures or commit authorship. What it does cover is the
# script's mechanical safety, which holds whether or not a PR was reviewed:
# which pull requests it will touch at all, that every status check main's
# rules require succeeded on the commit, and that it pushes that exact commit
# rather than wherever the branch has moved to since.
#
# `gh` and `git` are replaced by stubs on PATH, so no network or repository is
# needed and nothing can be pushed. The push stub prints the ref it was given,
# which is the only signal a case reads as success: it stands in for a
# fast-forward of main, so a change that pushes the wrong commit, or pushes
# when it should not, is what these cases exist to catch.
#
# The stub answers the two REST calls scripts/check_required_checks.sh makes,
# which the cases below feed with the rules and check runs a real repository
# could hold, so that script runs unstubbed. `gh pr checks` exits 99: the merge
# script must not ask it, because the real one exits 0 for cancelled and
# skipped checks, which no stubbed exit status can show. This file cannot prove
# the response shapes match GitHub's; the live job runs the same check against
# the real API.
#
#   scripts/verify_merge_script.sh
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly MERGE_SCRIPT="${SCRIPT_DIR}/merge_dependabot_prs.sh"

readonly DEPENDABOT_ID=49699333
readonly BASE_REPO_ID=1260740686
readonly HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
readonly OTHER_SHA="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
export HEAD_SHA

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin"
PATH="${work}/bin:${PATH}"

# Serves PR_JSON for the pull request endpoint and applies whatever --jq filter
# the script asked for, so the script parses its own real output. CHECKS_EXIT
# decides nothing about checks (see below), and PR_VIEW_SHA what the PR's head
# is by the time the script re-reads it. RULES_JSON is what main's rules
# endpoint returns, and CHECK_RUNS_JSON what the check-runs endpoint returns,
# one JSON document per page. WORKFLOW_RUNS_JSON is what the endpoint listing a
# commit's workflow runs returns, and JOBS_JSON the jobs of each run by run ID.
# WORKFLOW_RUNS_FAILS and JOBS_FAIL make those requests fail. Everything that would change state succeeds silently.
cat >"${work}/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"repo view"*) echo "Midnighter/verify-dependabot-pr"; exit 0 ;;
  *"pr checks"*) echo "gh pr checks must not gate the push" >&2; exit 99 ;;
  *"check-runs"*) printf '%s\n' "${CHECK_RUNS_JSON}"; exit 0 ;;
  *"actions/runs?"*)
    [[ -z "${WORKFLOW_RUNS_FAILS:-}" ]] || { echo "gh: HTTP 403" >&2; exit 1; }
    printf '%s\n' "${WORKFLOW_RUNS_JSON}"
    exit 0 ;;
  *"actions/runs/"*"/jobs"*)
    [[ -z "${JOBS_FAIL:-}" ]] || { echo "gh: HTTP 502" >&2; exit 1; }
    [[ "$*" =~ actions/runs/([0-9]+)/jobs ]]
    printf '%s' "${JOBS_JSON}" | jq --compact-output --arg id "${BASH_REMATCH[1]}" '.[$id]'
    exit 0 ;;
  *"pr comment"* | *"--method POST"*) exit 0 ;;
  *"pr view"*) echo "${PR_VIEW_SHA:-${HEAD_SHA}}"; exit 0 ;;
esac

filter="."
previous=""
for arg in "$@"; do
  [[ "${previous}" == "--jq" ]] && filter="${arg}"
  previous="${arg}"
done

case "$*" in
  *"rules/branches"*) body="${RULES_JSON}" ;;
  *) body="${PR_JSON}" ;;
esac
printf '%s' "${body}" | jq -r "${filter}"
STUB

# The branch always looks rebased onto main, so the wait loop exits at once and
# a case is decided by the rules rather than by a timeout. The pre-push
# ancestry check asks about a commit SHA rather than the branch, and FF_EXIT
# decides that one, so a case can make the push a non-fast-forward.
cat >"${work}/bin/git" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  rev-parse) echo "${HEAD_SHA}" ;;
  merge-base)
    case "${!#}" in
      origin/*) exit 0 ;;
      *) exit "${FF_EXIT:-0}" ;;
    esac
    ;;
  push) echo "PUSHED $3" ;;
esac
exit 0
STUB
chmod +x "${work}/bin/gh" "${work}/bin/git"

# A pull request as the API returns it. head.repo is null when the pull request
# comes from a fork whose repository is gone.
pull_request() { # author type, state, base ref, head repo ID or null
  jq --null-input --arg type "$1" --arg state "$2" --arg base_ref "$3" \
    --argjson head_repo "$4" --argjson id "${DEPENDABOT_ID}" \
    --argjson base_repo "${BASE_REPO_ID}" \
    '{
      head: {
        ref: "dependabot/npm_and_yarn/example",
        repo: (if $head_repo == null then null else { id: $head_repo } end),
      },
      user: { login: "dependabot[bot]", id: $id, type: $type },
      state: $state,
      base: { ref: $base_ref, repo: { id: $base_repo } },
    }'
}

# A pull request every guard accepts, as a base for cases that vary one thing.
genuine_pull_request() {
  pull_request Bot open main "${BASE_REPO_ID}"
}

# main's required checks as [context, integration ID]. The IDs are GitHub
# Actions' and code scanning's.
readonly REQUIRED_CHECKS='[["zizmor", 15368], ["dependency-review", 15368],
  ["CodeQL", 57789], ["checks / ci (24)", 15368], ["checks / ci (26)", 15368],
  ["checks / live", 15368], ["checks / lockfile", 15368]]'

# What the rules endpoint returns for main, with the required checks in it.
rules_json() {
  jq --null-input --compact-output --argjson required "${REQUIRED_CHECKS}" '
    [{ type: "deletion" },
     { type: "required_status_checks",
       parameters: { required_status_checks:
         ($required | map({ context: .[0], integration_id: .[1] })) } }]'
}

# One page of the check-runs endpoint: a succeeded run of every required check,
# from its required app, then the jq filter given, applied to the list of runs.
check_runs_page() { # jq filter
  jq --null-input --compact-output --argjson required "${REQUIRED_CHECKS}" \
    "{ check_runs: (\$required | to_entries | map({
         id: (.key + 1), name: .value[0], app: { id: .value[1] },
         status: \"completed\", conclusion: \"success\",
         started_at: \"2026-12-17T10:00:00Z\" })
       | ${1:-.}) }"
}

# Every required check succeeded, except the one named, which gets the jq
# assignment given, such as '.conclusion = "cancelled"'.
check_runs_with() { # check name, jq assignment
  check_runs_page "map(if .name == \"$1\" then $2 else . end)"
}

# An extra run of one check with the ID given, as a rerun would be. A higher ID
# than the original's makes it the newer run, a lower one the older.
check_runs_rerun() { # check name, conclusion, run ID
  check_runs_page ". + [map(select(.name == \"$1\"))[0]
    | .id = $3 | .conclusion = \"$2\"]"
}

# The workflow runs of the commit's pull request, which hold the jobs behind
# the checks from GitHub Actions: CI for the four "checks / " jobs, and one run
# each for zizmor and dependency-review. The filter given applies to the list
# of runs.
workflow_runs_page() { # jq filter
  jq --null-input --compact-output --arg sha "${HEAD_SHA}" "{ workflow_runs: ([
      { id: 1001, path: \".github/workflows/ci.yml\" },
      { id: 1002, path: \".github/workflows/zizmor.yml\" },
      { id: 1003, path: \".github/workflows/dependency-review.yml\" }]
    | map(. + { event: \"pull_request\", head_sha: \$sha,
        pull_requests: [{ number: 42, base: { ref: \"main\",
          repo: { url: \"https://api.github.com/repos/Midnighter/verify-dependabot-pr\" } } }] })
    | ${1:-.}) }"
}

# The jobs of those runs. A job's ID is its check run's ID, which check_runs_page
# numbers from 1 in the order of the required checks: zizmor is 1,
# dependency-review 2, the four "checks / " jobs 4 to 7, and CodeQL, which is no
# workflow job, 3. ID 100 is a rerun of a CI job, as check_runs_rerun makes.
readonly JOBS='{ "1001": { "jobs": [{ "id": 4 }, { "id": 5 }, { "id": 6 }, { "id": 7 }, { "id": 100 }] },
  "1002": { "jobs": [{ "id": 1 }] }, "1003": { "jobs": [{ "id": 2 }] } }'

# By default every required check succeeded, so a case varies one thing.
RULES_JSON="$(rules_json)"
CHECK_RUNS_JSON="$(check_runs_page)"
WORKFLOW_RUNS_JSON="$(workflow_runs_page)"
JOBS_JSON="$(jq --compact-output . <<<"${JOBS}")"
export RULES_JSON CHECK_RUNS_JSON WORKFLOW_RUNS_JSON JOBS_JSON

failed=0

# Runs the merge script for one crafted pull request. "merge" means it reached
# the push with the commit it had checked; "skip" means it declined.
case_runs() { # name, merge|skip, PR JSON, env assignments...
  local name=$1 want=$2 pr_json=$3
  shift 3
  local output outcome

  # A pull_request call with a bad argument yields nothing, and the script then
  # skips because it could not read the PR, which would look like a pass.
  if ! jq --exit-status type >/dev/null 2>&1 <<<"${pr_json}"; then
    printf 'FAIL  %-50s the case built no pull request JSON\n' "${name}"
    failed=1
    return
  fi

  output=$(PR_JSON="${pr_json}" "$@" "${MERGE_SCRIPT}" 42 2>&1)
  if grep -q "^PUSHED ${HEAD_SHA}:refs/heads/main\$" <<<"${output}"; then
    outcome=merge
  elif grep -q '^PUSHED' <<<"${output}"; then
    outcome="pushed the wrong ref"
  else
    outcome=skip
  fi

  if [[ "${outcome}" == "${want}" ]]; then
    printf 'ok    %-50s %s\n' "${name}" "${outcome}"
  else
    printf 'FAIL  %-50s %s, wanted %s\n' "${name}" "${outcome}" "${want}"
    printf '        %s\n' "${output}"
    failed=1
  fi
}

echo "Pull requests the script must fast-forward main onto:"
case_runs "an open, same-repository Dependabot PR" merge \
  "$(genuine_pull_request)" env

echo "Pull requests the script must leave alone:"
case_runs "an author of type User holding Dependabot's ID" skip \
  "$(pull_request User open main "${BASE_REPO_ID}")" env
case_runs "a closed PR" skip \
  "$(pull_request Bot closed main "${BASE_REPO_ID}")" env
case_runs "a PR targeting a branch other than main" skip \
  "$(pull_request Bot open release "${BASE_REPO_ID}")" env
case_runs "a fork, by head repository ID" skip \
  "$(pull_request Bot open main 999999)" env
case_runs "a fork whose repository was deleted" skip \
  "$(pull_request Bot open main null)" env

echo "Required checks it must accept:"
# GitHub's code scanning check concludes neutral on most Dependabot PRs when it
# cannot find main's configurations, and the rules accept that. Nothing else
# may.
case_runs "code scanning neutral, configurations not found" merge \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_with CodeQL '.conclusion = "neutral"
    | .output = { title: "2 configurations not found" }')"
case_runs "a cancelled run that a newer run replaced" merge \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_rerun "checks / ci (24)" cancelled 0)"
case_runs "the required checks spread over two pages" merge \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_page '.[:3]')
$(check_runs_page '.[3:]')"

echo "Conditions under which it must not push:"
for conclusion in failure cancelled skipped neutral timed_out action_required stale; do
  case_runs "a required check ${conclusion}" skip \
    "$(genuine_pull_request)" env \
    "CHECK_RUNS_JSON=$(check_runs_with "checks / ci (24)" ".conclusion = \"${conclusion}\"")"
done
case_runs "a required check cancelled, and another neutral" skip \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_page 'map(if .name == "zizmor" then .conclusion = "neutral"
    elif .name == "checks / live" then .conclusion = "cancelled" else . end)')"
case_runs "a required check never reported" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "CHECK_RUNS_JSON=$(check_runs_page 'map(select(.name != "zizmor"))')"
case_runs "a required check is still running" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "CHECK_RUNS_JSON=$(check_runs_with zizmor '.status = "in_progress" | .conclusion = null')"
case_runs "a required check only from a different app" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "CHECK_RUNS_JSON=$(check_runs_with dependency-review '.app.id = 99')"
case_runs "code scanning neutral from a different app" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "CHECK_RUNS_JSON=$(check_runs_with CodeQL '.app.id = 99 | .conclusion = "neutral"
    | .output = { title: "2 configurations not found" }')"
case_runs "code scanning neutral for another reason" skip \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_with CodeQL '.conclusion = "neutral"
    | .output = { title: "New alerts found" }')"
case_runs "code scanning neutral with no explanation" skip \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_with CodeQL '.conclusion = "neutral"')"
case_runs "a newer run of a check was cancelled" skip \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_rerun "checks / ci (24)" cancelled 100)"
# A run that is queued has no start time yet, and must still count as the newest.
case_runs "a rerun is queued behind a succeeded run" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "CHECK_RUNS_JSON=$(check_runs_page '. + [map(select(.name == "checks / ci (24)"))[0]
    | .id = 100 | .status = "queued" | .conclusion = null | .started_at = null]')"

# Any workflow whose token has `checks: write` can post a check run under a
# required check's name, as GitHub Actions. It is no job of any workflow run.
forged='{ id: 200, name: "checks / ci (24)", app: { id: 15368 }, status: "completed",
  conclusion: "success", started_at: "2026-12-17T10:00:00Z" }'
case_runs "a forged success beside a failed required check" skip \
  "$(genuine_pull_request)" env \
  "CHECK_RUNS_JSON=$(check_runs_page "map(if .name == \"checks / ci (24)\" then .conclusion = \"failure\" else . end)
    | . + [${forged}]")"
case_runs "a forged success where the check never ran" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "CHECK_RUNS_JSON=$(check_runs_page "map(select(.name != \"checks / ci (24)\")) | . + [${forged}]")"
case_runs "a check from a workflow the table does not name" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(if .id == 1001 then .path = ".github/workflows/other.yml" else . end)')"
case_runs "a check from a workflow run of another event" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(if .id == 1001 then .event = "push" else . end)')"
case_runs "a check from a workflow run of another commit" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page "map(if .id == 1001 then .head_sha = \"${OTHER_SHA}\" else . end)")"
# A pull_request run uses the workflow files of the merge commit, so a branch
# whose ci.yml always succeeds can be the base of a pull request from the
# Dependabot branch. Its run has this commit as head and the listed path.
case_runs "a CI run of a pull request into another branch" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(if .id == 1001 then .pull_requests[0].base.ref = "evil" else . end)')"
case_runs "a CI run of another pull request into main" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(if .id == 1001 then .pull_requests[0].number = 99 else . end)')"
case_runs "a CI run of a pull request into another repository" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(if .id == 1001 then .pull_requests[0].base.repo.url = "https://api.github.com/repos/evil/fork" else . end)')"
case_runs "a CI run that lists no pull request" skip \
  "$(genuine_pull_request)" env CHECKS_TIMEOUT=0 CHECKS_POLL=1 \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(if .id == 1001 then .pull_requests = [] else . end)')"
case_runs "the pull request among several a run lists" merge \
  "$(genuine_pull_request)" env \
  "WORKFLOW_RUNS_JSON=$(workflow_runs_page 'map(.pull_requests = [{ number: 7, base: { ref: "main", repo: { url: "x" } } }] + .pull_requests)')"

# A failed request must read as "could not tell" at once, not as checks that
# have not started, which the script would wait out for CHECKS_TIMEOUT. Such a
# timeout would hang the case, so the case ending is what it asserts.
case_runs "the workflow run listing fails" skip \
  "$(genuine_pull_request)" env WORKFLOW_RUNS_FAILS=1 CHECKS_TIMEOUT=3600 CHECKS_POLL=3600
case_runs "a run's job listing fails" skip \
  "$(genuine_pull_request)" env JOBS_FAIL=1 CHECKS_TIMEOUT=3600 CHECKS_POLL=3600
case_runs "a required check from Actions that no workflow is listed for" skip \
  "$(genuine_pull_request)" env \
  "RULES_JSON=$(rules_json | jq --compact-output '(.[1].parameters.required_status_checks) += [{ context: "extra", integration_id: 15368 }]')" \
  "CHECK_RUNS_JSON=$(check_runs_page '. + [{ id: 8, name: "extra", app: { id: 15368 },
    status: "completed", conclusion: "success", started_at: "2026-12-17T10:00:00Z" }]')"
case_runs "the rules list no required checks" skip \
  "$(genuine_pull_request)" env 'RULES_JSON=[{"type":"deletion"}]'
case_runs "a required check without an integration ID" skip \
  "$(genuine_pull_request)" env \
  'RULES_JSON=[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"}]}}]'
case_runs "the PR head moved while checks ran" skip \
  "$(genuine_pull_request)" env "PR_VIEW_SHA=${OTHER_SHA}"
case_runs "the commit is not a fast-forward of main" skip \
  "$(genuine_pull_request)" env FF_EXIT=1

exit "${failed}"
