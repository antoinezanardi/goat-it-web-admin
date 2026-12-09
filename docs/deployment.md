# Deployment Guide

This document is the complete reference for how Goat It Web Admin reaches preproduction and production.
It covers the CI workflows, the central deployment broker, the required tokens, deployment visibility, failure
handling, rollback and the retired SSH path.

---

## Table of contents

1. [Overview](#1-overview)
2. [Deployment flows](#2-deployment-flows)
   - [Staging](#21-staging)
   - [Production](#22-production)
3. [Central deployment broker](#3-central-deployment-broker)
4. [Required configuration](#4-required-configuration)
5. [Failure handling](#5-failure-handling)
6. [Rollback](#6-rollback)
7. [Deployment visibility](#7-deployment-visibility)
8. [Retired SSH path and unused secrets](#8-retired-ssh-path-and-unused-secrets)

## 1. Overview

This repository builds and publishes the admin container image. The private `antoinezanardi/goat-it-infra`
repository owns the host runtime, Compose stacks, env files, deploy scripts and rollback procedure, and it is
the only repository that holds the VPS SSH keys.

Deployments now run through the central broker:

- `deploy-to-staging.yml` publishes the `develop` image and asks the broker to deploy it to preproduction.
- `deploy-to-production.yml` publishes the release and `latest` images and asks the broker to deploy the release tag to production.
- Both jobs dispatch `deploy-service.yml` in `goat-it-infra` with `service: web-admin`, wait for the broker run and mirror its result.
- Both jobs keep `permissions: contents: read` and mint a short-lived `goat-it-shepherd` token scoped to `antoinezanardi/goat-it-infra` with **Actions: write** to dispatch the broker and download its summary. No workflow in this repository opens an SSH connection.
- Both jobs also mint a second, short-lived `goat-it-shepherd` token to record the deployment on GitHub and, in production, comment on the release pull request and open an incident issue. That reporting is best effort and never changes the deployment outcome.

## 2. Deployment flows

### 2.1 Staging

| Step | What happens |
|---|---|
| Trigger | Push to `develop` |
| Images | `develop`, `linux/amd64` and `linux/arm64`, in the `Docker Image Staging` environment |
| Dispatch | `environment: preproduction`, `service: web-admin`, `tag: develop` |
| Gate | The `deploy-to-preproduction` job waits for the broker run and fails when it fails |
| Visibility | The `Live Staging` record closes from the built commit SHA, silent outside GitHub Deployments |

### 2.2 Production

| Step | What happens |
|---|---|
| Trigger | GitHub `release: created` event |
| Images | The release tag and `latest`, `linux/amd64` and `linux/arm64`, in the `Docker Image Production` environment |
| Dispatch | `environment: production`, `service: web-admin`, `tag: <release tag>` |
| Gate | The `deploy-to-production` job waits for the broker run and fails when it fails |
| Visibility | The deployment record closes as `Live Production`, plus one release PR comment and one incident issue on failure |

The release tag is the rollback reference. Do not use the mutable `develop` or `latest` tags as a rollback target.

The `Docker Image Production` environment URL points at the Docker Hub page of the release tag, computed from
`vars.DOCKER_REGISTRY_IMAGE` and `github.event.release.tag_name`
(`https://hub.docker.com/repository/docker/<registry-image>/tags/<release-tag>/`). It no longer points at the static
`DOCKER_HUB_PRODUCTION_IMAGE_URL`, which targets `latest`. `Docker Image Staging` keeps
`DOCKER_HUB_STAGING_IMAGE_URL`.

## 3. Central deployment broker

`deploy-service.yml` in `antoinezanardi/goat-it-infra` is a `workflow_dispatch` workflow whose run-name is
`Deploy <service> to <environment> (<tag>) [<correlation_id>]`. It accepts four inputs: `environment`
(`preproduction` or `production`), `service` (`api`, `web-admin` or `web-game`), `tag` and `correlation_id`.

Both deploy jobs run `scripts/dispatch-service-deploy.sh` with five environment variables:

| Variable | Value |
|---|---|
| `GH_TOKEN` | `steps.shepherd.outputs.token` |
| `ENVIRONMENT` | `preproduction` or `production` |
| `SERVICE` | `web-admin` |
| `TAG` | `develop` for staging, `github.event.release.tag_name` for production |
| `CORRELATION_ID` | `<repository>-<run_id>-<run_attempt>` |

The script:

- fails before dispatching when `GH_TOKEN` or another required variable is empty;
- dispatches the broker with `gh workflow run ... --ref main`;
- lists the 30 most recent `workflow_dispatch` runs of the broker and selects the one whose `displayTitle`
  contains the correlation ID, retrying up to 36 times, 5 seconds apart (about three minutes);
- writes the selected run as the `broker_run_id` and `broker_run_url` step outputs;
- watches the run with `gh run watch --exit-status --interval 5`, so a failed broker run fails the application job.

Values reach the shell through `env:`; no `${{ … }}` expression appears inside a `run:` body.

The broker validates its inputs, checks out `main` of the infra repository, deploys exactly one service image
with the infra deploy script, waits for the service health check, records the deployed tag in the infra deploy
history and only then reports success. The broker also publishes a `deploy-summary` artifact
(`deploy-summary.json`) on every run. This repository runs no separate post-deploy probe; the broker's service
health check is the deployment gate and the source of the recorded health result.

## 4. Required configuration

`GOAT_IT_SHEPHERD_APP_ID` and `GOAT_IT_SHEPHERD_PRIVATE_KEY` are the `goat-it-shepherd` GitHub App credentials,
stored as repository secrets. Both deploy workflows mint a one-hour installation token from them, scoped to
`antoinezanardi/goat-it-infra` with **Actions: write**. That token dispatches the broker, watches its run and
downloads its `deploy-summary` artifact, so the App must be installed on `goat-it-infra`.

Both deploy workflows also mint a second one-hour installation token, scoped to `goat-it-web-admin`. The staging
workflow requests only `contents: read` and `deployments: write`, because preproduction returns before any pull
request or issue operation. The production workflow also requests `pull-requests: write` and `issues: write` for the
release comment and the incident. That token is used only for deployment visibility, so the App must also be
installed on this repository.

Both secrets are repository-level. The deploy jobs declare no Actions environment, so an environment-scoped copy
would not be read. The broker token is bound to the dispatch and summary steps, while the visibility token is bound
to the reporting steps only and minted with `continue-on-error: true`; both are revoked at job end.

The release flow uses two credentials: the `develop` → `main` release pull request is created and updated by
`upsert-pr-release.yml` with the workflow `GITHUB_TOKEN`; the Shepherd App token tags and publishes the GitHub
release, opens the release-commit pull request into `develop` from `prepare-release`, and opens the `main` →
`develop` sync pull request from `release-creation`, merged with a merge commit so the release tag stays
reachable from `develop`. `main` only tags and publishes the release; the version and changelog commit is
prepared on `develop` by `prepare-release`. Before publishing, the release job recomputes the version with a dry
run and fails if the committed `package.json` version or `CHANGELOG.md` section does not match; rerun
`prepare-release` and merge the release commit in that case.

No Docker Hub or application secret changes are needed. `DOCKER_HUB_USERNAME` and `DOCKER_HUB_PASSWORD` remain
repository-level because the reusable Docker build's upload job does not declare an environment.

## 5. Failure handling

| Symptom | Meaning | Action |
|---|---|---|
| Job fails with `GH_TOKEN is empty` | The `goat-it-infra` Shepherd token was not minted | Check `GOAT_IT_SHEPHERD_APP_ID` / `GOAT_IT_SHEPHERD_PRIVATE_KEY` and that the App is installed on `goat-it-infra` with **Actions: write** |
| Job fails with `gh (GitHub CLI) is required` | The runner image no longer ships `gh` | Restore `gh` on the runner before retrying |
| Job fails after about three minutes | The broker run was not found and the deployment outcome is unknown | Locate the run in `antoinezanardi/goat-it-infra` by correlation ID and inspect it before retrying or rolling back |
| Job fails with the broker run | The broker reported a failed deployment | Open the matching broker run in `goat-it-infra` and follow its runbook |
| Job stops at 30 minutes | The broker run, its 600-second deploy-lock wait or the image pull exceeded the job timeout | Inspect the broker run before retrying |
| A `::warning::` mentions the deployment record, the summary or the release comment | Deployment visibility failed; the deploy outcome is unchanged | Inspect the warning; the broker run and the infra deploy history remain the source of truth |

A failed broker run does not automatically roll back. The previous container keeps running until the broker
recreates it; the rollback procedure is below.

## 6. Rollback

The broker records the deployed image tag in the infra deploy history, which is the reference for what is running
and for rollback.

**Production** rolls back to an immutable release tag:

1. Pick the previous release tag from the GitHub releases, the Docker Hub tags or the infra deploy history.
2. Dispatch `deploy-service.yml` in `goat-it-infra` with `environment: production`, `service: web-admin` and that
   tag, or follow the private `goat-it-infra` runbook.
3. Verify `https://admin.goat-it.fr` and the infra deploy-history entry.

Do not create a release to roll back, and do not rerun `deploy-to-production.yml` with a mutable tag. The release
tag is immutable and is what the workflow records.

**Preproduction** has no immutable tag to return to: `develop` is mutable, so a preproduction rollback is a
forward fix. Merge or revert on `develop`, let the staging workflow rebuild the image, and let the same workflow
deploy it again. To dispatch an emergency preproduction deploy by hand, use `environment: preproduction`,
`service: web-admin` and `tag: develop` — never `environment: production` for a staging URL. Verify
`https://admin.staging.goat-it.fr` and the infra deploy-history entry.

## 7. Deployment visibility

Both deploy workflows mirror the broker outcome into GitHub Deployment records. Visibility is **best effort**:
every reporting step runs with `continue-on-error: true`, the job outcome is decided by the broker run alone, and a
failed visibility call only adds a `::warning::` annotation.

- **Environment names.** `Live Staging` (preproduction) and `Live Production` (production) are GitHub Deployment
  record environments with no protection rules. They are distinct from the `Docker Image Staging` /
  `Docker Image Production` Actions environments used by the image build, and no job declares them.
- **Environment URL.** The deployment record links the public site: `https://admin.staging.goat-it.fr` for
  preproduction and `https://admin.goat-it.fr` for production. This repository has no `*_SITE_URL` variables
  because no health probe reads one, so the workflows use the literal URLs documented here; add repository
  variables only if a host move makes the literals stale.
- **Summary download.** The job downloads the broker's `deploy-summary` artifact with the `goat-it-infra` Shepherd token after
  the broker step, including when it fails, and passes it to the finish step. A download failure is a
  `::warning::`, never a failed step. The finish step validates the file with `jq -e .`; an invalid file is a
  warning and is ignored. When the artifact is missing or invalid, the result falls back to the broker step
  outcome, while the deployed tag, digest, health and audit line stay `unknown`. This repository has no separate
  health step, so the broker step outcome is also the health result.
- **Deployment records.** The start step creates the deployment, then `queued` and `in_progress` statuses. The
  record `ref` is `github.sha` (the built commit) on preproduction and the release tag on production; the tag and
  description stay `web-admin develop` or `web-admin v<tag>`. Production records set `production_environment: true`,
  preproduction records `false`. The finish step creates the final `success` or `failure` status with the digest
  and health from the summary, and the deployment `log_url` moves from the application run URL to the broker run
  URL.
- **Deployment ID handoff.** The start step exposes the record ID as the `deployment_id` action output, and the
  finish step receives it through its `deployment-id` input. The ID is also appended to `GITHUB_ENV` as
  `SHEPHERD_DEPLOYMENT_ID` as a fallback. When both are empty, the finish step recovers the start record by listing
  the deployments of the target environment and matching the `correlation_id` payload without a `recovered_from`,
  so the original start record receives the final status instead of a duplicate. When no record matches, it warns
  and creates one. A failed `GITHUB_ENV` append therefore no longer leaves the start record `in_progress`.
- **Release comment (production).** The finish step finds the merged pull request titled exactly `Release v<tag>` on
  `main` and creates or updates the single comment carrying the `<!-- goat-it-shepherd:deployment -->` marker with
  the requested and deployed tag, digest, health, migrations, result, broker run link, last audit line and incident
  link. When no release pull request is found, it logs a warning and skips the comment.
- **Compact rollback status.** A rollback keeps the attempted deployment status short: `failure`, with the
  rollback result and recovered tag (`web-admin <tag>: failure, rollback=success -> <recovered tag>`). The failed
  ref and failed digest live in the release comment and the incident, not in the 140-character status. The
  recovered tag gets its own `success` record carrying the recovered digest and the broker run URL.
- **Production incident.** On a production failure, the finish step opens or updates the single open issue whose
  body carries the `<!-- goat-it-shepherd:incident service=web-admin environment=production -->` marker, titled
  `Production deploy incident — web-admin`, with the failed and recovered tag and digest, health, broker run,
  audit line, release pull request link and timestamp. The `incident` label is applied only when the issue is
  created, and only if the label exists; an existing incident is updated without changing its labels. It never
  creates or labels issues beyond that and never closes an incident: close it manually once the incident is
  resolved.
- **Step summary.** The finish step appends a `Deploy summary` field/value table to the Summary tab of the
  application run, for staging and production alike, after the production comment and incident. It lists the
  environment, service, requested and deployed tag, effective digest (the failed digest on a rollback), health,
  migrations, result, rollback and failed/recovered digest rows, broker run, last audit line, the repository
  Deployments page and, on production, the release pull request and incident links when they exist. It is
  informational and best effort: an empty `GITHUB_STEP_SUMMARY` is a no-op and a write failure only logs a warning.
  Failed reporting steps stay visible as `::warning::` annotations because every visibility step is
  `continue-on-error: true`.
- **Staging is silent.** Preproduction deploys never comment on a pull request and never open an incident.

## 8. Retired SSH path and unused secrets

The former path ran `.github/actions/deploy` from the deploy jobs, which connected to the VPS over SSH and executed
a remote update script. It is retired:

- no workflow references `.github/actions/deploy` any more;
- the action stays in the tree, unused, as the rollback reference for the previous path;
- no workflow in this repository references a VPS SSH secret.

After this change merges, the following repository secrets no longer feed any workflow and can be deleted:

- `PREPRODUCTION_SERVER_SSH_PRIVATE_KEY`
- `PREPRODUCTION_SERVER_SSH_USER`
- `PREPRODUCTION_SERVER_SSH_ADDRESS`
- `PREPRODUCTION_UPDATE_SCRIPT_FULL_PATH`
- `PRODUCTION_SERVER_SSH_PRIVATE_KEY`
- `PRODUCTION_SERVER_SSH_USER`
- `PRODUCTION_SERVER_SSH_ADDRESS`
- `PRODUCTION_UPDATE_SCRIPT_FULL_PATH`

Only `goat-it-infra` keeps the VPS SSH keys. This repository never used `*_SERVER_KNOWN_HOSTS` secrets.

The retired broker personal access token can be deleted once preproduction and production have both deployed green
with the `goat-it-shepherd` token.
