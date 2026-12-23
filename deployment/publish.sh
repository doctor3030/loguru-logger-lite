#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
python="$root/.venv/bin/python"
cd -- "$root"

# Read the current release without executing setup.py or selecting older files in dist.
release=$("$python" -I -B - <<'PY'
import ast
import tarfile
import zipfile
from email.parser import BytesHeaderParser
from pathlib import Path

from packaging.utils import canonicalize_name
from packaging.version import Version

tree = ast.parse(Path("setup.py").read_text(encoding="utf-8"))
setup = next(node for node in ast.walk(tree) if isinstance(node, ast.Call)
             and isinstance(node.func, ast.Name) and node.func.id == "setup")
fields = {kw.arg: ast.literal_eval(kw.value) for kw in setup.keywords if kw.arg in ("name", "version")}
name = canonicalize_name(fields["name"], validate=True)
version = Version(fields["version"])
stem = f"{name.replace('-', '_')}-{version}"
dist = Path("dist")
wheels = list(dist.glob(f"{stem}-*.whl"))
sdist = dist / f"{stem}.tar.gz"
if len(wheels) != 1 or not sdist.is_file():
    raise SystemExit(f"Expected one wheel and one sdist for {name} {version}. Run ./deployment/build.sh first.")
wheel = wheels[0]

def verify(path, data):
    headers = BytesHeaderParser().parsebytes(data)
    if canonicalize_name(headers["Name"]) != name or Version(headers["Version"]) != version:
        raise SystemExit(f"Unexpected package name or version in {path}.")

with zipfile.ZipFile(wheel) as archive:
    verify(wheel, archive.read(f"{stem}.dist-info/METADATA"))
with tarfile.open(sdist, "r:gz") as archive:
    verify(sdist, archive.extractfile(f"{stem}/PKG-INFO").read())
print(name, version, wheel, sdist)
PY
)
read -r name version wheel sdist <<< "$release"
files=("$wheel" "$sdist")
checksums=$(sha256sum -- "${files[@]}")
"$python" -I -m twine check --strict "${files[@]}"

printf '\nPackage  %s\nVersion  %s\nTarget   PyPI\nFiles    %s\n         %s\n\n' "$name" "$version" "$wheel" "$sdist"
printf 'Are you sure you want to publish %s %s to PyPI? [y/N] ' "$name" "$version"
if ! read -r answer || [[ ${answer,,} != y && ${answer,,} != yes ]]; then
    printf 'Publication cancelled.\n'
    exit 0
fi

# Do not upload a replacement build if the files changed during confirmation.
sha256sum --check --status <<< "$checksums" || {
    printf 'Distribution files changed. Publication cancelled.\n' >&2
    exit 1
}
"$python" -I -m twine upload --repository-url https://upload.pypi.org/legacy/ "${files[@]}"
