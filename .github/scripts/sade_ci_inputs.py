"""Read the JDK settings used by YAS build jobs."""

import argparse
import os
from pathlib import Path
import re
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
NS = {"m": "http://maven.apache.org/POM/4.0.0"}


def pom_value(pom, path, default=None):
    return pom.findtext("/".join(f"m:{part}" for part in path.split("/")), default, NS)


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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("describe",))
    parser.add_argument("--module", required=True)
    args = parser.parse_args()
    module = module_path(args.module)
    name = module.relative_to(ROOT).as_posix()
    if any(not re.fullmatch(r"[A-Za-z0-9_.-]+", part) for part in name.split("/")):
        raise ValueError("Expected a Maven module path without whitespace or control characters")
    print(f"module={name}")
    print(f"java={java_version(module)}")


if __name__ == "__main__":
    main()
