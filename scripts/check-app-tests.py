"""Check XcodeGen's committed MercuryTests Sources phase from the repo root."""

import json
from pathlib import Path
import subprocess


def test_sources(project):
    objects = project["objects"]
    root = objects[project["rootObject"]]
    target, = (objects[t] for t in root["targets"] if objects[t]["name"] == "MercuryTests")
    sources, = (objects[p] for p in target["buildPhases"]
                if objects[p]["isa"] == "PBXSourcesBuildPhase")
    refs = {objects[f]["fileRef"] for f in sources["files"]}

    # XcodeGen stores paths relative to the enclosing group. Display names
    # and references outside the target's Sources phase don't prove membership.
    def walk(key, directory):
        item = objects[key]
        if item["isa"] != "PBXGroup" and key not in refs:
            return
        if item["sourceTree"] == "SOURCE_ROOT":
            directory = Path()
        elif item["sourceTree"] != "<group>":
            raise ValueError(f"Unsupported source tree for {key}: {item['sourceTree']}")
        if key in refs:
            yield directory / item["path"]
        else:
            for child in item["children"]:
                yield from walk(child, directory / item.get("path", ""))

    return set(walk(root["mainGroup"], Path()))


if __name__ == "__main__":
    project = json.loads(subprocess.check_output([
        "plutil", "-convert", "json", "-o", "-", "Mercury.xcodeproj/project.pbxproj"
    ]))
    tests = set(Path("MercuryTests").rglob("*.swift"))
    if not tests:
        raise SystemExit("No Swift files found under MercuryTests")
    shared = Path("Packages/MercuryCore/Tests/GadgetCoreTests/RelayFakes.swift")
    missing = (tests | {shared}) - test_sources(project)
    for path in sorted(missing):
        print(f"::error file={path}::{path} is missing from MercuryTests Sources. Regenerate with XcodeGen.")
    if missing:
        raise SystemExit(1)
    print(f"Verified {len(tests)} app test files and the shared relay fixtures in MercuryTests Sources.")
