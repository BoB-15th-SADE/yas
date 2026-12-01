"""Prepare compiler evidence for a selected Maven reactor module."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import xml.etree.ElementTree as ET
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parents[2]
NS = {"m": "http://maven.apache.org/POM/4.0.0"}


def pom_value(pom, path, default=None):
    return pom.findtext("/".join(f"m:{part}" for part in path.split("/")), default, NS)


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def module_path(name):
    module = (ROOT / name).resolve()
    if not module.is_relative_to(ROOT) or not (module / "pom.xml").is_file():
        raise ValueError("Select a Maven module in this repository")
    return module


def java_version(module):
    version = os.getenv("SADE_JAVA_VERSION")
    for directory in dict.fromkeys((module, ROOT)):
        if version:
            break
        pom = ET.parse(directory / "pom.xml").getroot()
        version = pom_value(pom, "properties/java.version") or pom_value(pom, "properties/maven.compiler.release")
    if not version or not re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", version):
        raise ValueError("Declare java.version in the reactor POM or set SADE_JAVA_VERSION")
    return version


def resolved_jars(report):
    resolved = {}
    for line in report.read_text().splitlines():
        row = line.strip().partition(" -- module ")[0].split(":")
        if len(row) != 6 or row[2] != "jar" or row[4] not in ("compile", "runtime"):
            continue
        group, artifact, _, version, _, path = row
        file = Path(path.removesuffix(" (optional)"))
        if not file.is_absolute() or not file.is_file():
            raise ValueError(f"Resolved JAR is missing for {group}:{artifact}:{version}")
        gav = f"{group}:{artifact}:{version}"
        if gav in resolved and resolved[gav] != file:
            raise ValueError(f"Maven selected multiple JARs for {gav}")
        resolved[gav] = file
    return resolved


def reactor_projects(file):
    root = ET.parse(file).getroot()
    return [root] if root.tag.endswith("}project") else root.findall("m:project", NS)


def gav(project):
    return ":".join(pom_value(project, field) for field in ("groupId", "artifactId", "version"))


def reactor_dependency(project, binary, output):
    group, artifact, version = gav(project).split(":")
    root = Path(pom_value(project, "build/sourceDirectory")).resolve()
    sources = sorted(root.rglob("*.java")) if root.is_relative_to(ROOT) else []
    result = {"binary": {"path": str(binary.resolve()), "sha256": sha256(binary)}}
    if sources:
        archive_path = output / f"{group}-{artifact}-{version}-sources.jar"
        with ZipFile(archive_path, "x", ZIP_DEFLATED) as archive:
            for source in sources:
                archive.write(source, source.relative_to(root))
            archive.writestr(f"META-INF/maven/{group}/{artifact}/pom.properties",
                             f"groupId={group}\nartifactId={artifact}\nversion={version}\n")
        result["sources"] = {"path": str(archive_path.resolve()), "sha256": sha256(archive_path)}
    return result


def service_name(project, module):
    properties = module / "src/main/resources/application.properties"
    match = re.search(r"^\s*spring\.application\.name\s*[:=]\s*([^\s]+)", properties.read_text(), re.M
                      ) if properties.is_file() else None
    name = os.getenv("SADE_SERVICE") or (match[1] if match else pom_value(project, "artifactId"))
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name):
        raise ValueError("Set SADE_SERVICE to the service name reported by CodeScan")
    return name


def prepare(args, module):
    args.output_dir.mkdir(parents=True, exist_ok=True)
    projects = reactor_projects(args.effective_pom)
    selected = [project for project in projects
                if Path(pom_value(project, "build/sourceDirectory")).resolve() == module / "src/main/java"]
    if len(selected) != 1:
        raise ValueError("Expected one reactor project with standard module Java sources")
    project = selected[0]
    resolved = resolved_jars(args.resolved_jars)
    dependencies = {
        coordinate: reactor_dependency(dependency, resolved[coordinate], args.output_dir)
        for dependency in projects if (coordinate := gav(dependency)) in resolved and dependency is not project
    }

    approved = {}
    for directory, suffix in (("src/main/java", "*.java"), ("src/main/java", "*.kt"), ("src/main/kotlin", "*.kt")):
        for source in sorted((module / directory).rglob(suffix)):
            data = source.read_bytes()
            approved[source.relative_to(module).as_posix()] = {
                "source_sha256": hashlib.sha256(data).hexdigest(),
                "source_blob_hash": hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest(),
            }
    if not approved:
        raise ValueError("No module JVM sources were found")

    versions = args.toolchain.read_text()
    jdk = re.search(r"^Java version: ([^,\s]+)", versions, re.M)
    maven = re.search(r"Apache Maven ([^\s]+)", versions)
    spring = next((pom_value(plugin, "version") for plugin in project.findall("m:build/m:plugins/m:plugin", NS)
                   if pom_value(plugin, "artifactId") == "spring-boot-maven-plugin"), None)
    if not jdk or not maven or not spring:
        raise ValueError("Could not determine the Java, Maven and Spring Boot versions")

    jar = Path(pom_value(project, "build/directory")) / (pom_value(project, "build/finalName") + ".jar")
    if not jar.resolve().is_relative_to(module):
        raise ValueError("Expected the packaged Maven JAR in the selected module")
    repo = os.environ["GITHUB_REPOSITORY"]
    approval = {
        "repo": repo,
        "branch": os.environ["GITHUB_REF_NAME"],
        "scan_root": None,
        "build": {"repository_id": f"github.com/{repo.lower()}", "commit": os.environ["GITHUB_SHA"],
                  "module": module.relative_to(ROOT).as_posix(),
                  "build_id": f"{os.environ['GITHUB_RUN_ID']}-{os.environ['GITHUB_RUN_ATTEMPT']}",
                  "artifact_sha256": None},
        "source_manifest_scope": "module-jvm-main-v1",
        "approved_sources": approved,
        "approved_dependencies": dependencies,
        "toolchain": {"jdk": jdk[1], "spring_boot": spring, "build_tool": {"name": "maven", "version": maven[1]}},
    }
    (args.output_dir / "approval.json").write_text(json.dumps(approval, separators=(",", ":")))
    (args.output_dir / "resolved-gavs.json").write_text(json.dumps(sorted(resolved), separators=(",", ":")))
    print(f"service={service_name(project, module)}")
    print(f"jar={jar.resolve().relative_to(ROOT).as_posix()}")


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    describe = commands.add_parser("describe")
    capture = commands.add_parser("prepare")
    for command in (describe, capture):
        command.add_argument("--module", required=True)
    capture.add_argument("--effective-pom", type=Path, required=True)
    capture.add_argument("--resolved-jars", type=Path, required=True)
    capture.add_argument("--toolchain", type=Path, required=True)
    capture.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()

    module = module_path(args.module)
    if args.command == "describe":
        name = module.relative_to(ROOT).as_posix()
        if any(not re.fullmatch(r"[A-Za-z0-9_.-]+", part) for part in name.split("/")):
            raise ValueError("Expected a Maven module path without whitespace or control characters")
        print(f"module={name}")
        print(f"java={java_version(module)}")
    else:
        prepare(args, module)


if __name__ == "__main__":
    main()
