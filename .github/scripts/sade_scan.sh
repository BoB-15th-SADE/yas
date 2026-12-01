#!/usr/bin/env bash
set -euo pipefail

phase=${1:?Use first, final or deployed}
: "${SADE_URL:?Set the SADE_URL variable}"
: "${SADE_SOURCE_ID:?Set the SADE_SOURCE_ID variable}"
base=${SADE_URL%/}
request=(--fail-with-body --silent --show-error --max-time 30)
if [[ -n "${SADE_CA_CERT:-}" ]]; then request+=(--cacert "$SADE_CA_CERT"); fi

sade_request() (
  path=$1
  shift
  body=$(mktemp)
  trap 'rm -f -- "$body"' EXIT
  if http_status=$(curl "${request[@]}" --output "$body" --write-out '%{http_code}' "$@" "$base$path"); then
    cat "$body"
  else
    curl_exit=$?
    printf 'SADE request %s failed (HTTP %s, curl exit %s)\n' "$path" "$http_status" "$curl_exit" >&2
    if [[ -s "$body" ]]; then
      head -c 4096 "$body" | sed 's/^/SADE response: /' >&2
      printf '\n' >&2
    fi
    return "$curl_exit"
  fi
)

if [[ "$phase" == first ]]; then
  payload=$(jq -n --arg repo "$GITHUB_REPOSITORY" --arg branch "$GITHUB_REF_NAME" \
    --arg commit "$GITHUB_SHA" '{repo:$repo,branch:$branch,commit:$commit}')
elif [[ "$phase" == final ]]; then
  build_id=$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
  payload=$(jq '{repo,branch,scan_root,build,commit:.build.commit}' sade-evidence/sade-ci-input.json)
elif [[ "$phase" == deployed ]]; then
  build_id=${SADE_CI_BUILD_ID:?Set the verified CI build ID}
  digest=$(jq -er --arg commit "$GITHUB_SHA" '
    select(.service == "payment" and .build.revision == $commit)
    | .build.sha256 | select(test("^[0-9a-f]{64}$"))
  ' sade-evidence/sade-build-evidence.json)
  payload=$(jq -n --arg repo "$GITHUB_REPOSITORY" --arg branch "$GITHUB_REF_NAME" \
    --arg commit "$GITHUB_SHA" --arg build "$build_id" --arg digest "$digest" \
    '{repo:$repo,branch:$branch,commit:$commit,
      build:{commit:$commit,module:"payment",build_id:$build,artifact_sha256:$digest}}')
else
  echo "Unknown scan phase: $phase" >&2
  exit 1
fi

response=$(sade_request "/api/v1/sources/code/$SADE_SOURCE_ID/scans" --json "$payload")
job_id=$(jq -er '.job_id' <<< "$response")
scan_id=$(jq -er '.scan_id' <<< "$response")
status=
for ((attempt=0; attempt<240; attempt++)); do
  job=$(sade_request "/api/v1/jobs/$job_id")
  status=$(jq -er '.status' <<< "$job")
  if [[ "$status" == done ]]; then break; fi
  if [[ "$status" == failed || "$status" == superseded ]]; then
    jq -r '.error // "Code scan failed"' <<< "$job" >&2
    exit 1
  fi
  sleep 5
done
[[ "$status" == done ]] || { echo "Code scan timed out" >&2; exit 1; }

detail=$(sade_request "/api/v1/sources/code/scans/$scan_id")
jq -e --arg commit "$GITHUB_SHA" \
  '.repo.commit == $commit and (.scan_status == "completed" or .scan_status == "partial")' \
  <<< "$detail" >/dev/null

if [[ "$phase" == first ]]; then
  mkdir -p sade-evidence
  sade_request "/api/v1/sources/code/scans/$scan_id/artifacts/code_evidence" > sade-evidence/first-code-evidence.json
  jq -e --arg commit "$GITHUB_SHA" \
    '.payload.build.commit == $commit and .payload.build.module == "." and (.payload.source_manifest_sha256 | test("^[a-f0-9]{64}$"))' \
    sade-evidence/first-code-evidence.json >/dev/null
  echo "First SADE scan: $scan_id" >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi

mkdir -p sade-code-scan-results
while IFS= read -r name; do
  case "$name" in
    code_inventory|code_flow|code_evidence) file="$name.json" ;;
    openapi/*)
      service=${name#openapi/}
      [[ "$service" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "Invalid artifact name" >&2; exit 1; }
      file="OpenAPI/$service.json" ;;
    *) echo "Unexpected artifact name: $name" >&2; exit 1 ;;
  esac
  mkdir -p "sade-code-scan-results/$(dirname "$file")"
  sade_request "/api/v1/sources/code/scans/$scan_id/artifacts/$name" > "sade-code-scan-results/$file"
done < <(jq -r '.artifacts[].name' <<< "$detail")

jq -e --arg commit "$GITHUB_SHA" '.repo.commit == $commit' \
  sade-code-scan-results/code_inventory.json >/dev/null
jq -e --arg build "$build_id" \
  --slurpfile report sade-evidence/sade-build-evidence.json \
  '.payload.build.build_id == $build and .payload.build.module == "payment"
    and .payload.build.artifact_sha256 == $report[0].build.sha256
    and (.payload.ci_enrichment.compiler.status == "accepted" or .payload.ci_enrichment.compiler.status == "partial")' \
  sade-code-scan-results/code_evidence.json >/dev/null
jq -e --arg phase "$phase" --slurpfile report sade-evidence/sade-build-evidence.json '
  any(.build_evidence[]?; .service == "payment" and .revision_match == "match"
    and .build == $report[0].build and .dependencies == $report[0].dependencies
    and ($phase != "deployed" or (.ci_build_match == "match"
      and .capture == $report[0].capture and .registered_routes == $report[0].registered_routes
      and .gateway_routes == $report[0].gateway_routes)))
  ' sade-code-scan-results/code_inventory.json >/dev/null

mapped=
for ((attempt=0; attempt<60; attempt++)); do
  inventories=$(sade_request '/api/v1/sources/code/inventories?limit=500')
  mapped=$(jq -r --arg scan "$scan_id" '.items[] | select(.scan_id == $scan) | .mapped_run_id // empty' <<< "$inventories")
  if [[ -n "$mapped" ]]; then break; fi
  sleep 5
done
[[ -n "$mapped" ]] || { echo "Dashboard mapping timed out" >&2; exit 1; }
count=$(jq '.apis | length' sade-code-scan-results/code_inventory.json)
compiler=$(jq -r '.payload.ci_enrichment.compiler.status' sade-code-scan-results/code_evidence.json)
printf 'SADE scan %s: %s APIs, compiler %s, dashboard run %s\n' \
  "$scan_id" "$count" "$compiler" "$mapped" >> "$GITHUB_STEP_SUMMARY"
