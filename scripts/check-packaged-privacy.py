"""Compare the built Mercury app's own privacy manifest with the reviewed plist."""

import argparse
import plistlib
from pathlib import Path


def read_manifest(path):
    try:
        return plistlib.loads(path.read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise SystemExit(f"Cannot read {path}: {error}") from error


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path, help="Path to a built Mercury.app")
app = parser.parse_args().app
if app.suffix != ".app" or not app.is_dir():
    parser.error("Expected a built .app directory")
source = Path(__file__).resolve().parents[1] / "Mercury/PrivacyInfo.xcprivacy"
resources = app / "Contents/Resources" if (app / "Contents").is_dir() else app
packaged = resources / source.name
if read_manifest(packaged) != read_manifest(source):
    raise SystemExit(f"{packaged} differs from {source}")
print(f"Verified {packaged}")
