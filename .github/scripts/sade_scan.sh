#!/usr/bin/env bash
set -euo pipefail

phase=${1:?Use indexed, final or deployed}
: "${SADE_URL:?Set the SADE_URL variable}"
: "${SADE_SOURCE_ID:?Set the SADE_SOURCE_ID variable}"
base=${SADE_URL%/}
request=(--disable --fail-with-body --silent --show-error --max-time 30)
api_token=${SADE_CODE_SCAN_API_TOKEN:-}
if [[ -n "$api_token" ]]; then
  if [[ "$base" != https://* || ! "$api_token" =~ ^[A-Za-z0-9_-]{32,128}$ ]]; then
    echo 'CodeScan authentication requires an HTTPS SADE_URL and a valid SADE_CODE_SCAN_API_TOKEN secret' >&2
    exit 1
  fi
  request+=(--header @- --proto '=https')
fi
if [[ -n "${SADE_CA_CERT:-}" ]]; then request+=(--cacert "$SADE_CA_CERT"); fi

sade_request() (
  path=$1
  shift
  body=$(mktemp)
  trap 'rm -f -- "$body"' EXIT
  if http_status=$(curl "${request[@]}" --output "$body" --write-out '%{http_code}' "$@" "$base$path" < <(
    if [[ -n "$api_token" ]]; then printf 'Authorization: Bearer %s\n' "$api_token"; fi
  )); then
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

report=sade-evidence/sade-build-evidence.json
if [[ "$phase" == indexed ]]; then
  payload=$(jq -n --arg repo "$GITHUB_REPOSITORY" --arg branch "$GITHUB_REF_NAME" \
    --arg commit "$GITHUB_SHA" '{repo:$repo,branch:$branch,commit:$commit}')
elif [[ "$phase" == final ]]; then
  build_id=$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
  payload=$(jq -ce '{repo,branch,scan_root,build,commit:.build.commit}' sade-evidence/sade-ci-input.json)
elif [[ "$phase" == deployed ]]; then
  build_id=${SADE_CI_BUILD_ID:?Set the verified CI build ID}
  module=${SADE_BUILD_MODULE:?Set the verified CI build module}
  digest=$(jq -er --arg commit "$GITHUB_SHA" '
    select(.build.revision == $commit)
    | .build.sha256 | select(test("^[0-9a-f]{64}$"))
  ' "$report")
  payload=$(jq -n --arg repo "$GITHUB_REPOSITORY" --arg branch "$GITHUB_REF_NAME" \
    --arg commit "$GITHUB_SHA" --arg build "$build_id" --arg digest "$digest" --arg module "$module" \
    '{repo:$repo,branch:$branch,commit:$commit,
      build:{commit:$commit,module:$module,build_id:$build,artifact_sha256:$digest}}')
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
if [[ "$phase" == indexed ]]; then
  verification=sade-code-scan-results/verified-modules.json
  jq --arg commit "$GITHUB_SHA" --slurpfile index sade-evidence/sade-build-index.json '
    ($index[0].modules | map(.module)) as $modules
    | [.build_evidence[]?
        | .module as $module
        | select(($modules | index($module)) != null
          and .file == (".sade-ci/modules/" + $module + "/sade-build-evidence.json")
          and (.revision_match == "match" or .build_inputs_match == "match")
          and (.build.sha256 | strings | test("^[0-9a-f]{64}$")))] as $reports
    | ($reports | map(.module) | unique) as $verified
    | {verified: $verified, missing: ($modules - $verified),
       current: [$reports[] | select(.revision_match == "match" and .build.revision == $commit)
                 | {module, jar_sha256: .build.sha256}]}
  ' sade-code-scan-results/code_inventory.json > "$verification"
  missing=$(jq -r '.missing[]' "$verification")
  modules=$(jq '.verified | length' "$verification")
  if [[ -n "$missing" ]]; then
    printf 'Missing verified CI JAR evidence for:\n%s\n' "$missing" >&2
    if [[ "${SADE_ALLOW_PARTIAL_INDEX:-false}" != true || "$modules" -eq 0 ]]; then
      exit 1
    fi
    jq -r '"Continuing without verified CI JAR evidence for: " + (.missing | join(", "))' \
      "$verification" >> "$GITHUB_STEP_SUMMARY"
  fi
else
  jq -e --arg build "$build_id" --argjson request "$payload" \
    --slurpfile report "$report" \
    '.payload.build.build_id == $build and .payload.build.module == $request.build.module
      and .payload.build.artifact_sha256 == $report[0].build.sha256' \
    sade-code-scan-results/code_evidence.json >/dev/null
  compiler_result=$(jq -c --argjson request "$payload" '
    .payload.ci_enrichment
    | if has("modules") then
        ([.modules[] | select(.module == $request.build.module)] | first | .compiler)
      else .compiler end
  ' sade-code-scan-results/code_evidence.json)
  compiler=$(jq -r '.status // "ignored"' <<< "$compiler_result")
  if [[ "$compiler" != accepted && ( "$phase" != deployed || "$compiler" != partial ) ]]; then
    jq -c '{status: (.status // "ignored"), reasons: (.reasons // ["module_compiler_evidence_missing"])}' \
      <<< "$compiler_result" >&2
    exit 1
  fi
  jq -e --arg phase "$phase" --slurpfile report "$report" '
    any(.build_evidence[]?; .service == $report[0].service and .revision_match == "match"
      and .build == $report[0].build and .dependencies == $report[0].dependencies
      and ($phase != "deployed" or (.ci_build_match == "match"
        and .capture == $report[0].capture and .registered_routes == $report[0].registered_routes
        and .gateway_routes == $report[0].gateway_routes)))
    ' sade-code-scan-results/code_inventory.json >/dev/null
fi

mapped=
for ((attempt=0; attempt<60; attempt++)); do
  inventories=$(sade_request '/api/v1/sources/code/inventories?limit=500')
  mapped=$(jq -r --arg scan "$scan_id" '.items[] | select(.scan_id == $scan) | .mapped_run_id // empty' <<< "$inventories")
  if [[ -n "$mapped" ]]; then break; fi
  sleep 5
done
[[ -n "$mapped" ]] || { echo "Dashboard mapping timed out" >&2; exit 1; }
count=$(jq '.apis | length' sade-code-scan-results/code_inventory.json)
if [[ "$phase" == indexed ]]; then
  printf 'SADE scan %s: %s APIs, verified CI JAR evidence for %s modules, dashboard run %s\n' \
    "$scan_id" "$count" "$modules" "$mapped" >> "$GITHUB_STEP_SUMMARY"
  jq -r '
    .payload.ci_enrichment.modules[]?
    | "- `\(.module)` — `\(.compiler.status)` (\(.compiler.verified_call_count) verified calls)"
      + (if (.compiler.reasons | length) > 0 then ": " + (.compiler.reasons | join(", ")) else "" end)
  ' sade-code-scan-results/code_evidence.json >> "$GITHUB_STEP_SUMMARY"
else
  printf 'SADE scan %s: %s APIs, compiler %s, dashboard run %s\n' \
    "$scan_id" "$count" "$compiler" "$mapped" >> "$GITHUB_STEP_SUMMARY"
fi
