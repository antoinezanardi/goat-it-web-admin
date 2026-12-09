#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# dispatch-service-deploy.sh
#
# Dispatches the central service deploy workflow in the infra repository and
# waits for its run.
#
# Usage: scripts/dispatch-service-deploy.sh
#
# Environment:
#   GH_TOKEN         Token with Actions read/write on the infra repository (required).
#   ENVIRONMENT      Target environment: preproduction or production (required).
#   SERVICE          Service to deploy: api, web-admin or web-game (required).
#   TAG              Image tag to deploy (required).
#   CORRELATION_ID   Correlation ID used to find the dispatched run (required).
#
# Outputs:
#   broker_run_id    Database ID of the dispatched broker run.
#   broker_run_url   URL of the dispatched broker run.
#
# Exit codes: 1 when a command is missing, a variable is missing, the run is
#             not found or the run fails.
# -----------------------------------------------------------------------------

set -euo pipefail
IFS=$'\n\t'

readonly MAX_ATTEMPTS=36
readonly RETRY_DELAY_SECONDS=5
readonly INFRA_REPOSITORY="antoinezanardi/goat-it-infra"
readonly INFRA_WORKFLOW="deploy-service.yml"

command -v gh >/dev/null 2>&1 || {
  echo "::error::gh (GitHub CLI) is required to dispatch the infra service deploy." >&2
  exit 1
}

if [[ -z "${GH_TOKEN:-}" ]]; then
  echo "::error::GH_TOKEN is empty. Check the GOAT_IT_SHEPHERD_APP_ID and GOAT_IT_SHEPHERD_PRIVATE_KEY secrets, and install the goat-it-shepherd App on ${INFRA_REPOSITORY} with Actions write access." >&2
  exit 1
fi

for variable in ENVIRONMENT SERVICE TAG CORRELATION_ID; do
  if [[ -z "${!variable:-}" ]]; then
    echo "::error::${variable} is required to dispatch the infra service deploy." >&2
    exit 1
  fi
done

gh workflow run "${INFRA_WORKFLOW}" \
  --repo "${INFRA_REPOSITORY}" \
  --ref main \
  -f environment="${ENVIRONMENT}" \
  -f service="${SERVICE}" \
  -f tag="${TAG}" \
  -f correlation_id="${CORRELATION_ID}"

run_id=""
for attempt in $(seq 1 "${MAX_ATTEMPTS}"); do
  if ! run_id="$(gh run list \
    --repo "${INFRA_REPOSITORY}" \
    --workflow "${INFRA_WORKFLOW}" \
    --event workflow_dispatch \
    --limit 30 \
    --json databaseId,displayTitle \
    --jq ".[] | select(.displayTitle | contains(\"${CORRELATION_ID}\")) | .databaseId" 2>/dev/null)"; then
    run_id=""
    echo "::warning::Broker run lookup failed (attempt ${attempt}/${MAX_ATTEMPTS}); retrying." >&2
  fi

  if [[ -n "${run_id}" ]]; then
    break
  fi

  if (( attempt < MAX_ATTEMPTS )); then
    echo "Waiting for the infra broker run to appear (attempt ${attempt}/${MAX_ATTEMPTS})..."
    sleep "${RETRY_DELAY_SECONDS}"
  fi
done

if [[ -z "${run_id}" ]]; then
  echo "::error::Could not find the infra broker run for correlation ID ${CORRELATION_ID}." >&2
  exit 1
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "broker_run_id=${run_id}"
    echo "broker_run_url=${GITHUB_SERVER_URL:-https://github.com}/${INFRA_REPOSITORY}/actions/runs/${run_id}"
  } >> "${GITHUB_OUTPUT}"
fi

gh run watch "${run_id}" --repo "${INFRA_REPOSITORY}" --exit-status --interval "${RETRY_DELAY_SECONDS}"
