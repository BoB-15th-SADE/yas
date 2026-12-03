#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/bin:$PATH"
module=${SADE_MODULE:?Set the deployment module}
case "$module" in
  cart) route=/storefront/cart/ci-scan-check-v2 ;;
  product) route=/storefront/products ;;
  *) printf 'Unsupported test service %s\n' "$module" >&2; exit 1 ;;
esac

name="yas-sade-multi-cd-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-$module"
work="$RUNNER_TEMP/$name"

cleanup() {
  docker rm -fv "$name-app" "$name-db" >/dev/null 2>&1 || true
  docker network rm "$name" >/dev/null 2>&1 || true
  for file in "$work/"{private.pem,public.pem,running.jar,mappings.json}; do
    if [[ -f "$file" ]]; then unlink "$file"; fi
  done
  if [[ -d "$work" ]]; then rmdir "$work"; fi
}
if [[ ${1:-} == clean ]]; then
  cleanup
  exit 0
fi
trap cleanup ERR

jars=("$GITHUB_WORKSPACE/$module/target/$module"-*.jar)
[[ ${#jars[@]} == 1 && -f "${jars[0]}" ]]
mkdir -m 700 "$work"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$work/private.pem" 2>/dev/null
openssl pkey -in "$work/private.pem" -pubout -out "$work/public.pem"

docker network create "$name" >/dev/null
docker run -d --name "$name-db" --network "$name" --network-alias test-db \
  -e POSTGRES_DB="$module" -e POSTGRES_USER=yas -e POSTGRES_PASSWORD=ci-local-only postgres:16-alpine >/dev/null
for attempt in {1..40}; do
  if docker exec "$name-db" pg_isready -U yas -d "$module" >/dev/null 2>&1; then break; fi
  sleep 1
done
docker exec "$name-db" pg_isready -U yas -d "$module" >/dev/null

docker run -d --name "$name-app" --network "$name" -p '127.0.0.1::9090' \
  --mount "type=bind,source=${jars[0]},target=/app.jar,readonly" \
  --mount "type=bind,source=$work/public.pem,target=/test-public.pem,readonly" \
  -e SPRING_DATASOURCE_URL="jdbc:postgresql://test-db:5432/$module" \
  -e SPRING_DATASOURCE_USERNAME=yas -e SPRING_DATASOURCE_PASSWORD=ci-local-only \
  -e MANAGEMENT_SERVER_PORT=9090 -e MANAGEMENT_SERVER_ADDRESS=0.0.0.0 \
  -e MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE=health,mappings \
  -e SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI= \
  -e SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_PUBLIC_KEY_LOCATION=file:/test-public.pem \
  eclipse-temurin@sha256:69c2a26e9894016e274c880fa542956d005b3755f84db765145185e87405bd89 java -jar /app.jar >/dev/null

address=$(docker port "$name-app" 9090/tcp)
[[ "$address" =~ ^127\.0\.0\.1:[0-9]+$ ]]
for attempt in {1..90}; do
  if curl --disable -fsS --max-time 3 "http://$address/actuator/health" >/dev/null 2>&1; then break; fi
  if [[ $(docker inspect -f '{{.State.Running}}' "$name-app") == false ]]; then
    docker logs "$name-app" 2>&1 | tail -35
    exit 1
  fi
  sleep 1
done
curl --disable -fsS --max-time 5 "http://$address/actuator/health" >/dev/null

base64url() { base64 | tr -d '[:space:]=' | tr '+/' '-_'; }
header=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | base64url)
claims=$(jq -nc --argjson exp "$(( $(date +%s) + 300 ))" \
  '{sub:"yas-cd-test",iss:"http://identity/realms/Yas",exp:$exp,realm_access:{roles:["ADMIN"]}}' | base64url)
signature=$(printf '%s' "$header.$claims" | openssl dgst -sha256 -sign "$work/private.pem" | base64url)
unlink "$work/private.pem"
token="$header.$claims.$signature"
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then printf '::add-mask::%s\n' "$token"; fi
url="http://$address/actuator/mappings"
if ! printf 'Authorization: Bearer %s\n' "$token" |
     curl --disable -fsS --max-time 15 --header @- "$url" -o "$work/mappings.json"; then
  docker logs "$name-app" 2>&1 | tail -45
  exit 1
fi
jq -e --arg route "$route" 'any(.. | objects | .requestMappingConditions? // empty;
  ((.patterns // []) | index($route)) != null)' "$work/mappings.json"
docker cp "$name-app:/app.jar" "$work/running.jar"
cmp "${jars[0]}" "$work/running.jar"
printf 'jar=%s\nmappings-url=%s\n' "$work/running.jar" "$url" >> "$GITHUB_OUTPUT"
printf 'SADE_MAPPINGS_AUTHORIZATION=Bearer %s\n' "$token" >> "$GITHUB_ENV"
printf '%s deployment is healthy. Actuator reports %s and the running JAR matches CI.\n' "$module" "$route"
