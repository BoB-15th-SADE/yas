"""Derive reusable Spring Boot evidence keys from a pinned Maven reactor tree."""

import argparse
import hashlib
import json
import re
import subprocess
import xml.etree.ElementTree as ET

from sade_ci_inputs import NS, pom_value


SHARED_INPUTS = {
    "pom.xml", "checkstyle", ".mvn", "mvnw", ".github/scripts", ".github/workflows/images.yml",
    ".github/sade-build-index.yml", ".github/workflows/sade-module-build.yaml",
    ".github/workflows/sade-module-image.yaml",
}
MODULE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
SHA = re.compile(r"[0-9a-f]{40}")


def git(*args):
    return subprocess.check_output(("git", *args))


def tree_at(commit):
    result = {}
    for record in git("ls-tree", "-rz", "-t", "--full-tree", commit).split(b"\0"):
        if not record:
            continue
        metadata, path = record.split(b"\t", 1)
        result[path.decode()] = metadata.split()[2].decode()
    return result


def pom_at(commit, path):
    return ET.fromstring(git("show", f"{commit}:{path}"))


def coordinates(pom):
    return (
        pom_value(pom, "groupId") or pom_value(pom, "parent/groupId"),
        pom_value(pom, "artifactId"),
    )


def dependency_modules(module, edges):
    found = set()
    pending = [module]
    while pending:
        current = pending.pop()
        if current not in found:
            found.add(current)
            pending.extend(edges[current] - found)
    return found


def build_index(commit):
    if not SHA.fullmatch(commit):
        raise ValueError("Expected the full checkout commit SHA")
    tree = tree_at(commit)
    parent = pom_at(commit, "pom.xml")
    projects = {}
    for entry in parent.findall("m:modules/m:module", NS):
        module = (entry.text or "").strip()
        if not MODULE_NAME.fullmatch(module) or module in projects:
            raise ValueError(f"Expected unique root-level Maven module: {module}")
        projects[module] = pom_at(commit, f"{module}/pom.xml")
    modules_by_coordinate = {coordinates(pom): module for module, pom in projects.items()}
    if len(modules_by_coordinate) != len(projects):
        raise ValueError("Duplicate Maven module coordinates")

    edges = {}
    group, _ = coordinates(parent)
    for module, pom in projects.items():
        deps = set()
        for item in pom.findall(".//m:dependencies/m:dependency", NS) + parent.findall("m:dependencies/m:dependency", NS):
            dep_group = pom_value(item, "groupId")
            if dep_group in {"${project.groupId}", "${pom.groupId}"}:
                dep_group = coordinates(pom)[0] or group
            dep = modules_by_coordinate.get((dep_group, pom_value(item, "artifactId")))
            if dep is not None and dep != module:
                deps.add(dep)
        edges[module] = deps

    modules = []
    for module, pom in sorted(projects.items()):
        if not any(pom_value(plugin, "artifactId") == "spring-boot-maven-plugin"
                   for plugin in pom.findall("m:build/m:plugins/m:plugin", NS)):
            continue
        inputs = sorted(SHARED_INPUTS | dependency_modules(module, edges))
        if len(inputs) > 40:
            raise ValueError(f"Too many build input paths for {module}")
        identity = {"module": module, "inputs": {path: tree.get(path) for path in inputs}}
        fingerprint = hashlib.sha256(json.dumps(
            identity, ensure_ascii=True, sort_keys=True, separators=(",", ":")
        ).encode()).hexdigest()
        modules.append({"module": module, "inputs": inputs, "fingerprint": fingerprint})
    if not 1 <= len(modules) <= 32:
        raise ValueError("Expected 1 to 32 Spring Boot reactor modules")
    return {"schema_version": 1, "modules": modules}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--commit", required=True)
    parser.add_argument("--module")
    args = parser.parse_args()
    index = build_index(args.commit)
    if args.module:
        for row in index["modules"]:
            if row["module"] == args.module:
                print(row["fingerprint"])
                return
        parser.error("The selected module is not in the Reactor build index")
    print(json.dumps(index, separators=(",", ":")))


if __name__ == "__main__":
    main()
