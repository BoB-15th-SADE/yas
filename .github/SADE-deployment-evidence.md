# YAS payment deployment evidence

The YAS CI workflow publishes `ghcr.io/bob-15th-sade/yas-payment` after CI and CodeScan succeed. Release uses the JAR from `yas-payment-release-<attempt>` and records the pinned image, source commit, build ID, and JAR hash in `yas-payment-image-<attempt>/payment-release.json`.

## Production deployment

1. Configure the `prod` GitHub Environment with required reviewers and restrict it to `feat/ci`. Register a YAS runner on PC3 with Python 3.12, `jq`, access to Docker Compose, and pull access to the payment image.
2. In YAS **Settings → Secrets and variables → Actions → Variables**, set `SADE_PAYMENT_DEPLOY_RUNNER` to the PC3 runner label. Set `SADE_PAYMENT_PRODUCTION_CD=true` when production deployment should be offered after Release. Release needs write access to the existing `yas-payment` GHCR package.
3. Review the `PAYMENT` image reference from the Release receipt in `sade-poc-lab`'s `images.lock` and merge it to `main`. On PC3, prepare the clean operations checkout at that revision and render its PC3 Compose files using the operations repository's runbook. The generated configuration must expose Actuator mappings to the container's loopback collector and prevent external access to that endpoint.
4. Approve the `prod` job. It checks the approved lock and resolved Compose image, compares the image's `/app.jar` to the CI JAR before replacement, and updates only `payment` through the operations Compose wrapper. After readiness, the same workflow captures the running container and rescans the commit in SADE.

## Capture configuration

Configure these as `prod` environment variables where needed:

| Variable | Value |
| --- | --- |
| `SADE_PAYMENT_OPS_DIR` | Operations checkout on PC3, defaulting to `~/sade-poc-lab`. |
| `SADE_PAYMENT_CONTAINER` | Required for capture-only runs. The production deployment job locates the container through Compose. |
| `SADE_PAYMENT_MAPPINGS_PORT`, `SADE_PAYMENT_MAPPINGS_PATH` | Optional loopback endpoint overrides. The production job reads the port from Compose. The capture-only default is `8081`, and the default path is `/payment/actuator/mappings`. |
| `SADE_PAYMENT_TARGET_HOST`, `SADE_PAYMENT_TARGET_PORT`, `SADE_PAYMENT_NAMESPACE`, `SADE_PAYMENT_PROFILE` | Optional metadata. Host and port describe the address the gateway forwards to. |
| `SADE_PAYMENT_GATEWAY_EXPORT` | Optional path on the runner to a JSON export of observed gateway routes. Supply `image_digest`, `config_revision`, `observed_at` (ISO 8601 with an offset) and `gateway_routes` (an array of `{host, method, path}`). The export must describe the deployed image, applied configuration, and a time after the container started. |

`SADE_URL`, `SADE_SOURCE_ID` and optional `SADE_CA_CERT` configure the rescan runner as in YAS CI. The running SADE worker must support the deployment report metadata and CI build comparison.

For capture only, run `sade-deploy-evidence.yaml` from the deployed YAS commit with the successful CI run ID, environment, deployment version, and applied configuration revision. GitHub requires the workflow on the default branch to enable manual dispatch.
