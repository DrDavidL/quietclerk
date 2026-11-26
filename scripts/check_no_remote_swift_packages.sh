#!/bin/bash
# Fail if any Swift package dependency or binary artifact from outside this repository appears.
#
# QuietClerk ships no third-party Swift packages, so there is nothing for a Swift license
# scanner to check. This guard keeps it that way: adding a remote (source control or registry)
# package must come with a deliberate license review and an update to this check.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT"
status=0

prune=(-name .build -o -name .swiftpm -o -name DerivedData -o -name build -o -name target -o -name .git)

while IFS= read -r -d '' manifest; do
  echo "error: version-specific manifest $manifest is not covered by this guard; review it and extend the guard" >&2
  status=1
done < <(find . \( "${prune[@]}" \) -prune -o -name 'Package@swift-*.swift' -print0)

while IFS= read -r -d '' manifest; do
  dir="$(dirname "$manifest")"
  if ! json="$(swift package --package-path "$dir" dump-package)"; then
    echo "error: could not read $manifest" >&2
    status=1
    continue
  fi
  if ! kinds="$(printf '%s' "$json" | python3 -c '
import json, sys
manifest = json.load(sys.stdin)
kinds = [kind for dep in manifest.get("dependencies", []) for kind in dep]
kinds += ["remote binary target " + t["name"] for t in manifest.get("targets", []) if t.get("url")]
print("\n".join(kinds))
')"; then
    echo "error: could not parse dependencies of $manifest" >&2
    status=1
    continue
  fi
  remote=0
  while IFS= read -r kind; do
    [ -z "$kind" ] && continue
    if [ "$kind" != "fileSystem" ]; then
      echo "error: $manifest declares a non-local dependency ($kind); review its license and update this guard" >&2
      remote=1
    fi
  done <<< "$kinds"
  if [ "$remote" -eq 0 ]; then
    echo "ok: $manifest"
  else
    status=1
  fi
done < <(find . \( "${prune[@]}" \) -prune -o -name 'Package.swift' -print0)

while IFS= read -r -d '' pbx; do
  if grep -q 'XCRemoteSwiftPackageReference' "$pbx"; then
    echo "error: $pbx references a remote Swift package; review its license and update this guard" >&2
    status=1
  else
    echo "ok: $pbx"
  fi
done < <(find . \( "${prune[@]}" \) -prune -o -name project.pbxproj -print0)

exit "$status"
