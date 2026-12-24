# Contributing

Thank you for your interest in contributing to `verify-dependabot-pr`. The
sections below cover everything you need to go from idea to merged pull request.

## Filing issues

Before opening a new issue, please search the existing ones to avoid duplicates.

When reporting a bug, include:

- The action version (`uses: Midnighter/verify-dependabot-pr@<version>`).
- The full step output and any error messages (redact secrets).
- The relevant workflow snippet.
- The repository visibility (public / private) and whether it is on GitHub.com
  or GitHub Enterprise Server.

For feature requests, describe the use case you are trying to address and how
the proposed change would help.

## Submitting pull requests

1. Fork the repository and create a branch from `main`.
2. Make your changes (see development setup below).
3. Add or update tests to cover the new behaviour.
4. Run the full check suite (`npm run all`) and ensure it passes.
5. Update `CHANGELOG.md` under the `[Unreleased]` section.
6. Open a pull request against `main` with a clear description of what changed
   and why.

Small, focused PRs are much easier to review than large, wide-ranging ones.
If you are planning a significant change, please open an issue first to discuss
the approach.

## Development setup

Node.js 24 or later is required. The shell script, workflow and workflow
security linters (ShellCheck, actionlint and zizmor) are Python packages that
`scripts/run_tool.sh` installs with [uv](https://docs.astral.sh/uv/) into a venv
at `.tools/`, which git ignores, and runs from there. uv needs a Python on the
machine or downloads one.

Their versions live in `.github/tool-requirements.in`. Its compiled lock,
`.github/tool-requirements.txt`, pins every package with hashes, and
`.github/build-constraints.txt` does the same for the packages that build
actionlint-py. The script installs with `uv pip sync --require-hashes`, which
fails on a hash mismatch; `uvx` would install a file whatever its hashes say.
Dependabot's `pip` ecosystem normally bumps these tools: it reruns `pip-compile`
and updates the pins and hashes together. To bump one by hand, edit its pin in
`.github/tool-requirements.in` and recompile with the command in that file's
comment. Do not edit the `.txt` files. A `.tools/` venv that already has the
pinned versions skips the download, and with it the hash check, and a cached
actionlint-py build skips the check of its build dependencies. CI starts without
`.tools/` and with uv's cache turned off; to check everything locally, delete
`.tools/` and run with `UV_NO_CACHE=1`.

```bash
# Install dependencies (clean install — matches CI exactly).
npm ci
```

The project uses [esbuild](https://esbuild.github.io/) to bundle the TypeScript
source and all dependencies into a single file at `dist/index.js`. `dist/` is
not committed to `main`; the release workflow builds it (see
[Releasing](#releasing)).

## Running the full check suite

```bash
# Lint, check formatting, type-check, test, and build in one command.
npm run all
```

Individual steps:

```bash
npm run lint            # ESLint
npm run lint:shell      # ShellCheck on scripts/ and skill scripts
npm run lint:workflows  # actionlint (and ShellCheck on `run:` steps) on workflows
npm run lint:zizmor     # zizmor on the workflows and action.yml
npm run format:check    # Prettier (`npm run format` rewrites the files)
npm run typecheck       # TypeScript strict type checking (no emit)
npm run test            # Jest unit tests with coverage
npm run test:live       # the built action against this repo's real PRs
npm run test:merge-script # the merge script against a stubbed gh
npm run build           # esbuild bundle → dist/
```

CI also runs `npm audit --omit=dev`, which fails on vulnerabilities of any
severity in the runtime dependencies that the action bundles, and
`npm audit --audit-level=high`, which fails on high or critical vulnerabilities
in any dependency.

`npm run lint:zizmor` runs offline unless a GitHub token is in the environment,
and says so in a warning. Offline it skips the audits that query GitHub, such as
whether an action's repository has been archived or has an advisory against it.
Set `GH_TOKEN` to run those too, as the Workflow Security job does. That job
runs on every pull request, weekly on a schedule so the upstream facts are
rechecked even when nothing here changes, and on request through
**Actions → Workflow Security → Run workflow**.

It has no `paths` filter, deliberately. It is a required status check on `main`,
and a workflow skipped by a paths filter leaves its check pending rather than
passing, so a required check that can be skipped blocks every pull request the
filter does not match.

[Amp](https://ampcode.com/) agents run the same checks before every commit
through the project plugin `.amp/plugins/pre-commit-checks.ts`. When a workflow
changed, the plugin also runs zizmor and `gh actions-lock --verify`, so it needs
the `gh actions-lock` extension (see [GitHub Actions](#github-actions)).
`.agents/setup` runs `npm ci --ignore-scripts` in new Amp orbs, so the checks
find their tools.

## Testing

Tests live under `tests/` and use [Jest](https://jestjs.io/) with `ts-jest`.
Fixture data (mock API responses) is stored under `__fixtures__/`. The `unit`
project tests `verifyPolicy` and the API client directly; the `acceptance`
project drives the whole action through Gherkin scenarios in
`tests/acceptance/features/`; the `bundle` project builds the action and runs
the built file; and the `scripts` project tests the merge script's
[required-check rules](#reviewing-and-merging-dependabot-pull-requests), for
which it needs `jq` on your `PATH`.

```bash
npm test
```

Coverage is collected automatically. Aim to keep branch coverage high for any
new code paths, particularly around error handling and edge cases in API
responses.

The `unit` and `acceptance` projects mock the GitHub API, so they confirm the
policy matches our model of GitHub rather than GitHub itself.
`scripts/verify_live_prs.sh` closes that gap: it runs the built `dist/index.js`
against this repository's own pull requests and checks the verdict, so it also
covers input parsing and the step outputs. Merged Dependabot pull requests are
the anchors, because an open one moves whenever Dependabot rebases it.

```bash
npm run build
GH_TOKEN=$(gh auth token) npm run test:live
```

The `live` job in `.github/workflows/checks.yml` runs it on every push and pull
request. Add an anchor when a rule starts depending on something no fixture
models, such as the shape of a real commit message.

### Reviewing and merging Dependabot pull requests

`scripts/dependabot_prs.sh` fast-forwards `main` onto Dependabot pull requests
you have reviewed, so that Dependabot's own signed commits land unchanged. That
push goes through the admin bypass, which skips the ruleset's required status
checks, so the script is the gate for it: it pushes only the change you
reviewed, and only when those checks passed.

`merge` takes the commit you reviewed, not only the pull request number:

```bash
# Prints the diff and the merge command for that commit.
scripts/dependabot_prs.sh review 41
scripts/dependabot_prs.sh merge 41:<reviewed SHA> 42:<reviewed SHA>
```

Agents run it through the `merge-dependabot-pr` skill in `.agents/skills/`, which
shows you each diff, runs the script only with the arguments you confirm, and
explains every pull request the script skips.

The SHA is the full 40-character one. The head it approves and pushes must carry
the **same reviewed change**: it is the reviewed commit, or a replay of it that
meets all of these:

- it has one parent, and that parent is on `main`;
- its tree is the one that replaying the reviewed commit's change onto that
  parent gives, without conflicts (`git merge-tree`, which needs Git 2.40 or
  later);
- its commit message is the reviewed commit's;
- GitHub reports its signature as verified.

Anything else skips the pull request without approving or pushing it, and you
review it again. A rebase that Dependabot resolved
differently counts as a new change, for example when it regenerated a lockfile,
or when `main` changed a line next to one the pull request changes. Who signed a
replayed commit is not checked: it lands only with the content and message you
reviewed, but perhaps not under Dependabot's name. Comparing patch IDs or
changed lines instead would accept more rebases, but neither pins down where in
a file a line ends up.

It deliberately does not check that the commits came from Dependabot, and
nothing else here does either: no workflow in this repository runs this action
on this repository's own pull requests, because an action cannot gate the pull
requests that change it. **Reading the diff is the only authenticity check in
the merge path**, and the SHA you pass says which diff you read. CI
exercises the action against fixtures and against other pull requests of this
repository, never against the one you are merging.

The script once carried a copy of the action's rules in jq, and that copy twice
lost rules `src/policy.ts` had gained; keeping the two in step needs more
machinery than the convenience is worth. If this repository ever wants that
check in the merge path, the right answer is to use its own released action
rather than to re-implement it.

What else the script checks is mechanical, and holds whether or not a pull
request was reviewed: that it is an open, same-repository Dependabot pull
request targeting `main`, that every status check `main`'s rules require
succeeded on the commit, and that it approves and pushes that exact commit
rather than wherever the branch has moved to since. The push goes through the
admin bypass, so the ruleset's required status checks do not gate it. The script
does, through `scripts/check_required_checks.sh`, which reads the required
checks from `main`'s rules and the check runs of the commit itself. It accepts
only `success`, plus the `neutral` conclusion of code scanning's `CodeQL` check
when its title is "N configurations not found", which GitHub posts on most
Dependabot pull requests. It refuses cancelled,
skipped, missing and still-running checks, and checks from the wrong app. A check
from GitHub Actions counts only when it is a job of a pull request workflow run
for that commit, from the workflow file that
`scripts/required_checks/workflows.json` lists for it, and the run lists the
pull request being merged, with a base of `main` in this repository. Any
workflow whose token can write checks can post a check run under a required
check's name, and a `pull_request` run uses the workflow files of the merge
commit, so a branch whose `ci.yml` always succeeds could be the base of a pull
request from the Dependabot branch. A required check from Actions that
`workflows.json` does not list fails, so when you add a check to the ruleset,
add it there too unless a pattern already matches its name. A pull request into
`main` can still edit the workflow file itself and decide what its job reports,
which the script cannot see, so read the diff of the pull request, workflow
files included, before you run it. If GitHub does not answer one of the script's
requests, it stops at once instead of waiting for checks. It does not use `gh pr
checks`, which exits 0 when checks were cancelled or skipped, and whose
`--required` flag filters what a pull request reports instead of listing what
the rules require.

The rules that pick the workflow runs and judge each required check are the jq
programs in `scripts/required_checks/`, and Jest tests them on plain JSON in
`tests/scripts/required_checks.test.ts`, with the arguments the check script
passes. Test a new rule there: change one thing from the baseline where every
required check passed, and write the expected lines by hand from the rule, never
from the program's output.

`scripts/verify_merge_script.sh` covers the scripts' wiring and the merge flow,
running the merge script against crafted pull requests with `gh` stubbed and a
temporary bare repository as `origin`, so it needs no token and can push nothing
to GitHub. The stub answers the check script's requests with fixtures, so that
script runs unstubbed:

```bash
npm run test:merge-script
```

The `live` job also runs the check script against the heads of recently merged
Dependabot pull requests, which must read as passed. That is the only place its
requests meet GitHub's real responses. GitHub lists no pull request on the runs
of a merged one, so there it skips the check that a run belongs to a pull request
into `main`; only the Jest and stubbed cases cover that. A required check that
none of those pull requests ran, because it was added to the ruleset since, is
skipped with a note, so adding a required check does not fail the `live` job,
which is itself required. Any other verdict on any of them fails it, including
"no run reported from" a workflow file, which means the job binding is broken.

Add a case to the harness when you add a guard to the merge flow. The most
valuable ones are those where the script would push something other than the
change that was reviewed and checked.

## Code style

- **TypeScript strict mode** is enabled (`"strict": true` in `tsconfig.json`).
  All code must pass `tsc --noEmit` without errors.
- **ESLint** is configured via `eslint.config.mjs`. Run `npm run lint` before
  committing.
- **Prettier** formats all files, including the Gherkin `.feature` files, with
  the settings in `.prettierrc.json`. Run `npm run format` before committing.
- Use explicit types for function parameters and return values where the
  inference is not obvious.
- Prefer `const` over `let`; avoid `var`.
- Keep functions small and single-purpose.

## GitHub Actions

Workflow actions are referenced by version tag and locked to commit SHAs in
`.github/workflows/actions.lock`. After adding or changing a `uses:` line, run
[`gh actions-lock`](https://github.com/github/gh-actions-lock) (install it with
`gh extension install github/gh-actions-lock`) and commit the updated lockfile.
CI fails if the lockfile is out of date.

## Commit message format

Use the conventional commit style:

```
<type>(<scope>): <short summary>

<optional body>

<optional footer>
```

Common types: `feat`, `fix`, `docs`, `test`, `refactor`, `chore`, `ci`.

Examples:

```
feat(inputs): add require-committer-login-match input
fix(api): handle null committer login in paginated commits
docs: update README with GHES example
```

The short summary line should be in the imperative mood, lowercase, and under
72 characters.

## Releasing

First commit the release notes to `main`: move the entries under
`[Unreleased]` in `CHANGELOG.md` to a new `[<version>] - <date>` section, and
point the `uses: Midnighter/verify-dependabot-pr@<version>` examples in
`README.md` at the new version. Then push a version tag on that commit:

```bash
git tag 1.2.3
git push origin 1.2.3
```

The release workflow then runs the same checks CI runs, by calling
`.github/workflows/checks.yml`. Once they pass it checks that the tagged commit
is on `main`, builds `dist/`, attests the build provenance of `dist/index.js`,
commits `dist/` on top of the tagged commit, moves the tag to that commit, and
creates the GitHub Release. A tag on a commit that is not on `main` fails the
build. The release commit is reachable only through its tag, so `main` never
contains `dist/`. Afterwards, run `git fetch --tags --force` to update your
local tag.

The job that builds the bundle runs only `npm ci --ignore-scripts` and
`npm run build`. The linters and the test suite run in the `checks` job, which
produces no artifact, so a compromised development dependency cannot alter the
bundle that gets attested and released.

The verification script in the README depends on these properties of the
release: the attestation is signed by `.github/workflows/release.yml` itself,
not a reusable workflow, on a push of the tag `refs/tags/<version>`; the tag
points to the release commit; and the release commit is a single commit on top
of the tagged commit that adds exactly `dist/index.js`, `dist/index.js.map` and
`dist/index.js.LEGAL.txt`. Renaming the workflow, moving the attestation into a
reusable workflow, changing the tag shape, or changing the files the build
writes to `dist/` breaks it, so update the script in the same change. Releases
already published keep the file set they were built with, so a change to it
needs the script to accept both sets.

The `release` job in `.github/workflows/checks.yml` keeps the script honest. It
runs `scripts/verify_latest_release.sh`, which takes the script from `README.md`
word for word and runs it against the latest release, the one GitHub marks as
latest. That is the newest release that is not a draft or a pre-release, so
pre-releases such as `1.2.3-rc.1` are not checked. The script is the one
fenced block in the README that starts with `#!/usr/bin/env bash`; the job
fails when there is none or more than one, so keep it that way and do not add
another such block. Because it checks the release already published, a change
to the release setup that the script does not accept fails the job until the
next release exists, so make the script accept both the old and the new setup.
The job is not a required check: a release that fails verification would
otherwise block every pull request, the one that fixes the README included. It
still fails visibly on pull requests and on `main`. The release workflow skips
it, so it cannot stop the next release. To make it block merges, add
`checks / release` to the `main` ruleset's required checks; the `checks / `
pattern in `scripts/required_checks/workflows.json` already covers it.

There is no major version tag such as `1`, because a tag that moves can point
consumers at new code without their workflow changing. Consumers reference a
release tag or its commit SHA.

To try a release first, push a pre-release tag such as `1.2.3-rc.1`. The
workflow then marks the GitHub Release as a pre-release.
