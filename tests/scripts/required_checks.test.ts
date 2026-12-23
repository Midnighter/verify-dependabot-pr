/**
 * Tests the rules in scripts/required_checks/ that decide whether a commit's
 * required status checks passed, by running the same jq programs on the same
 * table as scripts/check_required_checks.sh does, with the same arguments. The
 * script's own wiring is covered by scripts/verify_merge_script.sh.
 */
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const RULES_DIR = join(__dirname, '../../scripts/required_checks');
const EXPECTED = readFileSync(join(RULES_DIR, 'workflows.json'), 'utf8');

const SHA = 'a'.repeat(40);
const OTHER_SHA = 'b'.repeat(40);
const REPO = 'Midnighter/verify-dependabot-pr';
const REPO_URL = `https://api.github.com/repos/${REPO}`;
const ACTIONS = 15368;
const CODE_SCANNING = 57789;
const CI = '.github/workflows/ci.yml';
const ZIZMOR = '.github/workflows/zizmor.yml';
const DEPENDENCY_REVIEW = '.github/workflows/dependency-review.yml';

// The pages go in as `gh api --paginate` prints them, one JSON document each.
function jq(program: string, args: string[], pages: unknown[]): string[] {
  return execFileSync(
    'jq',
    ['--raw-output', '--slurp', ...args, '--from-file', join(RULES_DIR, program)],
    {
      input: pages.map((page) => JSON.stringify(page)).join('\n'),
      encoding: 'utf8',
      stdio: 'pipe',
    },
  )
    .split('\n')
    .filter((line) => line !== '');
}

interface PullRequest {
  number: number;
  base: { ref: string; repo: { url: string | null } };
}

interface WorkflowRun {
  id: number;
  path: string;
  event: string;
  head_sha: string;
  pull_requests: PullRequest[];
}

function pullRequest(number = 42, ref = 'main', url: string | null = REPO_URL) {
  return { number, base: { ref, repo: { url } } };
}

function workflowRun(id: number, path: string): WorkflowRun {
  return {
    id,
    path,
    event: 'pull_request',
    head_sha: SHA,
    pull_requests: [pullRequest()],
  };
}

// The commit's workflow runs, with the change given made to the CI run.
function workflowRuns(ciChange: Partial<WorkflowRun> = {}): WorkflowRun[] {
  return [
    { ...workflowRun(1001, CI), ...ciChange },
    workflowRun(1002, ZIZMOR),
    workflowRun(1003, DEPENDENCY_REVIEW),
  ];
}

const CI_LINE = `1001 ${CI}`;
const OTHER_LINES = [`1002 ${ZIZMOR}`, `1003 ${DEPENDENCY_REVIEW}`];
const ALL_LINES = [CI_LINE, ...OTHER_LINES];

function pickRuns({
  pages = [workflowRuns()],
  pr = '42',
  repo = REPO,
}: { pages?: WorkflowRun[][]; pr?: string; repo?: string } = {}): string[] {
  return jq(
    'runs.jq',
    [
      ...['--arg', 'sha', SHA],
      ...['--arg', 'pr', pr],
      ...['--arg', 'branch', 'main'],
      ...['--arg', 'repo', repo],
      ...['--argjson', 'expected', EXPECTED],
    ],
    pages.map((runs) => ({ workflow_runs: runs })),
  );
}

describe('runs.jq', () => {
  it('picks the run of each listed workflow for the pull request', () => {
    expect(pickRuns()).toEqual(ALL_LINES);
  });

  it('reads every page and lists a run once', () => {
    const [ci, zizmor, review] = workflowRuns();
    expect(
      pickRuns({
        pages: [[ci], [zizmor, review, ci]],
      }),
    ).toEqual(ALL_LINES);
  });

  it.each<[string, Partial<WorkflowRun>]>([
    ['of another commit', { head_sha: OTHER_SHA }],
    ['of another event', { event: 'push' }],
    ['of a workflow the table does not list', { path: '.github/workflows/other.yml' }],
    ['that lists no pull request', { pull_requests: [] }],
    [
      'of a pull request into another branch',
      { pull_requests: [pullRequest(42, 'evil')] },
    ],
    ['of another pull request into the branch', { pull_requests: [pullRequest(99)] }],
    [
      'of a pull request into another repository',
      {
        pull_requests: [
          pullRequest(42, 'main', 'https://api.github.com/repos/evil/fork'),
        ],
      },
    ],
    [
      'whose base repository only ends like this one',
      {
        pull_requests: [
          pullRequest(42, 'main', `https://api.github.com/repos/not${REPO}`),
        ],
      },
    ],
    [
      'whose pull request names no base repository',
      { pull_requests: [pullRequest(42, 'main', null)] },
    ],
    [
      'where no single pull request has both the number and the base branch',
      { pull_requests: [pullRequest(42, 'evil'), pullRequest(7)] },
    ],
  ])('ignores a run %s', (_, change) => {
    expect(pickRuns({ pages: [workflowRuns(change)] })).toEqual(OTHER_LINES);
  });

  it('picks a run that lists the pull request among several', () => {
    const runs = workflowRuns({
      pull_requests: [pullRequest(7, 'main', 'x'), pullRequest()],
    });
    expect(pickRuns({ pages: [runs] })).toEqual(ALL_LINES);
  });

  it('matches the repository name without regard to case', () => {
    const url = 'https://api.github.com/repos/MIDNIGHTER/verify-dependabot-pr';
    const runs = workflowRuns({ pull_requests: [pullRequest(42, 'main', url)] });
    expect(
      pickRuns({ pages: [runs], repo: 'Midnighter/Verify-Dependabot-PR' }),
    ).toEqual(ALL_LINES);
  });

  describe('for a merged pull request', () => {
    it('picks runs that list no pull request', () => {
      const runs = workflowRuns().map((run) => ({ ...run, pull_requests: [] }));
      expect(pickRuns({ pages: [runs], pr: 'merged' })).toEqual(ALL_LINES);
    });

    it.each<[string, Partial<WorkflowRun>]>([
      ['of another commit', { head_sha: OTHER_SHA }],
      ['of another event', { event: 'push' }],
      ['of a workflow the table does not list', { path: '.github/workflows/x.yml' }],
    ])('still ignores a run %s', (_, change) => {
      expect(pickRuns({ pages: [workflowRuns(change)], pr: 'merged' })).toEqual(
        OTHER_LINES,
      );
    });
  });
});

interface RequiredCheck {
  context: string;
  integration_id: number;
}

interface CheckRun {
  id: number;
  name: string;
  app: { id: number };
  status: string;
  conclusion: string | null;
  started_at: string | null;
  output?: { title: string | null };
}

interface Job {
  id: number;
  path: string;
}

// main's required checks.
const REQUIRED: RequiredCheck[] = [
  { context: 'zizmor', integration_id: ACTIONS },
  { context: 'dependency-review', integration_id: ACTIONS },
  { context: 'CodeQL', integration_id: CODE_SCANNING },
  { context: 'checks / ci (24)', integration_id: ACTIONS },
  { context: 'checks / ci (26)', integration_id: ACTIONS },
  { context: 'checks / live', integration_id: ACTIONS },
  { context: 'checks / lockfile', integration_id: ACTIONS },
];

function checkRun(id: number, name: string, change: Partial<CheckRun> = {}): CheckRun {
  return {
    id,
    name,
    app: { id: name === 'CodeQL' ? CODE_SCANNING : ACTIONS },
    status: 'completed',
    conclusion: 'success',
    started_at: '2026-12-17T10:00:00Z',
    ...change,
  };
}

// A succeeded run of every required check, numbered from 1 in their order.
const PASSED: CheckRun[] = REQUIRED.map(({ context }, i) => checkRun(i + 1, context));

// The same, except for the one check named.
function passedExcept(name: string, change: Partial<CheckRun>): CheckRun[] {
  return PASSED.map((run) => (run.name === name ? { ...run, ...change } : run));
}

// The jobs of the workflow runs that runs.jq picked. A job's ID is its check
// run's ID. CodeQL, ID 3, is no job. ID 100 is for a rerun of a CI job.
const JOBS: Job[] = [
  { id: 1, path: ZIZMOR },
  { id: 2, path: DEPENDENCY_REVIEW },
  { id: 4, path: CI },
  { id: 5, path: CI },
  { id: 6, path: CI },
  { id: 7, path: CI },
  { id: 100, path: CI },
];

function verdicts({
  pages = [PASSED],
  required = REQUIRED,
  jobs = JOBS,
  expected = EXPECTED,
}: {
  pages?: CheckRun[][];
  required?: RequiredCheck[];
  jobs?: Job[];
  expected?: string;
} = {}): string[] {
  return jq(
    'verdicts.jq',
    [
      ...['--argjson', 'required', JSON.stringify(required)],
      ...['--argjson', 'expected', expected],
      ...['--argjson', 'jobs', JSON.stringify(jobs)],
    ],
    pages.map((runs) => ({ check_runs: runs })),
  );
}

const ALL_PASS = [
  'pass\tzizmor\tsuccess',
  'pass\tdependency-review\tsuccess',
  'pass\tCodeQL\tsuccess',
  'pass\tchecks / ci (24)\tsuccess',
  'pass\tchecks / ci (26)\tsuccess',
  'pass\tchecks / live\tsuccess',
  'pass\tchecks / lockfile\tsuccess',
];

// Every line passes except those given, each in the place of its check's.
function allPassExcept(...lines: string[]): string[] {
  return ALL_PASS.map(
    (pass) => lines.find((line) => line.split('\t')[1] === pass.split('\t')[1]) ?? pass,
  );
}

describe('verdicts.jq', () => {
  it('passes every required check that succeeded', () => {
    expect(verdicts()).toEqual(ALL_PASS);
  });

  it('reads the check runs from every page', () => {
    expect(verdicts({ pages: [PASSED.slice(0, 3), PASSED.slice(3)] })).toEqual(
      ALL_PASS,
    );
  });

  describe('conclusions', () => {
    it.each([
      'failure',
      'cancelled',
      'skipped',
      'neutral',
      'timed_out',
      'action_required',
      'stale',
    ])('fails a required check that concluded %s', (conclusion) => {
      const runs = passedExcept('checks / ci (24)', { conclusion });
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept(`fail\tchecks / ci (24)\t${conclusion}`),
      );
    });

    it('gives each check that did not succeed its own line', () => {
      const runs = PASSED.map((run) =>
        run.name === 'zizmor'
          ? { ...run, conclusion: 'neutral' }
          : run.name === 'checks / live'
            ? { ...run, conclusion: 'cancelled' }
            : run,
      );
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('fail\tzizmor\tneutral', 'fail\tchecks / live\tcancelled'),
      );
    });
  });

  describe('checks that have not finished', () => {
    it('keeps a check that never reported pending', () => {
      const runs = PASSED.filter((run) => run.name !== 'zizmor');
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('pending\tzizmor\tno run reported'),
      );
    });

    it.each(['in_progress', 'queued'])('keeps a check that is %s pending', (status) => {
      const runs = passedExcept('zizmor', { status, conclusion: null });
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept(`pending\tzizmor\t${status}`),
      );
    });
  });

  describe('the app that must produce a check', () => {
    it('ignores a success of the same name from another app', () => {
      const runs = [
        ...passedExcept('CodeQL', { conclusion: 'failure' }),
        checkRun(200, 'CodeQL', { app: { id: 99 } }),
      ];
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('fail\tCodeQL\tfailure'),
      );
    });

    it('keeps a check pending when only another app reported it', () => {
      const runs = passedExcept('dependency-review', { app: { id: 99 } });
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('pending\tdependency-review\tno run reported'),
      );
    });
  });

  // Any workflow whose token has `checks: write` can post a check run as GitHub
  // Actions under a required check's name. It is no job of any workflow run.
  describe('checks from GitHub Actions', () => {
    const posted = checkRun(200, 'checks / ci (24)');

    it('ignores a posted success beside a failed job', () => {
      const runs = [
        ...passedExcept('checks / ci (24)', { conclusion: 'failure' }),
        posted,
      ];
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('fail\tchecks / ci (24)\tfailure'),
      );
    });

    it('keeps a check pending when only a posted run has its name', () => {
      const runs = [...PASSED.filter((run) => run.name !== 'checks / ci (24)'), posted];
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept(`pending\tchecks / ci (24)\tno run reported from ${CI}`),
      );
    });

    it('ignores a job of another workflow than the one listed for the check', () => {
      const jobs = JOBS.map((job) => (job.id === 1 ? { ...job, path: CI } : job));
      expect(verdicts({ jobs })).toEqual(
        allPassExcept(`pending\tzizmor\tno run reported from ${ZIZMOR}`),
      );
    });

    it('takes the workflow from the first row of the table that matches', () => {
      const expected = JSON.stringify([
        ['^checks / ', CI],
        ['^checks / live$', '.github/workflows/other.yml'],
      ]);
      const required = [{ context: 'checks / live', integration_id: ACTIONS }];
      expect(verdicts({ required, expected })).toEqual([
        'pass\tchecks / live\tsuccess',
      ]);
    });

    // What runs.jq leaves out, such as a run of another pull request, has no job.
    it('keeps the checks of a workflow run that was not picked pending', () => {
      const jobs = JOBS.filter((job) => job.path !== CI);
      expect(verdicts({ jobs })).toEqual(
        allPassExcept(
          `pending\tchecks / ci (24)\tno run reported from ${CI}`,
          `pending\tchecks / ci (26)\tno run reported from ${CI}`,
          `pending\tchecks / live\tno run reported from ${CI}`,
          `pending\tchecks / lockfile\tno run reported from ${CI}`,
        ),
      );
    });

    describe('that the table lists no workflow for', () => {
      const required = [...REQUIRED, { context: 'extra', integration_id: ACTIONS }];

      it('fails once it reports', () => {
        const runs = [...PASSED, checkRun(8, 'extra')];
        expect(verdicts({ pages: [runs], required })).toEqual([
          ...ALL_PASS,
          'fail\textra\tno workflow is listed for this check in scripts/required_checks/workflows.json',
        ]);
      });

      it('is pending until it reports', () => {
        expect(verdicts({ required })).toEqual([
          ...ALL_PASS,
          'pending\textra\tno run reported',
        ]);
      });
    });
  });

  // Each newer run comes before the one it replaces, so that neither the order
  // of the response nor the start times can stand in for the run ID.
  describe('a check that ran more than once', () => {
    it('lets a newer success replace a cancelled run', () => {
      const runs = [
        checkRun(100, 'checks / ci (24)'),
        ...passedExcept('checks / ci (24)', { conclusion: 'cancelled' }),
      ];
      expect(verdicts({ pages: [runs] })).toEqual(ALL_PASS);
    });

    it('fails when the newer run was cancelled', () => {
      const runs = [
        checkRun(100, 'checks / ci (24)', { conclusion: 'cancelled' }),
        ...PASSED,
      ];
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('fail\tchecks / ci (24)\tcancelled'),
      );
    });

    // A run that is queued has no start time yet.
    it('is pending while a rerun is queued behind a succeeded run', () => {
      const rerun = checkRun(100, 'checks / ci (24)', {
        status: 'queued',
        conclusion: null,
        started_at: null,
      });
      expect(verdicts({ pages: [[rerun, ...PASSED]] })).toEqual(
        allPassExcept('pending\tchecks / ci (24)\tqueued'),
      );
    });
  });

  describe('the neutral code scanning exception', () => {
    function codeql(title?: string, change: Partial<CheckRun> = {}): CheckRun[] {
      return passedExcept('CodeQL', {
        conclusion: 'neutral',
        output: title === undefined ? undefined : { title },
        ...change,
      });
    }

    it.each(['2 configurations not found', '1 configuration not found'])(
      'passes CodeQL titled "%s"',
      (title) => {
        expect(verdicts({ pages: [codeql(title)] })).toEqual(
          allPassExcept(`pass\tCodeQL\tneutral, ${title}`),
        );
      },
    );

    it.each([
      'New alerts found',
      'configurations not found',
      '2 configurations not found, 1 new alert',
      '1 new alert, 2 configurations not found',
      undefined,
    ])('fails CodeQL titled %j', (title) => {
      expect(verdicts({ pages: [codeql(title)] })).toEqual(
        allPassExcept('fail\tCodeQL\tneutral'),
      );
    });

    it('fails CodeQL with that title and another conclusion', () => {
      const runs = codeql('2 configurations not found', { conclusion: 'failure' });
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('fail\tCodeQL\tfailure'),
      );
    });

    it('does not extend to another check of the code scanning app', () => {
      const required = [{ context: 'Trivy', integration_id: CODE_SCANNING }];
      const run = checkRun(8, 'Trivy', {
        app: { id: CODE_SCANNING },
        conclusion: 'neutral',
        output: { title: '2 configurations not found' },
      });
      expect(verdicts({ pages: [[run]], required })).toEqual(['fail\tTrivy\tneutral']);
    });

    it('does not extend to CodeQL that the rules expect from another app', () => {
      const required = [{ context: 'CodeQL', integration_id: 99 }];
      const runs = codeql('2 configurations not found', { app: { id: 99 } });
      expect(verdicts({ pages: [runs], required })).toEqual(['fail\tCodeQL\tneutral']);
    });

    it('ignores such a result from another app than the rules name', () => {
      const runs = codeql('2 configurations not found', { app: { id: 99 } });
      expect(verdicts({ pages: [runs] })).toEqual(
        allPassExcept('pending\tCodeQL\tno run reported'),
      );
    });
  });
});
