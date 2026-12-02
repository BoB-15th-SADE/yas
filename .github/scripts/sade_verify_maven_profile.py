"""Exercise the local SADE change with the actual YAS Cart Maven build."""
import hashlib
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path
import xml.etree.ElementTree as ET

tool = Path(os.environ["PROFILE_TEST_TOOL"])
integration = tool / "deploy/integrations/spring"
sys.path.insert(0, str(integration))

from maven_evidence import NS, collect_maven


def main():
    repo = Path.cwd().resolve()
    module = repo / "cart"
    pom = module / "pom.xml"
    original = pom.read_bytes()
    for declared in (pom, repo / "pom.xml"):
        assert not any(profile.findtext("m:id", namespaces=NS) == "sade-ci"
                       for profile in ET.parse(declared).findall("m:profiles/m:profile", NS)), declared

    run_temp = Path(os.environ["RUNNER_TEMP"])
    bundle = Path(tempfile.mkdtemp(prefix="sade-yas-cart-profile-", dir=run_temp))
    work = Path(tempfile.mkdtemp(prefix="sade-yas-profile-check-", dir=run_temp))
    build_args = (repo, "cart", "cart", os.environ["GITHUB_SHA"], "sade-ci", True)
    report = work / "sade-build-evidence.json"

    project = ET.fromstring(original)
    ns = f"{{{NS['m']}}}"
    profiles = project.find("m:profiles", NS)
    if profiles is None:
        profiles = ET.SubElement(project, ns + "profiles")
    ET.SubElement(ET.SubElement(profiles, ns + "profile"), ns + "id").text = "sade-ci"
    ET.register_namespace("", NS["m"])
    try:
        pom.write_bytes(ET.tostring(project, encoding="utf-8", xml_declaration=True))
        try:
            collect_maven(*build_args, report, install_profile=True)
        except ValueError as exc:
            detail = str(exc)
            assert "Maven module 'cart' profile 'sade-ci'" in detail, detail
            assert "missing sade-javac-plugin in annotationProcessorPaths" in detail, detail
            assert "missing -Xplugin:SadeCiSymbols in compilerArgs" in detail, detail
            assert not report.exists()
            print(detail, flush=True)
        else:
            raise AssertionError("The incomplete profile unexpectedly produced compiler evidence")
    finally:
        pom.write_bytes(original)

    jar, _, compiler = collect_maven(*build_args, report, install_profile=True)
    assert pom.read_bytes() == original
    with jar.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    receipt = json.loads(compiler.read_text())
    assert receipt["build"]["artifact_sha256"] == digest
    assert receipt["build"]["commit"] == os.environ["GITHUB_SHA"]
    shutil.copyfile(jar, bundle / "app.jar")
    shutil.copyfile(compiler, bundle / "sade-ci-input.json")
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        print(f"bundle={bundle}", file=output)
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
        print("YAS Cart: incomplete profile diagnosed, missing profile installed and original POM restored.", file=summary)
        print(f"Cart JAR and compiler input SHA-256 match: {digest}", file=summary)


if __name__ == "__main__":
    main()
