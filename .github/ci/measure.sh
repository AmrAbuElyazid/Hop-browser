#!/bin/bash
# Keep the command's exit status and include failures in the job summary.
set -eu
label=$1
shift
SECONDS=0
status=0
"$@" || status=$?
echo "- $label took ${SECONDS}s (exit $status)" >> "${GITHUB_STEP_SUMMARY:?}"
exit "$status"
