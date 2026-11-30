#!/usr/bin/env bash
set -euo pipefail

release_jar=$(cd "$(dirname "${1:?Provide the CI release JAR}")" && pwd)/$(basename "$1")
image=${SADE_PAYMENT_RELEASE_IMAGE:?Provide the published payment image}
if [[ ${SADE_ENVIRONMENT:-} != prod || ! "$image" =~ ^ghcr\.io/bob-15th-sade/yas-payment@sha256:[0-9a-f]{64}$ ]]; then
  echo 'Expected the approved prod environment and a digest-pinned YAS payment image' >&2
  exit 1
fi
test -f "$release_jar"

cd "${SADE_PAYMENT_OPS_DIR:-$HOME/sade-poc-lab}"
case $(git remote get-url origin) in
  https://github.com/BoB-15th-SADE/sade-poc-lab.git|git@github.com:BoB-15th-SADE/sade-poc-lab.git) ;;
  *) echo 'Expected the sade-poc-lab operations checkout' >&2; exit 1 ;;
esac
config_revision=$(git rev-parse HEAD)
main_revision=$(git ls-remote --exit-code origin refs/heads/main | cut -f1)
if [[ "$config_revision" != "$main_revision" || -n $(git status --porcelain --untracked-files=no) ]]; then
  echo 'Prepare a clean sade-poc-lab checkout at the approved main revision' >&2
  exit 1
fi
if ! grep -qx 'HOST_NAME=pc3' .env || ! grep -qx 'ENVIRONMENT=prod' .env; then
  echo 'Prepare the production PC3 Compose files before deploying payment' >&2
  exit 1
fi

same_image() {
  [[ "$1" == "$image" || ( "$1" == "${image%@*}:"* && "${1##*@}" == "${image##*@}" ) ]]
}

locked_image=$(awk '$1 == "PAYMENT" {print $2}' images.lock)
payment=$(bash scripts/dc.sh config --format json payment | jq -ce '
  .services.payment | {
    image,
    port: (.environment.MANAGEMENT_SERVER_PORT // .environment.SERVER_PORT),
    mappings: (.environment.MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE // "" | split(",") | map(gsub(" "; "")) | index("mappings") != null)
  }
')
resolved_image=$(jq -er '.image' <<< "$payment")
if ! same_image "$locked_image" || ! same_image "$resolved_image"; then
  echo 'Pin the released digest in the approved PAYMENT lock and render PC3 configuration' >&2
  exit 1
fi
export IMAGE_PAYMENT="$resolved_image"
if ! jq -e '.mappings' <<< "$payment" >/dev/null; then
  echo 'Configure access to Actuator mappings for the payment evidence collector before deployment' >&2
  exit 1
fi
port=${SADE_PAYMENT_MAPPINGS_PORT:-$(jq -er '.port' <<< "$payment")}
[[ "$port" =~ ^[0-9]{1,5}$ ]]

# Check the image's JAR before changing the running service.
bash scripts/dc.sh pull --quiet payment
work=$(mktemp -d)
probe=
cleanup() {
  if [[ -n "$probe" ]]; then docker rm "$probe" >/dev/null || true; fi
  rm -f "$work/payment.jar"
  rmdir "$work"
}
trap cleanup EXIT
probe=$(docker create "$resolved_image")
docker cp "$probe:/app.jar" "$work/payment.jar"
if ! cmp -s "$release_jar" "$work/payment.jar"; then
  echo 'The release image does not contain the CI-verified JAR' >&2
  exit 1
fi

bash scripts/dc.sh up -d --no-deps --wait --wait-timeout 600 payment
container=$(bash scripts/dc.sh ps -q payment)
[[ "$container" =~ ^[a-f0-9]{12,64}$ ]]
printf 'container=%s\nconfig_revision=%s\nmappings_port=%s\n' "$container" "$config_revision" "$port" >> "$GITHUB_OUTPUT"
