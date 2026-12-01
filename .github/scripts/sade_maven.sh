#!/usr/bin/env bash
set -euo pipefail

root=$(pwd -P)
module="${SADE_MODULE:?Select a Maven reactor module}"
if [[ -f "$module/mvnw" ]]; then
  cd "$module"
  exec sh ./mvnw -B -Dstyle.color=never -f "$root/pom.xml" "$@"
fi
if [[ -f ./mvnw ]]; then
  exec sh ./mvnw -B -Dstyle.color=never "$@"
fi
exec mvn -B -Dstyle.color=never "$@"
