#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
release_jar=$(cd "$(dirname "${1:?Provide the CI release JAR}")" && pwd)/$(basename "$1")
service=${SADE_DEPLOY_SERVICE:?Provide the approved Compose service}
host=${SADE_DEPLOY_HOST:?Provide the approved deployment host}
image=${SADE_RELEASE_IMAGE:?Provide the published service image}
repository=${image%@*}
if [[ ! "$service" =~ ^[a-z0-9][a-z0-9_-]*$ || ! "$host" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  echo 'Invalid Compose service or deployment host' >&2
  exit 1
fi
if [[ ${SADE_ENVIRONMENT:-} != prod || ! "${image##*@}" =~ ^sha256:[0-9a-f]{64}$ ||
      ( "$repository" != "ghcr.io/bob-15th-sade/yas-$service" &&
        "$repository" != "ghcr.io/bob-15th-sade/yas-poc-$service" ) ]]; then
  echo 'Expected the approved prod environment and a digest-pinned image for the selected YAS service' >&2
  exit 1
fi
test -f "$release_jar"

cd "${SADE_DEPLOY_OPS_DIR:-$HOME/sade-poc-lab}"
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
if ! grep -Fqx "HOST_NAME=$host" .env || ! grep -Fqx 'ENVIRONMENT=prod' .env; then
  echo "Prepare the production Compose files for $host before deploying $service" >&2
  exit 1
fi

same_image() {
  [[ "$1" == "$image" || ( "$1" == "${image%@*}:"* && "${1##*@}" == "${image##*@}" ) ]]
}

lock_key=$(printf '%s' "${service//-/_}" | tr '[:lower:]' '[:upper:]')
locked_image=$(awk -v key="$lock_key" '$1 == key {print $2}' images.lock)
service_config=$(bash scripts/dc.sh config --format json "$service" | jq -ce --arg name "$service" '
  .services[$name] | . as $service | {
    image,
    mappings: (.environment.MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE // "" | split(",") | map(gsub(" "; "")) | index("mappings") != null),
    loopback_management: (
      (.environment.MANAGEMENT_SERVER_PORT | try tonumber catch null) as $port
      | (.environment.SERVER_PORT | try tonumber catch null) as $app_port
      | ($port >= 1 and $port <= 65535 and $app_port != null
         and .environment.MANAGEMENT_SERVER_ADDRESS == "127.0.0.1"
         and $port != $app_port
         and all($service.ports[]?; (.target | tonumber) != $port))
    )
  }
')
resolved_image=$(jq -er '.image' <<< "$service_config")
if ! same_image "$locked_image" || ! same_image "$resolved_image"; then
  echo "Pin the released digest under $lock_key in images.lock and render the $host configuration" >&2
  exit 1
fi
export "IMAGE_${lock_key}=$resolved_image"
if ! jq -e '.mappings and .loopback_management' <<< "$service_config" >/dev/null; then
  echo 'Configure Actuator mappings on a separate, unpublished management port bound to 127.0.0.1' >&2
  exit 1
fi

# Check the image's JAR before changing the running service.
bash scripts/dc.sh pull --quiet "$service"
work=$(mktemp -d)
probe=
cleanup() {
  if [[ -n "$probe" ]]; then docker rm "$probe" >/dev/null || true; fi
  rm -f "$work/image.jar"
  rmdir "$work"
}
trap cleanup EXIT
probe=$(docker create "$resolved_image")
jar_path=$(docker inspect --type container -- "$probe" | python3.12 "$script_dir/sade_container.py" jar)
docker cp "$probe:$jar_path" "$work/image.jar"
if ! cmp -s "$release_jar" "$work/image.jar"; then
  echo 'The release image does not contain the CI-verified JAR' >&2
  exit 1
fi

bash scripts/dc.sh up -d --no-deps --wait --wait-timeout 600 "$service"
container=$(bash scripts/dc.sh ps -q "$service")
[[ "$container" =~ ^[a-f0-9]{12,64}$ ]]
printf 'container=%s\nconfig_revision=%s\n' "$container" "$config_revision" >> "$GITHUB_OUTPUT"
