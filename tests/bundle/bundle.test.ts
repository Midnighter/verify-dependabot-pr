import { execFileSync, spawnSync } from 'child_process';
import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';

const repoRoot = path.join(__dirname, '..', '..');

describe('the built action', () => {
  let dir: string;
  let bundle: string;

  beforeAll(() => {
    dir = fs.mkdtempSync(path.join(os.tmpdir(), 'bundle-'));
    bundle = path.join(dir, 'index.js');
    // The release build, written elsewhere so it leaves dist/ alone.
    execFileSync('npm', ['run', 'build', '--', `--outfile=${bundle}`], {
      cwd: repoRoot,
      stdio: 'pipe',
    });
  });

  afterAll(() => fs.rmSync(dir, { recursive: true, force: true }));

  // If the entry point is skipped, the action checks nothing and exits 0. With
  // the checks running, it fails on the missing pr-number before any network
  // call. A variable in the job's environment must not change that.
  it('runs its checks when JEST_WORKER_ID is set', () => {
    const outputs = path.join(dir, 'outputs');
    fs.writeFileSync(outputs, '');
    const result = spawnSync('node', [bundle], {
      env: { ...process.env, JEST_WORKER_ID: '1', GITHUB_OUTPUT: outputs },
      encoding: 'utf-8',
    });

    expect(result.status).toBe(1);
    expect(result.stdout).toContain('::error::pr-number is required');
    expect(fs.readFileSync(outputs, 'utf-8')).toMatch(/^verified<<(.+)\nfalse\n\1$/m);
  });
});
