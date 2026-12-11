#!/usr/bin/env bash
#
# Runs one of the Python-packaged checks (shellcheck, actionlint or zizmor) from
# a venv that holds exactly the versions in .github/tool-requirements.txt, and
# only after uv has checked every package against the hashes in that file.
#
# This exists because `uvx` ignores hashes. It accepts a requirements file as
# `--constraints` or `--with-requirements` and installs the package whatever
# the hashes say, as `uv tool install` and `uv run --with-requirements` also do.
# Only `uv pip sync` into a venv enforces them, so the tools go through one.
# actionlint-py ships only a source package that uv builds on the machine, so
# `--build-constraints` pins and hashes the packages that build runs too, from
# .github/build-constraints.txt.
#
# The venv lives in .tools/ at the repository root, whatever the current
# directory is, and is reused between calls. A venv that already has the pinned
# versions installed skips the download, and with it the hash check, until a
# lock file changes. uv's cache can skip part of it too: a cached actionlint-py
# wheel built on an earlier run means its build dependencies are not installed,
# so not checked. CI starts without .tools/ and with uv's cache turned off, so
# it always checks everything. Locally, delete .tools/ and run with
# UV_NO_CACHE=1 to do the same.
#
# The venv's bin/ goes first on PATH, because actionlint runs ShellCheck on the
# `run:` steps of a workflow only when it finds `shellcheck` there.
#
#   scripts/run_tool.sh shellcheck scripts/*.sh
#   scripts/run_tool.sh actionlint
#   scripts/run_tool.sh zizmor .github/workflows action.yml
#
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "usage: ${0} <tool> [args...]" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly REPO_ROOT="${SCRIPT_DIR%/*}"
readonly VENV="${REPO_ROOT}/.tools"

uv venv --quiet --allow-existing "${VENV}"
uv pip sync --quiet --require-hashes \
  --python "${VENV}/bin/python" \
  --build-constraints "${REPO_ROOT}/.github/build-constraints.txt" \
  "${REPO_ROOT}/.github/tool-requirements.txt"

PATH="${VENV}/bin:${PATH}"
export PATH
exec "${VENV}/bin/${1}" "${@:2}"
