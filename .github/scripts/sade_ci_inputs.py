"""Prepare pinned CI inputs for the payment module's SADE compiler capture."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import xml.etree.ElementTree as ET
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parents[2]
MODULE = "payment"
LIBRARY = ("com.yas", "payment-paypal")


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def selected_gavs(tree):
    rows = []

    def visit(node):
        for child in node.get("children", []):
            if child.get("type") == "jar" and child.get("scope") not in {"test", "provided", "system"}:
                rows.append((child["groupId"], child["artifactId"], child["version"]))
            visit(child)

    visit(tree)
    return sorted(set(rows))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--first-scan", type=Path, required=True)
    parser.add_argument("--dependency-tree", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()

    first = json.loads(args.first_scan.read_text())["payload"]
    commit = os.environ["GITHUB_SHA"]
    if first["build"]["commit"] != commit or first["build"]["module"] != MODULE:
        raise ValueError("First scan does not match this commit and module")
    manifest = first["source_manifest_sha256"]
    if not re.fullmatch(r"[0-9a-f]{64}", manifest):
        raise ValueError("First scan has no valid source manifest")

    gavs = selected_gavs(json.loads(args.dependency_tree.read_text()))
    versions = [version for group, artifact, version in gavs if (group, artifact) == LIBRARY]
    if len(versions) != 1:
        raise ValueError("payment-paypal must be selected exactly once by Maven")
    version = versions[0]
    coordinate = f"{LIBRARY[0]}:{LIBRARY[1]}:{version}"
    binary = Path.home() / ".m2/repository/com/yas/payment-paypal" / version / f"payment-paypal-{version}.jar"
    if not binary.is_file():
        raise ValueError(f"Resolved binary is missing: {binary}")

    args.output_dir.mkdir(parents=True, exist_ok=True)
    sources = args.output_dir / "payment-paypal-sources.jar"
    with ZipFile(sources, "x", ZIP_DEFLATED) as archive:
        for source in sorted((ROOT / "payment-paypal/src/main/java").rglob("*.java")):
            archive.write(source, source.relative_to(ROOT / "payment-paypal/src/main/java"))
        archive.writestr("META-INF/maven/com.yas/payment-paypal/pom.properties",
                         f"groupId=com.yas\nartifactId=payment-paypal\nversion={version}\n")

    approved = {}
    for source in sorted((ROOT / MODULE / "src/main/java").rglob("*.java")):
        data = source.read_bytes()
        relative = source.relative_to(ROOT / MODULE).as_posix()
        approved[relative] = {
            "source_sha256": hashlib.sha256(data).hexdigest(),
            "source_blob_hash": hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest(),
        }
    if not approved:
        raise ValueError("No payment Java sources were found")

    ns = {"m": "http://maven.apache.org/POM/4.0.0"}
    spring = ET.parse(ROOT / "pom.xml").findtext("m:parent/m:version", namespaces=ns)
    wrapper = (ROOT / "payment/.mvn/wrapper/maven-wrapper.properties").read_text()
    maven = re.search(r"apache-maven/([0-9.]+)/", wrapper)
    if not spring or not maven:
        raise ValueError("Cannot identify the build toolchain")
    approval = {
        "repo": os.environ["GITHUB_REPOSITORY"],
        "branch": os.environ["GITHUB_REF_NAME"],
        "scan_root": MODULE,
        "build": {"repository_id": f"github.com/{os.environ['GITHUB_REPOSITORY'].lower()}",
                  "commit": commit, "module": MODULE,
                  "build_id": f"{os.environ['GITHUB_RUN_ID']}-{os.environ['GITHUB_RUN_ATTEMPT']}",
                  "artifact_sha256": None},
        "source_manifest_sha256": manifest,
        "approved_sources": approved,
        "approved_dependencies": {coordinate: {
            "binary": {"path": str(binary.resolve()), "sha256": sha256(binary)},
            "sources": {"path": str(sources.resolve()), "sha256": sha256(sources)},
        }},
        "toolchain": {"jdk": "25", "spring_boot": spring,
                      "build_tool": {"name": "maven", "version": maven.group(1)}},
    }
    (args.output_dir / "approval.json").write_text(json.dumps(approval, separators=(",", ":")))
    (args.output_dir / "resolved-gavs.json").write_text(
        json.dumps([":".join(gav) for gav in gavs], separators=(",", ":")))


if __name__ == "__main__":
    main()
