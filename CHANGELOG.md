# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.5.0] - 2026-12-24

### Security

- The action checks every pull request whatever the job's environment holds.
  Until now the entry point ran the checks only when `JEST_WORKER_ID` was
  empty, so anything that set that variable in the job, such as the workflow
  configuration, `GITHUB_ENV` or the runner, made releases up to 0.4.0 exit 0
  with no outputs and check nothing. The entry point is now `src/index.ts`,
  which always runs, and `src/main.ts` only exports `run` for the tests. A new
  test runs the built bundle with `JEST_WORKER_ID` set and expects the checks
  to run.
- The merge script `scripts/merge_dependabot_prs.sh` is now
  `scripts/dependabot_prs.sh`, with a `review` and a `merge` command. `merge`
  takes `<PR number>:<reviewed SHA>` arguments and pushes only the reviewed
  change. Until now the script took PR numbers, so a commit pushed to the branch between the
  review and the script's run was approved and pushed to `main` through the admin
  bypass. The head must be the reviewed commit, or a single commit on `main`
  with a verified signature, the same message, and exactly the tree that
  replaying the reviewed change there gives. Anything else is skipped for another
  review, including a rebase that had a conflict to resolve.
  `review <PR number>` prints the diff and the `merge` command for it. The
  script now needs Git 2.40 or later.
- The merge script `scripts/dependabot_prs.sh` no longer trusts the exit
  status of `gh pr checks` before it pushes to `main` through the admin bypass.
  That command exits 0 when required checks were cancelled or skipped, and
  `--required` filters what a pull request reports rather than listing what
  the rules require. The new `scripts/check_required_checks.sh` reads the
  required checks from `main`'s rules and the check runs of the exact commit
  being pushed. It accepts only `success`, plus the `neutral` conclusion of
  code scanning's `CodeQL` check when it reports that configurations were not
  found, and refuses cancelled, skipped, missing,
  still-running and wrong-app results. A check from GitHub Actions counts only
  when it is a job of the workflow file listed for it, in a run of the pull
  request being merged into `main`, so a check run posted through the checks
  API under a required check's name, or a run of a pull request into another
  branch, is ignored. When GitHub does not answer a request, the gate stops at
  once with "cannot tell" instead of waiting for checks.
- The documented release verification checked only the signer workflow's path,
  so an attestation from a different version of `release.yml`, run from another
  branch, would have passed. The README now has a script that also requires the
  release tag as source ref, the release commit's parent as source and signer
  digest, and a GitHub-hosted runner. It requires a full 40-character release
  commit SHA and that the tag points to that commit, following an annotated tag
  to its commit. It also checks that the release commit adds exactly
  `dist/index.js`, `dist/index.js.map` and `dist/index.js.LEGAL.txt` to its
  parent, so a `dist/package.json` or a changed `action.yml` fails, because the
  attestation covers only `dist/index.js`. It fails on a `gh` older than 2.102,
  which compared `--source-ref` case-insensitively. A new `release` job in the
  checks workflow takes that script from the README word for word and runs it
  against the latest release, so the README cannot drift from the release
  setup. It fails when the README holds no such script or more than one. The
  job is not a required check, and the release workflow skips it.
- The quickstart now verifies and merges from a `workflow_run` workflow, which
  runs as the default branch defines it. The previous `pull_request` workflow
  ran as the pull request's branch defined it, so someone who could push to a
  Dependabot branch could replace the step that runs this action with one that
  passes, and a pending auto-merge would then merge their change. The new
  workflow merges the verified commit directly rather than enabling auto-merge,
  and no longer approves the pull request with `GITHUB_TOKEN`. A new README
  section shows how to merge through a GitHub App instead, for repositories
  that require approval of the most recent push.
- ShellCheck, actionlint and zizmor are installed from hash-pinned lock files,
  and the install fails when a downloaded file does not match its hash. The
  versions are in `.github/tool-requirements.in`, compiled with `pip-compile` to
  `.github/tool-requirements.txt`. actionlint-py ships only a source package that
  is built on the runner, so the packages that build runs are locked and hashed
  in `.github/build-constraints.txt`, compiled from
  `.github/build-constraints.in`. `scripts/run_tool.sh` installs both into a
  venv at `.tools/` with `uv pip sync --require-hashes`, and `lint:shell`,
  `lint:workflows`, `lint:zizmor` and the Workflow Security job run through it.
  The previous `uvx --constraints` pinned versions only: uv ignores hashes in
  files passed to `uvx`, `uv tool install` and `uv run --with-requirements`, so
  a file with hashes would have been accepted unchecked. Dependabot's `pip`
  ecosystem still updates the tools, by recompiling the locks. The CI jobs that
  run these tools no longer use setup-uv's cache, because a cached build of
  actionlint-py would skip the check of its build dependencies.

### Changed

- The rules that `scripts/check_required_checks.sh` applies now live in
  `scripts/required_checks/`: `runs.jq` picks the workflow runs whose jobs
  count, `verdicts.jq` judges each required check, and `workflows.json` lists
  the workflow file behind each check from GitHub Actions. A new `scripts` Jest
  project tests every rule against those files, so the merge script's harness
  keeps only the script's wiring and merge flow, and drops from 65 cases to 40.
  A new harness case shows that the merge script waits on a pending check and
  merges once it passes; before, no case failed if pending read as failed. A
  missing or malformed `workflows.json` now reads as "cannot tell" with a
  message that names the table, and a check missing from the table names
  `workflows.json`.

## [0.4.0] - 2026-11-20

### Security

- The newest push to the pull request's head branch must have been made by
  Dependabot and must have ended at the head commit being verified, read from
  the repository's activity. Every other check reads a commit's own metadata,
  and a squash merge defeats all of them at once: GitHub makes Dependabot the
  author, signs the result as `web-flow`, and does so whatever commits the pull
  request held, so someone with push access could squash-merge a Dependabot
  pull request carrying their own change and force-push the signed result onto
  another Dependabot branch. The same check rejects a branch pointed at an
  older genuine Dependabot commit. It fails closed: an activity endpoint that
  is not there, or a branch with no recorded push, refuses rather than passes.
  The endpoint needs no permission beyond the `contents: read` the action
  already required, and exists on GitHub Enterprise Server 3.19 and later.
- A commit whose committer claims the login `web-flow` must also have that
  account's ID: 19864447 on GitHub.com, and on GitHub Enterprise Server the ID
  of the instance's own `web-flow` account, given in the new
  `expected-web-flow-id` input. A login alone is not evidence, because GitHub
  resolves it from the email addresses written into the commit.
- Which instance the action runs on is read from the runner's
  `GITHUB_SERVER_URL`, which workflows cannot change, rather than inferred from
  the value of `expected-id`. A GHES instance whose Dependabot account happens
  to hold GitHub.com's account ID is no longer mistaken for GitHub.com, which
  had made it reject its own genuine Dependabot pull requests.
- A commit counts as verified only when `verification.verified` is exactly
  `true`, not merely a value that looks true.

### Changed

- `pr-number` and `expected-id` must be whole numbers. Before, values such as
  `12abc`, `42.9` and `1e3` were read as `12`, `42` and `1`, so the action
  could check a different pull request than the workflow named.
- The checks live in one reusable workflow, `.github/workflows/checks.yml`,
  which both CI and the release workflow call. The job that builds the released
  bundle now runs only `npm ci --ignore-scripts` and `npm run build`, so no
  linter or test dependency runs in the job that produces the attested
  artifact. The bundle itself is unchanged: building `993497a` without the
  lint and test steps reproduces the published 0.3.0 bundle byte for byte.
- The versions of ShellCheck, actionlint and zizmor live in
  `.github/tool-requirements.txt`, which every command passes to
  `uvx --constraints`. Dependabot's `pip` ecosystem updates that file, so these
  tools no longer need a hand-edited version string. `gh-actions-lock` is
  pinned with `--pin v0.4.1` in the workflow, because it is not a Python or npm
  package and Dependabot has no ecosystem for `gh` extensions; it still needs a
  human to raise it.
- The workflow security job runs the zizmor CLI instead of
  `zizmorcore/zizmor-action`, so zizmor's version comes from the requirements
  file. `--format=github` reports the same annotations, and zizmor's non-zero
  exit still fails the job. Dropping the action also drops its transitive
  dependency on `github/codeql-action`, which it used for the SARIF upload this
  repository declines. The audit now covers `action.yml` as well as the
  workflows, through a new `lint:zizmor` script.
- The zizmor audit also runs weekly, and on request through
  `workflow_dispatch`. Several of its audits report on facts that live upstream
  rather than in this repository, such as an action's repository being
  archived, an advisory published against an action, or a tag that has moved
  off the commit it named; none of those change this repository, so no pull
  request brings them to light. The job now passes `GH_TOKEN`, because without
  a token zizmor runs offline and skips every online audit with only a warning.
  It also runs on every pull request rather than only those touching the
  workflows: it is a required status check on `main`, and a workflow skipped by
  a `paths` filter leaves its check pending rather than passing, which would
  block every pull request the filter did not match.
- A `live` job in the checks workflow runs the built action against this
  repository's own pull requests, through `scripts/verify_live_prs.sh`. The unit
  and acceptance suites mock the GitHub API, so they confirm the policy matches
  our model of GitHub rather than GitHub itself, and cannot catch a rule
  tightened until it rejects genuine Dependabot pull requests. Because it runs
  `dist/index.js`, it also covers input parsing and the step outputs. Its
  anchors are the newest merged Dependabot pull requests, chosen at run time:
  the new push check reads the repository's activity, which goes back a limited
  time, so a written-down list of pull requests would eventually fail the check
  for being old rather than for a regression. The selection asks only what a
  pull request is, never what the action makes of it, and finding too few fails
  rather than verifying nothing.
- The maintainer script `scripts/merge_dependabot_prs.sh` no longer carries a
  copy of the action's commit rules. It fast-forwards `main` onto Dependabot
  pull requests that have already been reviewed by hand, which is the check the
  copy stood in for, so it added nothing that was relied on while drifting from
  `src/policy.ts` twice. Its header and
  [CONTRIBUTING.md](.github/CONTRIBUTING.md) now say that reading the diff is
  the only authenticity check in the merge path: no workflow here runs this
  action on this repository's own pull requests. What the script still checks is
  mechanical: that the pull request is an open, same-repository Dependabot pull
  request targeting `main`, and that it approves and pushes the exact commit
  whose checks passed. `scripts/verify_merge_script.sh` covers those decisions
  with `gh` and `git` stubbed, and runs in CI.

### Removed

- `DEPENDABOT_ACTION_PLAN.md`. It described the design before 0.3.0 and still
  recommended a moving `@v1` tag, the `github-api-url` input and
  `require-same-repo: false`, all of which 0.3.0 removed. `README.md` documents
  the inputs, outputs and threat model, and `.github/CONTRIBUTING.md` the
  release process.
- `.github/release-drafter.yml`. No workflow used it, and its `v`-prefixed tag
  template contradicted the release workflow's tag patterns.
- The `version` field in `package.json`, which said `1.0.0` while the latest
  release was `0.3.0`. Nothing reads it: the action is distributed by git tag,
  not published to npm, so the field was a second source of truth that could
  only drift. The package is now marked `private`.

## [0.3.0] - 2026-11-16

### Security

- Every commit's committer must be `web-flow` or Dependabot, and its author
  must have Dependabot's account ID as well as its login. Before, someone with
  push access could add a commit to Dependabot's branch that named Dependabot as
  its author, sign it with their own key, and pass with the default inputs.
- The result applies only to the PR head commit the workflow ran for, and the
  new `head-sha` output names that commit. Before, a commit pushed while the
  workflow ran could be approved and merged without being checked.
- The action fails when the API lists fewer commits than the PR has, instead of
  passing after checking only some of them.

### Added

- Releases attest the build provenance of `dist/index.js`. Check it with
  `gh attestation verify index.js --repo Midnighter/verify-dependabot-pr`.
- The `head-sha` input, which defaults to the head commit of the triggering
  `pull_request` event, and the `head-sha` output, the verified commit.

### Removed

- The inputs `expected-login`, `require-verified-commits`, `require-same-repo`,
  `fail-on-missing-author-metadata`, `require-committer-login-match`,
  `allowed-committer-logins` and `github-api-url`. Their checks are always on,
  the login is always `dependabot[bot]`, and the API URL is always the runner's
  `GITHUB_API_URL`. A workflow that still passes one gets a warning from the
  runner, and the action ignores it.
- The major version tag `0`. Releases no longer create or move a major version
  tag, because a tag that moves can point consumers at new code without their
  workflow changing. Reference a release tag such as `0.3.0` or its commit SHA.

### Changed

- When the action stops on an error, `verified` is `false` and `reason` holds
  the error. Before, both were unset.
- The PR author must be of type `Bot`.
- Head and base repositories are compared by ID instead of by name.
- On GitHub.com, `expected-id` must be `49699333`.
- The bundled `dist/` is no longer committed to `main`; the release workflow
  builds it and tags a release commit that contains it. Reference the action by
  a release tag or SHA, not by `main`.

## [0.1.0] - 2026-06-05

### Added

- Initial release.
