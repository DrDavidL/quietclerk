#!/bin/bash
# Fail if any Swift dependency or binary artifact from outside this repository appears.
#
# QuietClerk ships no third-party Swift packages, so there is nothing for a Swift license
# scanner to check. This guard keeps it that way: adding a remote (source control or registry)
# package, a local package outside the checkout, or any binary target must come with a
# deliberate license review and an update to this check.
set -euo pipefail

ROOT="$(cd "${1:-$(dirname "$0")/..}" && pwd -P)"
cd "$ROOT"
status=0

# Collect files first; a failing `find` stops the script instead of yielding an empty list.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
find_to() {
  if ! find . \( -name .build -o -name .swiftpm -o -name DerivedData -o -name build \
    -o -name target -o -name .git \) -prune -o -name "$1" -print0 > "$2"; then
    echo "error: could not list $1 files" >&2
    exit 1
  fi
}
find_to 'Package@swift-*.swift' "$tmp/versioned"
find_to 'Package.swift' "$tmp/manifests"
find_to 'project.pbxproj' "$tmp/projects"

while IFS= read -r -d '' manifest; do
  echo "error: version-specific manifest $manifest is not covered by this guard; review it and extend the guard" >&2
  status=1
done < "$tmp/versioned"

while IFS= read -r -d '' manifest; do
  dir="$(dirname "$manifest")"
  if ! json="$(swift package --package-path "$dir" dump-package)"; then
    echo "error: could not read $manifest" >&2
    status=1
    continue
  fi
  if ! problems="$(printf '%s' "$json" | python3 -c '
import json, os, sys
root = sys.argv[1]
manifest = json.load(sys.stdin)
problems = []
for dep in manifest.get("dependencies", []):
    for kind, entries in dep.items():
        if kind != "fileSystem":
            problems.append(f"{kind} dependency")
            continue
        for entry in entries:
            path = os.path.realpath(entry.get("path", ""))
            if os.path.commonpath([root, path]) != root:
                problems.append(f"local package outside the repository ({path})")
for target in manifest.get("targets", []):
    if target.get("type") == "binary":
        problems.append("binary target " + str(target.get("name")))
print("\n".join(problems))
' "$ROOT")"; then
    echo "error: could not parse dependencies of $manifest" >&2
    status=1
    continue
  fi
  if [ -n "$problems" ]; then
    while IFS= read -r problem; do
      echo "error: $manifest declares a $problem; review its license and update this guard" >&2
    done <<< "$problems"
    status=1
  else
    echo "ok: $manifest"
  fi
done < "$tmp/manifests"

while IFS= read -r -d '' pbx; do
  if ! problems="$(python3 - "$ROOT" "$pbx" <<'PY'
import os, re, sys
root, pbx = sys.argv[1], sys.argv[2]
text = open(pbx, encoding="utf-8").read()
project_dir = os.path.dirname(os.path.dirname(os.path.realpath(pbx)))
problems = []
if "XCRemoteSwiftPackageReference" in text:
    problems.append("remote Swift package reference")
for block in re.findall(r"isa = XCLocalSwiftPackageReference;(.*?)\};", text, re.S):
    match = re.search(r'relativePath = "?([^";]+)"?;', block)
    if not match:
        problems.append("local package reference without a relativePath")
        continue
    path = os.path.realpath(os.path.join(project_dir, match.group(1)))
    if os.path.commonpath([root, path]) != root:
        problems.append(f"local package outside the repository ({path})")
print("\n".join(problems))
PY
)"; then
    echo "error: could not read $pbx" >&2
    status=1
    continue
  fi
  if [ -n "$problems" ]; then
    while IFS= read -r problem; do
      echo "error: $pbx has a $problem; review its license and update this guard" >&2
    done <<< "$problems"
    status=1
  else
    echo "ok: $pbx"
  fi
done < "$tmp/projects"

exit "$status"
