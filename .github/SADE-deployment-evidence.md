# YAS CI and deployment evidence

## Build and reuse CI evidence

YAS CI fingerprints every executable Spring Boot reactor module from the Git tree objects for its source, local dependencies, and shared Maven and build files. A cold or expired cache builds the affected modules. A push that changes only `cart/` builds cart evidence once the other modules have reusable evidence.

Each module uploads its own `sade-module-<fingerprint>` artifact. The commit's `sade-code-evidence-index` lists the input paths and fingerprint for each module. SADE can reuse prior evidence after verifying the same build inputs and retains the original build commit and JAR digest.

Both `feat/ci` and the `sade-poc` Java image workflow package the JAR in the shared build workflow. Image publication checks the archived JAR against its CI receipt and compares the image's launch JAR with those same bytes before pushing. The image manifest records both the image digest and the JAR SHA-256. The `feat/ci` payment release also writes `yas-payment-image-<attempt>/payment-release.json`.

Set the YAS Actions variable `SADE_CI_TOOL_REF` to a pinned SADE tooling commit. The build and capture jobs use the SADE `code-evidence` and `deploy-evidence` composite actions from that revision. Maven and the packaged JAR supply the build metadata, and `SADE_JAVA_VERSION` can override the JDK selected from the POM.

## Production deployment

1. Configure the `prod` GitHub Environment with required reviewers and restrict it to `feat/ci`. Register a YAS runner on PC3 with Python 3.12, `jq`, access to Docker Compose, and pull access to the payment image.
2. In YAS **Settings → Secrets and variables → Actions → Variables**, set `SADE_PAYMENT_DEPLOY_RUNNER` to the PC3 runner label. Set `SADE_PAYMENT_PRODUCTION_CD=true` when production deployment should be offered after Release. Release needs write access to the existing `yas-payment` GHCR package.
3. Review the `PAYMENT` image reference from the Release receipt in `sade-poc-lab`'s `images.lock` and merge it to `main`. On PC3, prepare the clean operations checkout at that revision and render its PC3 Compose files using the operations repository's runbook. Bind a separate, unpublished Actuator management port to `127.0.0.1` inside the payment container. Expose mappings on that port. Check payment readiness on the same internal management port.
4. Approve the `prod` job. It passes the selected module and approved host to the reusable workflow. The deployment script uses the module as the Compose service and derives its `images.lock` key using the operations repository's uppercase underscore convention. It checks the approved lock and resolved Compose image, compares the image's launch JAR to the CI JAR before replacement, and updates only the selected service through the operations Compose wrapper. After readiness, the same workflow captures the running container and rescans the commit in SADE.

## Capture configuration

Configure these as `prod` environment variables where needed:

| Variable | Value |
| --- | --- |
| `SADE_DEPLOY_OPS_DIR` | Operations checkout on the approved host, defaulting to `~/sade-poc-lab`. The existing `SADE_PAYMENT_OPS_DIR` remains an alias. |
| `SADE_CONTAINER` | Running container for capture-only runs. The production job locates it through Compose. |
| `SADE_CONTAINER_JAR_PATH` | Absolute path to the running JAR for wrappers that hide the `java -jar` argument. |
| `SADE_MAPPINGS_PORT`, `SADE_MAPPINGS_PATH`, `SADE_CONTEXT_PATH` | Optional overrides for settings supplied through a profile or external configuration. The collector uses the launched JAR's base properties, runtime environment and Spring command-line arguments. It reads mappings on the container's loopback interface. |
| `SADE_TARGET_HOST`, `SADE_TARGET_PORT`, `SADE_NAMESPACE`, `SADE_PROFILE` | Optional metadata. Host and port describe the address the gateway forwards to. |
| `SADE_GATEWAY_EXPORT` | Optional runner file with `image_digest`, `config_revision`, `observed_at` (ISO 8601 with an offset) and `gateway_routes` (an array of `{host, method, path}`). It must describe this image and configuration and have been observed after the container started. |

Existing `SADE_PAYMENT_*` environment settings for collection are accepted by the workflow.

`SADE_URL`, `SADE_SOURCE_ID` and optional `SADE_CA_CERT` configure the rescan runner as in YAS CI. When CodeScan authentication is enabled, save the SADE server's `SADE_CODE_SCAN_API_TOKEN` as a YAS Actions repository secret under **Settings → Secrets and variables → Actions → Secrets**. The production caller passes that named secret to the reusable workflow so the rescan step can authenticate over HTTPS. The running SADE worker must support the deployment report metadata and CI build comparison.

For capture only, run `sade-deploy-evidence.yaml` from the deployed YAS commit with the successful CI run ID, environment, deployment version, and applied configuration revision. Select the Maven module when that CI run produced more than one release. GitHub requires the workflow on the default branch to enable manual dispatch.
