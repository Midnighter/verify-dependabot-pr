import { run } from './main';

// The action's entry point. It always runs the checks, so nothing here may read
// the environment. Tests import run from ./main instead.
run();
