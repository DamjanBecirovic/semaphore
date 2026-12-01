#!/usr/bin/env bash
# Project pre-flight check for selective test runs.
#
# Runs in the pipeline initialization job, after `spc compile` has written the
# compiled pipeline to $OUTPUT_FILE. When the workflow was started with the
# SEM_SELECTION parameter (see `sem-ai test run`), it rewrites that file so only
# the selected tests, and the blocks they depend on, run. Without the
# parameter it does nothing, so normal runs are unaffected.
#
# Any failure stops the pipeline: a selection that can't be applied must never
# fall back to a full run.
set -euo pipefail

if [ -z "${SEM_SELECTION:-}" ]; then
  echo "SEM_SELECTION is not set: running the full pipeline."
  exit 0
fi

# spc build with `selective apply`, from semaphoreci/spc at this commit:
SPC_COMMIT="83ae52734a68e563abf1e297729697ff4722afe0"
SPC_SHA256="b15db8635745d7ffe2bbf13afe477aefcc3b00b6a157d3ddb21ae3173293ed24"
BIN="$(dirname "$0")/bin/spc-selective"

echo "${SPC_SHA256}  ${BIN}" | sha256sum -c --quiet -
echo "Applying SEM_SELECTION with spc ${SPC_COMMIT:0:12} to ${OUTPUT_FILE}"

"$BIN" selective apply \
  --input "$OUTPUT_FILE" \
  --output "$OUTPUT_FILE" \
  --pipeline-file "$SEMAPHORE_YAML_FILE_PATH"
