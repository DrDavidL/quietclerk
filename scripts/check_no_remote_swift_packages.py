#!/usr/bin/env python3
"""Fail if any Swift dependency or binary artifact from outside this repository appears.

QuietClerk ships no third-party Swift packages, so there is nothing for a Swift license scanner to
check. This guard keeps it that way. It fails on:

- a remote (source control or registry) package dependency;
- a local package that resolves outside the checkout;
- any binary target, local or remote;
- a version-specific manifest (Package@swift-*.swift), which this guard does not evaluate;
- any manifest or Xcode project it cannot read.

Every local package a manifest or Xcode project references is inspected too, transitively, even
when it lives in a directory that discovery skips. Adding a dependency of any of these kinds needs a
license review and a deliberate change to this guard.

Usage: check_no_remote_swift_packages.py [repository root]
"""

import json
import os
import subprocess
import sys

SKIP_DIRS = {".build", ".swiftpm", "DerivedData", "build", "target", ".git"}


def inside(root, path):
    return os.path.commonpath([root, path]) == root


def discover(root):
    manifests, projects, versioned = [], [], []

    def fail(err):
        raise err

    for dirpath, dirnames, filenames in os.walk(root, onerror=fail):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for name in filenames:
            path = os.path.join(dirpath, name)
            if name == "Package.swift":
                manifests.append(dirpath)
            elif name.startswith("Package@swift-") and name.endswith(".swift"):
                versioned.append(path)
            elif name == "project.pbxproj":
                projects.append(path)
    return manifests, projects, versioned


def dump_package(package_dir):
    result = subprocess.run(
        ["swift", "package", "--package-path", package_dir, "dump-package"],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or "swift package dump-package failed")
    return json.loads(result.stdout)


def check_manifest(root, package_dir, manifest):
    problems, local_refs = [], []
    for dep in manifest.get("dependencies", []):
        for kind, entries in dep.items():
            if kind != "fileSystem":
                problems.append(kind + " dependency")
                continue
            for entry in entries:
                raw = entry.get("path")
                if not isinstance(raw, str) or not raw:
                    problems.append("local package dependency without a path")
                    continue
                path = os.path.realpath(raw)
                if inside(root, path):
                    local_refs.append(path)
                else:
                    problems.append(
                        "local package outside the repository (" + path + ")"
                    )
    for target in manifest.get("targets", []):
        if target.get("type") == "binary":
            problems.append("binary target " + str(target.get("name")))
    for name in os.listdir(package_dir):
        if name.startswith("Package@swift-") and name.endswith(".swift"):
            problems.append("version-specific manifest " + name)
    return problems, local_refs


def check_project(root, pbx):
    converted = subprocess.run(
        ["plutil", "-convert", "json", "-o", "-", pbx],
        check=False,
        capture_output=True,
        text=True,
    )
    if converted.returncode != 0:
        raise RuntimeError(
            converted.stderr.strip() or "plutil could not read the project"
        )
    objects = json.loads(converted.stdout).get("objects")
    if not isinstance(objects, dict) or not objects:
        raise RuntimeError("no objects table")
    project_dir = os.path.dirname(os.path.dirname(os.path.realpath(pbx)))
    problems, local_refs = [], []
    for obj in objects.values():
        isa = obj.get("isa")
        if isa == "XCRemoteSwiftPackageReference":
            problems.append(
                "remote Swift package reference (" + str(obj.get("repositoryURL")) + ")"
            )
        elif isa == "XCLocalSwiftPackageReference":
            relative = obj.get("relativePath")
            if not relative:
                problems.append("local package reference without a relativePath")
                continue
            path = os.path.realpath(os.path.join(project_dir, relative))
            if inside(root, path):
                local_refs.append(path)
            else:
                problems.append("local package outside the repository (" + path + ")")
    return problems, local_refs


def main():
    root = os.path.realpath(
        sys.argv[1]
        if len(sys.argv) > 1
        else os.path.join(os.path.dirname(__file__), "..")
    )
    failed = False

    def report(label, problems):
        nonlocal failed
        if problems:
            failed = True
            for problem in problems:
                print(
                    "error: "
                    + label
                    + ": "
                    + problem
                    + "; review its license and update this guard",
                    file=sys.stderr,
                )
        else:
            print("ok: " + label)

    try:
        manifests, projects, versioned = discover(root)
    except OSError as err:
        print("error: could not scan the repository: " + str(err), file=sys.stderr)
        return 1

    for path in versioned:
        report(
            os.path.relpath(path, root),
            ["version-specific manifest not covered by this guard"],
        )

    queue = [os.path.realpath(d) for d in manifests]
    for pbx in projects:
        label = os.path.relpath(pbx, root)
        try:
            problems, refs = check_project(root, pbx)
        except (OSError, RuntimeError, ValueError) as err:
            report(label, ["unreadable project (" + str(err) + ")"])
            continue
        report(label, problems)
        queue.extend(refs)

    seen = set()
    while queue:
        package_dir = queue.pop(0)
        if package_dir in seen:
            continue
        seen.add(package_dir)
        label = os.path.relpath(os.path.join(package_dir, "Package.swift"), root)
        if not os.path.isfile(os.path.join(package_dir, "Package.swift")):
            report(label, ["referenced local package has no Package.swift"])
            continue
        try:
            problems, refs = check_manifest(
                root, package_dir, dump_package(package_dir)
            )
        except (OSError, RuntimeError, ValueError) as err:
            report(label, ["unreadable manifest (" + str(err) + ")"])
            continue
        report(label, problems)
        queue.extend(refs)

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
