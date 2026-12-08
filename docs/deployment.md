# Deployment Guide

This document is the complete reference for how Goat It Web Admin reaches preproduction and production.
It covers the CI workflows, the central deployment broker, the required token, failure handling, rollback and the retired SSH path.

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
7. [Retired SSH path and unused secrets](#7-retired-ssh-path-and-unused-secrets)

## 1. Overview

This repository builds and publishes the admin container image. The private `antoinezanardi/goat-it-infra`
repository owns the host runtime, Compose stacks, env files, deploy scripts and rollback procedure, and it is
the only repository that holds the VPS SSH keys.

Deployments now run through the central broker:

- `deploy-to-staging.yml` publishes the `develop` image and asks the broker to deploy it to preproduction.
- `deploy-to-production.yml` publishes the release and `latest` images and asks the broker to deploy the release tag to production.
- Both jobs dispatch `deploy-service.yml` in `goat-it-infra` with `service: web-admin`, wait for the broker run and mirror its result.
- The jobs keep `permissions: contents: read` and use only `INFRA_DEPLOY_TOKEN`. No workflow in this repository opens an SSH connection.

## 2. Deployment flows

### 2.1 Staging

| Step | What happens |
|---|---|
| Trigger | Push to `develop` |
| Images | `develop`, `linux/amd64` and `linux/arm64`, in the `Docker Image Staging` environment |
| Dispatch | `environment: preproduction`, `service: web-admin`, `tag: develop` |
| Gate | The `deploy-to-preproduction` job waits for the broker run and fails when it fails |

### 2.2 Production

| Step | What happens |
|---|---|
| Trigger | GitHub `release: created` event |
| Images | The release tag and `latest`, `linux/amd64` and `linux/arm64`, in the `Docker Image Production` environment |
| Dispatch | `environment: production`, `service: web-admin`, `tag: <release tag>` |
| Gate | The `deploy-to-production` job waits for the broker run and fails when it fails |

The release tag is the rollback reference. Do not use the mutable `develop` or `latest` tags as a rollback target.

## 3. Central deployment broker

`deploy-service.yml` in `antoinezanardi/goat-it-infra` is a `workflow_dispatch` workflow whose run-name is
`Deploy <service> to <environment> (<tag>) [<correlation_id>]`. It accepts four inputs: `environment`
(`preproduction` or `production`), `service` (`api`, `web-admin` or `web-game`), `tag` and `correlation_id`.

Both deploy jobs run `scripts/dispatch-service-deploy.sh` with five environment variables:

| Variable | Value |
|---|---|
| `GH_TOKEN` | `secrets.INFRA_DEPLOY_TOKEN` |
| `ENVIRONMENT` | `preproduction` or `production` |
| `SERVICE` | `web-admin` |
| `TAG` | `develop` for staging, `github.event.release.tag_name` for production |
| `CORRELATION_ID` | `<repository>-<run_id>-<run_attempt>` |

The script:

- fails before dispatching when `GH_TOKEN` or another required variable is empty;
- dispatches the broker with `gh workflow run ... --ref main`;
- lists the 30 most recent `workflow_dispatch` runs of the broker and selects the one whose `displayTitle`
  contains the correlation ID, retrying up to 36 times, 5 seconds apart (about three minutes);
- watches the run with `gh run watch --exit-status --interval 5`, so a failed broker run fails the application job.

Values reach the shell through `env:`; no `${{ … }}` expression appears inside a `run:` body.

The broker validates its inputs, checks out `main` of the infra repository, deploys exactly one service image
with the infra deploy script, waits for the service health check, records the deployed tag in the infra deploy
history and only then reports success. This repository runs no separate post-deploy probe; the broker's service
health check is the deployment gate.

## 4. Required configuration

`INFRA_DEPLOY_TOKEN` is a fine-grained personal access token with **Actions: read and write** on
`antoinezanardi/goat-it-infra`. Store it as a repository secret. The deploy jobs do not declare an environment, so
an environment-scoped copy would not be read.

The token is bound to the dispatch step only, never at workflow or job scope, so the checkout and Docker actions
in the same jobs cannot read it. It cannot reach the host: the broker runs in `goat-it-infra` and uses that
repository's credentials.

No Docker Hub or application secret changes are needed. `DOCKER_HUB_USERNAME` and `DOCKER_HUB_PASSWORD` remain
repository-level because the reusable Docker build's upload job does not declare an environment.

## 5. Failure handling

| Symptom | Meaning | Action |
|---|---|---|
| Job fails with `GH_TOKEN is empty` | `INFRA_DEPLOY_TOKEN` is missing or not visible | Create or update the **repository** secret `INFRA_DEPLOY_TOKEN` |
| Job fails with `gh (GitHub CLI) is required` | The runner image no longer ships `gh` | Restore `gh` on the runner before retrying |
| Job fails after about three minutes | The broker run was not found and the deployment outcome is unknown | Locate the run in `antoinezanardi/goat-it-infra` by correlation ID and inspect it before retrying or rolling back |
| Job fails with the broker run | The broker reported a failed deployment | Open the matching broker run in `goat-it-infra` and follow its runbook |
| Job stops at 20 minutes | The broker run or image pull exceeded the job timeout | Inspect the broker run before retrying |

A failed broker run does not automatically roll back. The previous container keeps running until the broker
recreates it; the rollback procedure is below.

## 6. Rollback

The broker records the deployed image tag in the infra deploy history, which is the reference for what is running
and for rollback.

To roll back:

1. Pick the previous release tag from the GitHub releases, the Docker Hub tags or the infra deploy history.
2. Dispatch `deploy-service.yml` in `goat-it-infra` with `environment: production`, `service: web-admin` and that
   tag, or follow the private `goat-it-infra` runbook.
3. Verify the environment's public URL (the staging one is `admin.staging.goat-it.fr`) and the infra deploy-history entry.

Do not create a release to roll back, and do not rerun `deploy-to-production.yml` with a mutable tag. The release
tag is immutable and is what the workflow records.

## 7. Retired SSH path and unused secrets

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
