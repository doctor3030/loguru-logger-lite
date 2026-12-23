#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
python="$root/.venv/bin/python"
cd -- "$root"

# Keep previous releases in dist and only move in a fully checked pair.
mkdir -p dist
stage=$(mktemp -d "$root/dist/.build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

"$python" -I -m build --outdir "$stage"
shopt -s nullglob
wheels=("$stage"/*.whl)
sources=("$stage"/*.tar.gz)
if (( ${#wheels[@]} != 1 || ${#sources[@]} != 1 )); then
    printf 'Expected one wheel and one source distribution.\n' >&2
    exit 1
fi

"$python" -I -m twine check --strict "${wheels[0]}" "${sources[0]}"

# Test the installed wheel with the project dependencies, outside the source tree.
"$python" -I -m pip --disable-pip-version-check install --quiet --no-index --no-deps \
    --target "$stage/installed" "${wheels[0]}"
"$python" -I -B - "$stage/installed" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import loguru_logger_lite
from loguru_logger_lite import Logger, KafkaSinkOptions

if not Path(loguru_logger_lite.__file__).is_relative_to(sys.argv[1]):
    raise SystemExit("The import did not come from the built wheel.")
print("Wheel import passed.")
PY

mv -- "${wheels[0]}" "${sources[0]}" dist/
printf 'Build verified.\n  dist/%s\n  dist/%s\n' "${wheels[0]##*/}" "${sources[0]##*/}"
