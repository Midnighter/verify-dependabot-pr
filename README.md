<p align="center">
  <img src=".github/assets/logo.svg" alt="Verify Dependabot PR logo: a robot in a face-ID frame with a check mark" width="200">
</p>

# Verify Dependabot PR

[![CI](https://github.com/Midnighter/verify-dependabot-pr/actions/workflows/ci.yml/badge.svg)](https://github.com/Midnighter/verify-dependabot-pr/actions/workflows/ci.yml)

Securely verify that a pull request is genuinely authored by Dependabot before allowing it to be merged.

## Security boundary disclaimer

This action verifies that a PR was opened by the official Dependabot bot account
(by login name, account type **and** numeric account ID), that every commit on it
is a commit GitHub verified with Dependabot as its author, that Dependabot is
also who last pushed the head branch, and that the result applies to the head
commit the workflow ran for. It is a defence-in-depth control, not a
cryptographic proof of supply chain integrity. An attacker who has already
compromised GitHub's infrastructure or the Dependabot service itself is outside
the threat model. Always review Dependabot PRs for unexpected dependency
changes regardless of this action's result.

## Quickstart

This Action is intended to be used for merging Dependabot pull requests
automatically. The workflow below verifies the pull request and merges it in a
workflow that the pull request cannot change.

> [!WARNING]
> **Do not run the merge from a `pull_request` workflow.** GitHub runs a
> `pull_request` workflow as the pull request's own branch defines it. Someone
> who can push to a Dependabot branch can therefore replace the step that runs
> this action with one that always passes, under the same job name, and a
> required status check cannot tell the two apart. A `workflow_run` workflow
> always runs as the default branch defines it, whatever the pull request
> changes.

Add the following workflow. It runs when your CI workflow finishes for a pull
request that Dependabot pushed, verifies that the head commit CI ran for is
still the pull request's head and is Dependabot's, and then merges that commit
if it is a patch or minor update.

Reference the action by a release tag or, better, by the commit SHA that the tag
points to. `main` does not contain the built action.

```yaml
name: Merge Dependabot PR

# Runs from the default branch, never from the pull request, so a push to a
# Dependabot branch cannot change what this workflow does. It checks out no
# code from the pull request and runs none.
on: # zizmor: ignore[dangerous-triggers] runs no code from the pull request
  workflow_run:
    # Every workflow whose checks the branch rules require. Each completed run
    # tries the merge, and GitHub accepts it only once every required check on
    # the head commit has passed.
    workflows: [CI]
    types: [completed]

permissions: {}

jobs:
  verify:
    # The actor only saves a run on other pull requests; the action decides.
    if: >-
      github.event.workflow_run.event == 'pull_request' &&
      github.event.workflow_run.conclusion == 'success' &&
      github.event.workflow_run.actor.login == 'dependabot[bot]'
    permissions:
      contents: read
      pull-requests: read
    runs-on: ubuntu-slim
    timeout-minutes: 5
    outputs:
      verified: ${{ steps.verify.outputs.verified }}
      head-sha: ${{ steps.verify.outputs.head-sha }}
    steps:
      - name: Verify Dependabot PR
        id: verify
        uses: Midnighter/verify-dependabot-pr@0.5.0
        with:
          pr-number: ${{ github.event.workflow_run.pull_requests[0].number }}
          head-sha: ${{ github.event.workflow_run.head_sha }}

  merge:
    needs: [verify]
    if: needs.verify.outputs.verified == 'true'
    permissions:
      contents: write
      pull-requests: write
    runs-on: ubuntu-slim
    timeout-minutes: 5
    # Several workflows can finish at once; one merge attempt at a time.
    concurrency:
      group: merge-dependabot-${{ github.event.workflow_run.pull_requests[0].number }}
    env:
      GH_TOKEN: ${{ github.token }}
      GH_REPO: ${{ github.repository }}
      PR_NUMBER: ${{ github.event.workflow_run.pull_requests[0].number }}
      HEAD_SHA: ${{ needs.verify.outputs.head-sha }}
    steps:
      - name: Merge the verified commit if it is a patch or minor update
        run: |
          if ! [[ "$HEAD_SHA" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
            echo "::error::The action returned no verified head commit."
            exit 1
          fi

          # The action verified every commit as Dependabot's, so this message
          # is Dependabot's own metadata. It lists each update's type, except
          # in a security update, whose type follows from the versions in its
          # "Updates `name` from x to y" or "Bumps name from x to y." line,
          # as dependabot/fetch-metadata works it out. A dependency with
          # neither prints "unknown", and the update is left for review.
          types=$(gh api "repos/${GH_REPO}/commits/${HEAD_SHA}" --jq .commit.message | awk '
            function kind(from, to,  f, t) {
              sub(/^v/, "", from); sub(/^v/, "", to)
              if (from == to) return "unknown"
              split(from, f, "."); split(to, t, ".")
              if (f[1] != t[1]) return "version-update:semver-major"
              if (f[2] != t[2]) return "version-update:semver-minor"
              return "version-update:semver-patch"
            }
            function flush() { if (name != "" && !typed) untyped[name]++; name = "" }
            /^---$/ { yaml = 1; next }
            /^\.\.\.$/ { flush(); yaml = 0; next }
            yaml && /^- dependency-name: / { flush(); name = $3; gsub(/"/, "", name); typed = 0; next }
            yaml && /^  update-type: / { typed = 1; print $2; next }
            !yaml && /^Updates `[^`]+` from [^ ]+ to [^ ]+$/ {
              n = $2; gsub(/`/, "", n); found[n]++; print kind($4, $6); next
            }
            !yaml && /^Bumps [^ ]+ from [^ ]+ to [^ ]+\.$/ {
              n = $2; sub(/^\[/, "", n); sub(/\].*/, "", n); v = $6; sub(/\.$/, "", v)
              found[n]++; print kind($4, v); next
            }
            END { flush(); for (n in untyped) if (found[n] < untyped[n]) print "unknown: " n }
          ')
          if [ -z "$types" ] || grep -qvxE 'version-update:semver-(patch|minor)' <<<"$types"; then
            echo "::notice::Not only patch or minor updates (${types:-none listed}); leaving it for review."
            exit 0
          fi

          # Merge only once nothing blocks it, so the runs that finish before
          # the last required check do not fail. GitHub enforces the rules
          # either way; this only decides when to ask.
          for _ in 1 2 3 4 5 6; do
            status=$(gh pr view "$PR_NUMBER" --json state,mergeStateStatus \
              --jq '.state + " " + .mergeStateStatus')
            [ "$status" != "OPEN UNKNOWN" ] && break
            sleep 5
          done
          if [ "$status" != "OPEN CLEAN" ]; then
            echo "::notice::Not merging yet: ${status}. A later run tries again."
            exit 0
          fi

          # Fails if anyone pushed since the action verified the head commit.
          gh pr merge "$PR_NUMBER" --squash --match-head-commit "$HEAD_SHA"
```

Adapt it to your repository:

- **`workflows`** lists the workflows by their `name:`. List every workflow
  that produces a required status check, so that whichever finishes last
  triggers the merge. A required check that no listed workflow produces, such
  as CodeQL's default setup, can finish last and leave the pull request open
  until the next run.
- **`--squash`** is the merge method. Use one your branch rules allow.
- **Branch rules** still decide what may merge. [Require status
  checks](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches#require-status-checks-before-merging)
  for your tests: the workflow merges through them, without bypassing them.

Three choices in it are deliberate:

- **It merges directly instead of enabling auto-merge.** Auto-merge, once
  enabled, survives pushes by anyone with write access, and the checks that
  then let it merge come from workflows the new push defines. A direct merge
  conditioned on the verified commit fails as soon as the head changes.
- **It reads the update type from the commit message.**
  [`dependabot/fetch-metadata`](https://github.com/dependabot/fetch-metadata)
  needs a `pull_request` event and does not run here. The message is
  Dependabot's because the action has just verified the commit. Security
  updates, grouped or not, list no update type, so the workflow compares the
  versions the message gives, the same way `fetch-metadata` does. A grouped
  update merges only if every dependency in it is a patch or minor update, and
  one whose versions the message does not give is left for review.
- **It does not approve the pull request.** Approving with `GITHUB_TOKEN` needs
  the setting that [allows GitHub Actions to approve pull
  requests](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/enabling-features-for-your-repository/managing-github-actions-settings-for-a-repository#preventing-github-actions-from-creating-or-approving-pull-requests),
  and with it a workflow on any branch can approve that branch's pull request.
  If your rules require approval of the most recent push, which Dependabot
  always makes, the pull request stays blocked; see [Merging through a GitHub
  App](#merging-through-a-github-app).

## Inputs

| Input                  | Required | Default                                     | Description                                                                                                                                                                                         |
| ---------------------- | -------- | ------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `github-token`         | No       | `${{ github.token }}`                       | GitHub token used for REST API calls.                                                                                                                                                               |
| `pr-number`            | No       | `${{ github.event.pull_request.number }}`   | Number of the pull request to verify.                                                                                                                                                               |
| `head-sha`             | No       | `${{ github.event.pull_request.head.sha }}` | Head commit SHA the workflow ran for. The action fails if the PR's head is a different commit.                                                                                                      |
| `expected-id`          | No       | `49699333`                                  | Dependabot's numeric account ID. Set it only on GitHub Enterprise Server, where the Dependabot account has its own ID. On GitHub.com any other value fails the action.                              |
| `expected-web-flow-id` | No       | `19864447`                                  | The account ID of `web-flow`, which GitHub signs its own commits as. Set it only on GitHub Enterprise Server, which has its own `web-flow` account. On GitHub.com any other value fails the action. |

On `pull_request` and `pull_request_target` events the defaults are right. On
other events, such as `workflow_dispatch`, pass `pr-number` and `head-sha`
together.

Every check is always on. Version 0.3.0 removed the inputs that turned checks
off or changed what they compare against; see the [changelog](CHANGELOG.md). A
workflow that still passes one gets a warning from the runner, and the action
ignores it.

## Outputs

| Output                 | Description                                                                                                    |
| ---------------------- | -------------------------------------------------------------------------------------------------------------- |
| `verified`             | `"true"` if all checks passed; `"false"` otherwise, including when the action stops on an error.               |
| `reason`               | Human-readable failure reason. Empty string on success.                                                        |
| `checked-commit-count` | Number of commits inspected across all pages.                                                                  |
| `head-sha`             | The head commit SHA that was verified. Empty unless `verified` is `"true"`. Approve or merge only this commit. |

## Advanced examples

### GitHub Enterprise Server (GHES)

The action calls the API of the GitHub instance its runner belongs to, so it
needs no URL. Two accounts have their own ID on each GHES instance, and the
action needs both:

- Dependabot, which authors the commits, as `expected-id`.
- `web-flow`, which GitHub signs its own commits as, as `expected-web-flow-id`.

```yaml
- name: Verify Dependabot PR
  id: verify
  uses: Midnighter/verify-dependabot-pr@0.5.0
  with:
    expected-id: "1234" # Dependabot's account ID on your instance.
    expected-web-flow-id: "5678" # web-flow's account ID on your instance.
```

> [!IMPORTANT]
> **Ask your instance administrator for these two IDs.** It is tempting to look
> them up by name:
>
> ```bash
> gh api --hostname ghes.example.com 'users/web-flow' --jq .id
> ```
>
> That inverts what the action is for. The action exists because an account
> name proves nothing: GitHub works out a commit's author and committer from
> the email addresses written into the commit, so a commit can name any
> account. A name lookup answers "which ID does the account _called_ `web-flow`
> have", so a wrong answer would be trusted as readily as a right one.
>
> It matters most for `web-flow`, an ordinary account name that anyone on the
> instance may have registered before GitHub's signing account did. A lookup
> would return that account's ID, and the action would then accept its commits.
> `dependabot[bot]` is safer, because GitHub reserves the `[bot]` suffix for
> app accounts, but the IDs are worth confirming with someone who administers
> the instance rather than taking from an API that answers by name.
>
> On GitHub.com neither input needs setting: both IDs are fixed, and the action
> rejects any other value.

The action also reads the repository's activity, to check that Dependabot is
who last pushed the head branch. That endpoint exists on GitHub Enterprise
Server 3.19 and later and needs no permission beyond `contents: read`. On an
older instance it answers `404`, and the action fails rather than skip the
check.

### Merging through a GitHub App

The [Quickstart](#quickstart) workflow cannot merge if your branch rules
require **approval of the most recent reviewable push**. Dependabot always makes
that push, and the workflow does not approve, so the pull request stays
`BLOCKED`. To keep the rule for everyone else, let a GitHub App that only the
default branch can use merge past it, while every other rule still applies.

1. **Create a GitHub App** under **Settings → Developer settings → GitHub
   Apps**, with no webhook and these repository permissions: **Contents: Read
   and write** and **Pull requests: Read and write**. If Dependabot updates
   GitHub Actions in the repository, also grant **Workflows: Read and write**,
   which GitHub requires for changes to workflow files, and uncomment
   `permission-workflows` in the workflow below. The token asks only for the
   permissions listed there, and asking for one the installation lacks fails.
   Install it on this repository only, and generate a private key. If you add
   a permission later, also accept it on the installation.
2. **Create an environment** named `dependabot-merge` under **Settings →
   Environments**. Under **Deployment branches and tags**, allow only your
   default branch. Add the private key as the environment secret
   `MERGE_APP_PRIVATE_KEY` and the App's client ID as the environment variable
   `MERGE_APP_CLIENT_ID`.
3. **Split off last-push approval.** Turn it off in your existing ruleset,
   which keeps requiring pull requests, status checks, signatures and the rest
   for everyone, the App included. Add a second ruleset on the default branch
   with only a **Require a pull request before merging** rule that has
   last-push approval on, and add the App to that ruleset's bypass list with
   **For pull requests only**. The App then bypasses only that one setting.
4. **Change the `merge` job** of the Quickstart workflow as below. The
   update-type check stays as it is.

```diff
   merge:
     needs: [verify]
     if: needs.verify.outputs.verified == 'true'
+    # Only runs from the default branch can deploy to this environment, so
+    # only they get the App's private key.
+    environment: dependabot-merge
     permissions:
-      contents: write
-      pull-requests: write
+      contents: read
     runs-on: ubuntu-slim
     timeout-minutes: 5
     # Several workflows can finish at once; one merge attempt at a time.
     concurrency:
       group: merge-dependabot-${{ github.event.workflow_run.pull_requests[0].number }}
     env:
-      GH_TOKEN: ${{ github.token }}
       GH_REPO: ${{ github.repository }}
       PR_NUMBER: ${{ github.event.workflow_run.pull_requests[0].number }}
       HEAD_SHA: ${{ needs.verify.outputs.head-sha }}
     steps:
+      - name: Get a token for the merging App
+        id: app-token
+        uses: actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0
+        with:
+          client-id: ${{ vars.MERGE_APP_CLIENT_ID }}
+          private-key: ${{ secrets.MERGE_APP_PRIVATE_KEY }}
+          permission-contents: write
+          permission-pull-requests: write
+          # Uncomment if you granted the App Workflows permission (step 1).
+          # permission-workflows: write
+
       - name: Merge the verified commit if it is a patch or minor update
+        env:
+          GH_TOKEN: ${{ steps.app-token.outputs.token }}
         run: |
           ...

-          # Merge only once nothing blocks it, so the runs that finish before
-          # the last required check do not fail. GitHub enforces the rules
-          # either way; this only decides when to ask.
-          for _ in 1 2 3 4 5 6; do
-            ...
-          fi
-
-          # Fails if anyone pushed since the action verified the head commit.
-          gh pr merge "$PR_NUMBER" --squash --match-head-commit "$HEAD_SHA"
+          # GitHub still enforces every rule the App cannot bypass. A later
+          # run retries only what time fixes: a required check that has not
+          # passed yet, or a conflict that Dependabot rebases away. Anything
+          # else fails the run, such as 409 because someone pushed after the
+          # action verified the head, or a rule that no later run satisfies.
+          if ! body=$(gh api --method PUT "repos/${GH_REPO}/pulls/${PR_NUMBER}/merge" \
+              -f merge_method=squash -f sha="$HEAD_SHA"); then
+            status=$(jq -r '.status // empty' <<<"$body" 2>/dev/null || true)
+            message=$(jq -r '.message // empty' <<<"$body" 2>/dev/null || true)
+            message=${message//$'\n'/ }
+            # Every violation GitHub lists must be one that a later run can
+            # clear; one that it cannot, such as a missing App permission,
+            # fails the run even when a check is still running.
+            retryable='Required status check "[^"]+" is (expected|in progress)\.|Pull Request has merge conflicts'
+            if [ "$status" = 405 ] &&
+              grep -qxE "(Repository rule violations found  )?(${retryable})(  ${retryable})*( *)" <<<"$message"; then
+              echo "::notice::Not merging yet: ${message}"
+              exit 0
+            fi
+            echo "::error::Not merging: ${message:-$body}"
+            exit 1
+          fi
```

The waiting loop goes because the App, too, sees the pull request as
`BLOCKED`, and `gh pr merge` refuses a blocked pull request, so the merge goes
through the REST API instead. Only two refusals end with a notice: a required
check that has not passed yet, and a merge conflict, which Dependabot resolves
by rebasing. The runs that finish before the last required check therefore
stay green, and the last one merges. Every other refusal fails the run, such
as a `409` because someone pushed after verification, a merge method your
rules do not allow, or a missing App permission.

Two things would undo the protection:

- **Do not add GitHub Actions as the bypass actor**, or let `GITHUB_TOKEN`
  merge past the rule. A `pull_request` workflow on any branch can use that
  identity, which is the attack the Quickstart avoids.
- **Do not store the private key as a repository secret.** A `pull_request`
  workflow that someone with write access pushes can read repository secrets.
  The environment's branch restriction is what keeps the key on the default
  branch.

### Using outputs in subsequent steps

Let later steps decide what to do instead of failing the job. Pass the outputs
to scripts through `env:` rather than writing `${{ }}` inside `run:`, so that
their content cannot run as shell code.

```yaml
- name: Verify Dependabot PR
  id: verify
  # Later steps still run; verified is "false" on any failure.
  continue-on-error: true
  uses: Midnighter/verify-dependabot-pr@0.5.0

- name: Report verification result
  run: |
    echo "Verified: ${VERIFIED}"
    echo "Commits checked: ${COMMIT_COUNT}"
    echo "Reason: ${REASON}"
  env:
    VERIFIED: ${{ steps.verify.outputs.verified }}
    COMMIT_COUNT: ${{ steps.verify.outputs.checked-commit-count }}
    REASON: ${{ steps.verify.outputs.reason }}

- name: Approve the verified commit
  if: steps.verify.outputs.verified == 'true'
  run: |
    gh api --method POST "repos/${GITHUB_REPOSITORY}/pulls/${PR_NUMBER}/reviews" \
      -f commit_id="$HEAD_SHA" -f event=APPROVE --silent
  env:
    PR_NUMBER: ${{ github.event.pull_request.number }}
    HEAD_SHA: ${{ steps.verify.outputs.head-sha }}
    GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

## Verifying a release

Each release attests that its `dist/index.js` was built by this repository's
release workflow, run for the release tag, from a commit on `main`. The release
commit adds only the bundle's three files under `dist/` to that source commit.
The script below checks both claims, and that the tag points to the release
commit. It needs `gh` 2.102 or later, signed in with `gh auth login`.

Save it as `verify-release.sh` and run it with the release tag and the full
40-character release commit SHA you reference in `uses:`:

```bash
bash verify-release.sh <release tag> <release commit SHA>
```

```bash
#!/usr/bin/env bash
# Usage: bash verify-release.sh <release tag> <release commit SHA>
set -euo pipefail
VERSION=${1:?release tag, such as 1.2.3}
RELEASE_SHA=${2:?release commit SHA you reference in uses:}
REPO=Midnighter/verify-dependabot-pr
WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

# Before 2.102.0, gh compared --source-ref case-insensitively.
if [[ ! "$(gh --version)" =~ gh\ version\ ([0-9]+)\.([0-9]+) ]] \
  || ((BASH_REMATCH[1] < 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] < 102))); then
  echo "error: gh 2.102.0 or later is required, found: $(gh --version | head -n1)" >&2
  exit 1
fi

# `uses:` needs a full SHA, and a short one could resolve to another commit.
if [[ ! "${RELEASE_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: the release commit must be a full 40-character lowercase SHA." >&2
  exit 1
fi

# The tag must point to that commit. Follow an annotated tag to its commit.
REF=$(gh api "repos/${REPO}/git/ref/tags/${VERSION}" --jq '.object.type + " " + .object.sha')
read -r TYPE OBJECT <<<"${REF}"
while [[ "${TYPE}" == tag ]]; do
  REF=$(gh api "repos/${REPO}/git/tags/${OBJECT}" --jq '.object.type + " " + .object.sha')
  read -r TYPE OBJECT <<<"${REF}"
done
if [[ "${TYPE}" != commit || "${OBJECT}" != "${RELEASE_SHA}" ]]; then
  echo "error: tag ${VERSION} points to ${OBJECT}, not to ${RELEASE_SHA}." >&2
  exit 1
fi

# The commit the release was built from is the release commit's only parent.
SOURCE_SHA=$(gh api "repos/${REPO}/commits/${RELEASE_SHA}" \
  --jq 'if (.parents | length) == 1 then .parents[0].sha else error("expected one parent") end')

# The release commit adds the bundle's three files to that parent, and nothing
# else. A package.json under dist/ would change how Node loads index.js.
gh api "repos/${REPO}/compare/${SOURCE_SHA}...${RELEASE_SHA}" \
  --jq 'if .total_commits == 1 and ([.files[] | .status + " " + .filename] | sort) == ["added dist/index.js", "added dist/index.js.LEGAL.txt", "added dist/index.js.map"] then "ok" else error("release commit does not add exactly the three dist/index.js files") end' >/dev/null

# The bundle at that commit was built by the release workflow, run for this tag
# at the source commit, on a GitHub-hosted runner.
curl -fsSL -o "${WORK}/index.js" "https://raw.githubusercontent.com/${REPO}/${RELEASE_SHA}/dist/index.js"
gh attestation verify "${WORK}/index.js" --repo "${REPO}" \
  --signer-workflow "${REPO}/.github/workflows/release.yml" \
  --source-ref "refs/tags/${VERSION}" \
  --source-digest "${SOURCE_SHA}" \
  --signer-digest "${SOURCE_SHA}" \
  --deny-self-hosted-runners

# The source commit is on main.
gh api "repos/${REPO}/compare/main...${SOURCE_SHA}" \
  --jq 'if .status == "behind" or .status == "identical" then "ok" else error("source commit is not on main: " + .status) end' >/dev/null
echo "Verified ${VERSION}: ${RELEASE_SHA} was built from ${SOURCE_SHA} on main."
```

The attestation covers only `dist/index.js`. The check that the release commit
adds nothing but the three `dist/index.js` files covers `action.yml` and every
other file, and the tag check ties the commit you verified to the release. Reference
the action by that release commit SHA, not by tag.

## Required permissions

The following permissions must be granted to the workflow job. No write
permissions are required.

```yaml
permissions:
  contents: read # Read commits on the PR head branch, and who pushed it.
  pull-requests: read # Read PR author metadata.
```

If your repository or organisation enforces a restrictive default permissions
policy, add these lines explicitly to the job or workflow that calls this action.

## Branch protection setup

The [Quickstart](#quickstart) workflow is the gate: it merges nothing it has not
verified, and it runs as the default branch defines it. Keep branch rules that
require your tests to pass, so that its merge goes through them.

Do not rely on a required status check named after the job that runs this
action. A required check names a job, not the workflow file it comes from, and
a pull request's own workflows can report a passing job under the same name
without running the action. In an organisation, a ruleset that requires a
workflow under **Require workflows to pass before merging** does pin the
workflow file to a ref the pull request cannot change.

## Threat model

This action is designed to prevent the following attack scenarios:

| Scenario                                                                                                                                       | Mitigated? | How                                                                                                                                                                                                                                                                             |
| ---------------------------------------------------------------------------------------------------------------------------------------------- | ---------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| A person or another bot opens a PR under a name that looks like Dependabot's                                                                   | Yes        | The PR author must be `dependabot[bot]`, of type `Bot`, with Dependabot's account ID.                                                                                                                                                                                           |
| Attacker creates a bot account named `dependabot`                                                                                              | Yes        | Numeric account ID check; GitHub also reserves `[bot]` suffix accounts.                                                                                                                                                                                                         |
| Someone with push access adds or amends a commit on Dependabot's branch that names Dependabot as its author                                    | Yes        | A commit counts only if GitHub verified its signature and its committer is `web-flow` or Dependabot, by account ID as well as login. A commit signed with a person's own key has that person as its committer.                                                                  |
| Someone with push access squash-merges a Dependabot PR carrying their own change, then force-pushes the signed result onto a Dependabot branch | Yes        | GitHub makes Dependabot the author of a squash merge, signs it as `web-flow`, and does so whatever the PR held, so the commit's own metadata cannot give it away. The newest push to the head branch must therefore be Dependabot's, and must end at the commit being verified. |
| Someone with push access points a Dependabot branch at an older genuine Dependabot commit, whose update has since been superseded              | Yes        | The newest push to the head branch must have ended at the head commit, so a branch moved to a commit pushed elsewhere is rejected.                                                                                                                                              |
| Commit pushed without a signature                                                                                                              | Yes        | Every commit must have a signature that GitHub verified.                                                                                                                                                                                                                        |
| Commit whose author or committer has no GitHub account                                                                                         | Yes        | Commits with a null author or committer are rejected.                                                                                                                                                                                                                           |
| PR from a fork                                                                                                                                 | Yes        | Head and base must be the same repository, compared by ID.                                                                                                                                                                                                                      |
| A commit is pushed while the workflow runs                                                                                                     | Yes        | The PR head must be the `head-sha` the workflow ran for and the last listed commit. Approve and merge only the `head-sha` output.                                                                                                                                               |
| Pagination bypass — malicious commit on page 2+                                                                                                | Yes        | All commit pages are fetched, and their count must equal the PR's commit count.                                                                                                                                                                                                 |
| The token is sent to another host                                                                                                              | Yes        | The API URL is always the runner's own `GITHUB_API_URL`.                                                                                                                                                                                                                        |
| Transient API failure causes a false pass                                                                                                      | Yes        | Exponential backoff retry; failures set `verified` to `false` and fail the step.                                                                                                                                                                                                |

This action does **not** protect against:

- A compromised Dependabot service issuing PRs with malicious dependency updates.
- A repository admin who grants write access to an untrusted actor.
- A workflow that the pull request can change. Running this action from a
  `pull_request` workflow lets a push to the branch replace the step, and a
  pending auto-merge then merges on the replacement's result. Run it as the
  [Quickstart](#quickstart) does.
- Attacks that occur after a PR has been merged.

## Troubleshooting

### `verified` is `false` but the PR looks legitimate

Check the `reason` output for the specific failure. Common causes:

- _A commit is not verified, or its committer is neither web-flow nor
  Dependabot_ — Someone rebased, amended or pushed to Dependabot's branch, so
  the commit is no longer Dependabot's. Comment `@dependabot recreate` on the PR
  to have Dependabot rebuild it.
- _The newest push to the branch was made by someone else_ — The head commit may
  look like Dependabot's and still have been put there by a person, which is
  what this check is for. Read the diff before merging. If the push was
  innocent, `@dependabot recreate` has Dependabot push the branch itself again.
- _No push to the branch is recorded_ — The action could not establish who put
  the head commit on the branch, so it refuses rather than assume. It reads the
  repository's activity, which goes back a limited time, so a pull request left
  open long enough for its last push to age out fails here. Comment
  `@dependabot recreate` to give it a fresh one.
- _The PR head is not the head commit that the workflow ran for_ — The PR
  changed while the workflow ran. The push that changed it starts a new run,
  which verifies the new head.
- _Author ID mismatch_ — On GitHub.com, remove `expected-id`. On GHES, set it to
  your instance's Dependabot account ID (see
  [GitHub Enterprise Server](#github-enterprise-server-ghes)).
- _Committer `web-flow` has ID X, not Y_ — On GitHub.com, remove
  `expected-web-flow-id`. On GHES, set it to your instance's `web-flow` account
  ID. If the two IDs in the message are both plausible accounts on your
  instance, treat it as a finding rather than a misconfiguration: one of them is
  not the account GitHub signs commits as.

### The action fails with `pr-number is required` or `head-sha is required`

The workflow does not run on a `pull_request` event. Pass `pr-number` and
`head-sha` yourself.

On `workflow_run`, `pr-number` is empty when GitHub lists no pull request for
the run, which it does for a branch in a fork. The action fails, and nothing is
merged.

### The action fails with an API rate-limit error

Pass a token with higher rate limits via the `github-token` input, or ensure
the workflow does not run too frequently.

### The action fails on GitHub Enterprise Server

The action calls the API of the instance its runner belongs to. Set
`expected-id` to that instance's Dependabot account ID, and make sure the token
can read the repository's pull requests and commits.

### `checked-commit-count` is `0`

The API listed no commits for the PR, and `reason` says `PR has no commits.`
This happens when the PR's branch adds nothing to its base branch. A wrong
`pr-number` that points to no PR fails with an API error instead.

## Contributing

See [CONTRIBUTING.md](.github/CONTRIBUTING.md) for development setup, coding standards,
and the pull request process.

## License

[Apache-2.0](LICENSE)
