#!/bin/sh
set -eu

FLOW_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DIST_DIR="$FLOW_DIR/dist"
WIN_OUT="$DIST_DIR/win-publish"
OUT_ZIP="$DIST_DIR/LinkDesk-Windows-0.5.0.zip"

export HOME="${HOME:-/tmp/dotnet-home}"
export DOTNET_CLI_HOME="/tmp/dotnet-home"
export NUGET_PACKAGES="${NUGET_PACKAGES:-$HOME/.nuget/packages}"
export DOTNET_CLI_TELEMETRY_OPTOUT=1
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
DOTNET_BIN="${DOTNET_BIN:-$(command -v dotnet || echo "$HOME/.dotnet/dotnet")}"

mkdir -p "$DIST_DIR" "$DOTNET_CLI_HOME"
rm -rf "$WIN_OUT" "$OUT_ZIP"

"$DOTNET_BIN" publish "$FLOW_DIR/Windows/LinkDesk.csproj" \
    -c Release -r win-x64 --self-contained true \
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
    -o "$WIN_OUT"

python3 - "$WIN_OUT" "$OUT_ZIP" <<'PY'
from pathlib import Path
import sys, zipfile

src = Path(sys.argv[1])
out_zip = Path(sys.argv[2])
exe = src / "LinkDesk.exe"
assert exe.is_file(), "LinkDesk.exe missing"
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    zf.write(exe, "LinkDesk.exe")
print(f"LinkDesk Windows ready: {out_zip} ({exe.stat().st_size} bytes)")
PY

rm -rf "$WIN_OUT"
