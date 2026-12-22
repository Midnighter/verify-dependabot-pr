#!/usr/bin/env bash
#
# Runs the release verification script from README.md against the latest
# release, so the README cannot drift from the release setup unnoticed.
#
# The README tells consumers how to check a release, and only a reader ever
# runs it. A change to the release workflow, the tag shape or the files the
# build writes to dist/ would leave it failing with every test green. This
# takes the script from the README word for word, so what passes here is what
# a consumer runs.
#
# The script is the one fenced code block in the README that starts with
# `#!/usr/bin/env bash`. Finding none or more than one fails, because a check
# that picked nothing would report success for the rest of the repository's
# life.
#
# The release is the one GitHub marks as latest, which is what a consumer
# pinning a stable version uses: the newest release that is neither a draft nor
# a pre-release. Pre-releases such as 1.2.3-rc.1 are not checked, as nobody
# pins them for production. Their release run still builds and attests them the
# same way, and the first stable release after a change is checked once it is
# published. With no stable release, this fails.
#
# The release commit is the commit the latest release's tag points to. The
# script's own tag check therefore only confirms the tag and the commit agree;
# the attestation, source and file checks are what this exercises.
#
# A failed run is repeated twice more, after a pause, because verification
# depends on GitHub's API and on Sigstore's trust root, which can fail for
# reasons that are not drift.
#
# Needs GH_TOKEN with read access to this repository, and gh 2.102 or later.
#
#   scripts/verify_latest_release.sh [README.md]
#
set -euo pipefail

REPO="Midnighter/verify-dependabot-pr"
README=${1:-README.md}
ATTEMPTS=3
PAUSE_SECONDS=20

if [[ ! -f "${README}" ]]; then
  echo "${README} does not exist." >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# Writes each fenced block that starts with the shebang to ${work}/script.<n>,
# exactly as it stands in the README. An opening fence may carry a language, a
# closing one does not, and both start the line.
awk -v dir="${work}" '
  /^```/ { inside = !inside; first = inside; capturing = 0; next }
  inside {
    if (first) {
      first = 0
      if ($0 == "#!/usr/bin/env bash") {
        capturing = 1
        file = dir "/script." ++count
      }
    }
    if (capturing) print > file
  }
' "${README}"

scripts=("${work}"/script.*)
if [[ ! -e "${scripts[0]}" ]]; then
  echo "No verification script found in ${README}: expected one fenced block starting with #!/usr/bin/env bash." >&2
  exit 2
fi
if ((${#scripts[@]} != 1)); then
  echo "Found ${#scripts[@]} blocks starting with #!/usr/bin/env bash in ${README}, expected exactly one." >&2
  exit 2
fi
script=${scripts[0]}
if ! grep -q 'gh attestation verify' "${script}"; then
  echo "The script found in ${README} does not run gh attestation verify." >&2
  exit 2
fi

tag=$(gh api "repos/${REPO}/releases/latest" --jq .tag_name)
sha=$(gh api "repos/${REPO}/commits/refs/tags/${tag}" --jq .sha)
echo "Latest release: ${tag} at ${sha}"

for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
  if bash "${script}" "${tag}" "${sha}"; then
    exit 0
  fi
  if ((attempt < ATTEMPTS)); then
    echo "Attempt ${attempt} of ${ATTEMPTS} failed; trying again in ${PAUSE_SECONDS} seconds." >&2
    sleep "${PAUSE_SECONDS}"
  fi
done

echo "The README's verification script fails for release ${tag}. Update it, or the release setup, so they agree." >&2
exit 1
