#!/usr/bin/env bash
set -euo pipefail

: "${SADE_PAYMENT_CONTAINER:?Set the SADE_PAYMENT_CONTAINER environment variable}"
: "${SADE_ENVIRONMENT:?Set the deployment environment}"
: "${SADE_DEPLOYMENT_VERSION:?Set the deployment version}"
: "${SADE_CONFIG_REVISION:?Set the deployed configuration revision}"
: "${SADE_CI_BUILD_ID:?Set the verified CI build ID}"
release=${1:?Provide the CI release artifact directory}
destination=${2:?Provide the deployment evidence report path}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

digest=$(jq -er --arg commit "$GITHUB_SHA" --arg id "$SADE_CI_BUILD_ID" '
  select(.build.commit == $commit and .build.module == "payment" and .build.build_id == $id)
  | .build.artifact_sha256 | select(test("^[0-9a-f]{64}$"))
' "$release/sade-ci-input.json")
jq -e --arg commit "$GITHUB_SHA" --arg digest "$digest" '
  .service == "payment" and .build.revision == $commit and .build.sha256 == $digest
' "$release/sade-build-evidence.json" >/dev/null

running_container() {
  docker inspect --type container -- "$SADE_PAYMENT_CONTAINER" | jq -ce '
    .[0] | select(.State.Running) | {id: .Id, image: .Config.Image, started: .State.StartedAt}
  '
}

before=$(running_container)
container=$(jq -er '.id' <<< "$before")
image_digest=$(jq -er '.image | capture("@(?<digest>sha256:[a-f0-9]{64})$").digest' <<< "$before")
if [[ -n ${SADE_PAYMENT_RELEASE_IMAGE:-} && "$image_digest" != "${SADE_PAYMENT_RELEASE_IMAGE##*@}" ]]; then
  echo 'Running payment image does not match the released digest' >&2
  exit 1
fi
docker cp "$container:/app.jar" "$work/payment.jar"
if ! cmp -s "$release/payment.jar" "$work/payment.jar"; then
  echo 'Running payment JAR differs from the verified CI release' >&2
  exit 1
fi

port=${SADE_PAYMENT_MAPPINGS_PORT:-8081}
path=${SADE_PAYMENT_MAPPINGS_PATH:-/payment/actuator/mappings}
if [[ ! "$port" =~ ^[0-9]{1,5}$ || "$path" != /* ]]; then
  echo 'Expected a port and an absolute Actuator path' >&2
  exit 1
fi
docker exec "$container" wget -q -T 15 -O - "http://127.0.0.1:$port$path" > "$work/mappings.json"
if [[ $(running_container) != "$before" ]]; then
  echo 'The payment container changed during evidence collection' >&2
  exit 1
fi

options=(--service payment --revision "$GITHUB_SHA" --jar "$work/payment.jar"
         --mappings "$work/mappings.json" --environment "$SADE_ENVIRONMENT"
         --deployment-version "$SADE_DEPLOYMENT_VERSION" --context-path /payment
         --out "$work/report.json")
if [[ -n ${SADE_PAYMENT_PROFILE:-} ]]; then options+=(--profile "$SADE_PAYMENT_PROFILE"); fi
if [[ -n ${SADE_PAYMENT_TARGET_HOST:-} ]]; then options+=(--target-host "$SADE_PAYMENT_TARGET_HOST"); fi
if [[ -n ${SADE_PAYMENT_TARGET_PORT:-} ]]; then options+=(--target-port "$SADE_PAYMENT_TARGET_PORT"); fi
if [[ -n ${SADE_PAYMENT_NAMESPACE:-} ]]; then options+=(--namespace "$SADE_PAYMENT_NAMESPACE"); fi
uv run --project sade-tool --frozen --no-dev --package sade-code-worker \
  --python "$(command -v python3.12)" --no-managed-python \
  python -m sade_code_worker.scan.build_evidence "${options[@]}"

mkdir -p "$(dirname "$destination")"
python3.12 - "$work/report.json" "$destination" "$image_digest" "$digest" "$(jq -r '.started' <<< "$before")" <<'PY'
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import sys

source, destination, image, jar, started = sys.argv[1:]
report = json.loads(Path(source).read_text())
if report['build']['sha256'] != jar or not report['registered_routes']:
    raise SystemExit('Expected the verified CI JAR and a nonempty Actuator API list')
revision = os.environ['SADE_CONFIG_REVISION']
if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.+~-]{0,199}', revision):
    raise SystemExit('Invalid deployment configuration revision')
now = datetime.now(timezone.utc)
observed_at = now.isoformat(timespec='seconds')
if gateway_file := os.environ.get('SADE_PAYMENT_GATEWAY_EXPORT'):
    with Path(gateway_file).open('rb') as source:
        data = source.read(4 * 1024**2 + 1)
    if len(data) > 4 * 1024**2:
        raise SystemExit('Gateway observations exceed the SADE reader limit')
    gateway = json.loads(data)
    observed_at = gateway['observed_at']
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})', observed_at):
        raise SystemExit('Expected a gateway observation time with a time zone')
    when = datetime.fromisoformat(observed_at)
    if (gateway['image_digest'] != image or gateway['config_revision'] != revision
            or when.utcoffset() is None or not datetime.fromisoformat(started) <= when <= now):
        raise SystemExit('Gateway observations do not describe this deployment')
    routes = gateway['gateway_routes']
    if not isinstance(routes, list) or any(
        not isinstance(route, dict) or set(route) != {'host', 'method', 'path'}
        or not all(isinstance(value, str) for value in route.values()) for route in routes
    ):
        raise SystemExit('Invalid gateway observation list')
    report['gateway_routes'] = routes
report['capture'].update(image_digest=image, config_revision=revision, observed_at=observed_at)
encoded = json.dumps(report, separators=(',', ':')).encode()
if len(encoded) > 4 * 1024**2:
    raise SystemExit('Deployment report exceeds the SADE reader limit')
Path(destination).write_bytes(encoded)
PY
