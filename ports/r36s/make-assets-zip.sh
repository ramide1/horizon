#!/bin/bash
# Build assets.zip for the R36S port from YOUR OWN Minecraft files,
# the same way the Horizon launcher prepares its resources:
# the original (pinned) client jar + your launcher's asset store go
# through horizon-prepare, and the prepared folder is zipped.
#
# Nothing is downloaded and no Mojang file is committed: horizon-prepare
# refuses to fetch the game too. The resulting assets.zip is what the
# game loads on the handheld (the port script extracts it on first run and
# passes the folder via --resources). Sounds are included by default
# (--complete); pass --no-sounds for a smaller, silent zip.
#
# Usage:
#   ports/r36s/make-assets-zip.sh [options]
#
# Defaults auto-detect a Modrinth App install on this machine:
#   jar            ~/.local/share/ModrinthApp/meta/versions/26.4/26.4.jar
#   version json   .../meta/versions/26.4/26.4.json
#   assets store   ~/.local/share/ModrinthApp/meta/assets (indexes/+objects/)
#   libraries      ~/.local/share/ModrinthApp/meta/libraries
# For the official launcher pass --minecraft-dir instead (its folder
# with versions/ and assets/); --server-jar names the pinned server jar
# (prepare needs it unless your launcher layout lets the client jar
# stand in for the server side, e.g. Prism).
#
# Options:
#   --jar PATH           original pinned client jar
#   --server-jar PATH    pinned server jar (see above)
#   --assets-dir PATH    asset store with indexes/ and objects/
#   --version-json PATH  the version's JSON
#   --libraries-dir PATH Maven-layout libraries folder
#   --minecraft-dir PATH official launcher game directory
#   --java-home PATH     Java home for the preparer's exporters
#   --prepare-bin PATH   horizon-prepare binary (default: build it)
#   --output PATH        output path (default: ./assets.zip, or
#                        ./assets.squashfs with --squashfs)
#   --work-dir PATH      staging parent (default: mktemp -d)
#   --no-sounds          smaller payload without sounds (no --complete)
#   --squashfs           write a squashfs image instead of a zip: the
#                        launcher mounts it read-only on device, so the
#                        payload is never extracted (saves ~250 MB and
#                        the first-run extraction time). Needs
#                        mksquashfs (squashfs-tools); compressor is
#                        ${SQUASHFS_COMP:-xz} (zstd is faster to read
#                        where the device kernel supports it).
#   --keep-work          keep the staging folder (debugging)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MODRINTH="${HOME:-}/.local/share/ModrinthApp/meta"

CLIENT_JAR="" SERVER_JAR="" ASSETS_DIR="" VERSION_JSON=""
LIBRARIES_DIR="" MINECRAFT_DIR="" JAVA_HOME_ARG="" PREPARE_BIN=""
OUTPUT="./assets.zip" WORK_DIR="" SOUNDS=1 KEEP_WORK=0 SQUASHFS=0

if [ -f "$MODRINTH/versions/26.4/26.4.jar" ]; then
  CLIENT_JAR="$MODRINTH/versions/26.4/26.4.jar"
  VERSION_JSON="$MODRINTH/versions/26.4/26.4.json"
  ASSETS_DIR="$MODRINTH/assets"
  LIBRARIES_DIR="$MODRINTH/libraries"
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --jar) CLIENT_JAR="${2:?'--jar needs a path'}"; shift 2 ;;
    --server-jar) SERVER_JAR="${2:?'--server-jar needs a path'}"; shift 2 ;;
    --assets-dir) ASSETS_DIR="${2:?'--assets-dir needs a path'}"; shift 2 ;;
    --version-json) VERSION_JSON="${2:?'--version-json needs a path'}"; shift 2 ;;
    --libraries-dir) LIBRARIES_DIR="${2:?'--libraries-dir needs a path'}"; shift 2 ;;
    --minecraft-dir) MINECRAFT_DIR="${2:?'--minecraft-dir needs a path'}"; shift 2 ;;
    --java-home) JAVA_HOME_ARG="${2:?'--java-home needs a path'}"; shift 2 ;;
    --prepare-bin) PREPARE_BIN="${2:?'--prepare-bin needs a path'}"; shift 2 ;;
    --output) OUTPUT="${2:?'--output needs a path'}"; shift 2 ;;
    --work-dir) WORK_DIR="${2:?'--work-dir needs a path'}"; shift 2 ;;
    --no-sounds) SOUNDS=0; shift ;;
    --squashfs) SQUASHFS=1; shift ;;
    --keep-work) KEEP_WORK=1; shift ;;
    -h|--help) sed -n '2,45p' "$0"; exit 0 ;;
    *) echo "::error::unknown argument: $1 (try --help)" >&2; exit 2 ;;
  esac
done

err() { echo "::error::$*" >&2; exit 1; }

command -v python3 >/dev/null 2>&1 || err "python3 is required to write the zip"
command -v cargo >/dev/null 2>&1 || [ -n "$PREPARE_BIN" ] || \
  err "cargo is required to build horizon-prepare (or pass --prepare-bin)"

[ -f "$REPO_ROOT/research-lock.json" ] || \
  err "research-lock.json not found under $REPO_ROOT; run from a Horizon checkout"
[ -n "$CLIENT_JAR" ] || [ -n "$MINECRAFT_DIR" ] || \
  err "no client jar: pass --jar PATH or --minecraft-dir PATH (Modrinth default not found)"

# Build horizon-prepare unless the caller provided the binary.
if [ -z "$PREPARE_BIN" ]; then
  PREPARE_BIN="${HORIZON_PREPARE_BIN:-}"
fi
if [ -z "$PREPARE_BIN" ] || [ ! -x "$PREPARE_BIN" ]; then
  echo "Building horizon-prepare (cargo build --release -p horizon-prepare)..."
  (cd "$REPO_ROOT" && cargo build --release --locked -p horizon-prepare)
  TARGET_DIR="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
  case "$TARGET_DIR" in /*) ;; *) TARGET_DIR="$REPO_ROOT/$TARGET_DIR" ;; esac
  PREPARE_BIN="$TARGET_DIR/release/horizon-prepare"
fi
[ -x "$PREPARE_BIN" ] || err "horizon-prepare binary not executable: $PREPARE_BIN"

if [ -n "$WORK_DIR" ]; then
  mkdir -p "$WORK_DIR"
  WORK_DIR="$(cd "$WORK_DIR" && pwd)"
else
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/horizon-assets.XXXXXX")"
fi
STAGING="$WORK_DIR/26.4"

# Launchers rewrite the version JSON (Modrinth does); horizon-prepare only
# accepts Mojang's pinned manifest (research-lock.json manifest_sha1).
# Mirror the Horizon launcher: fetch the pinned manifest over the one we
# were handed when its SHA-1 differs. Metadata only -- no game files.
if [ -n "$VERSION_JSON" ] && [ -f "$VERSION_JSON" ]; then
  pin_info="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["minecraft"]; print(d["manifest_sha1"], d["version"])' "$REPO_ROOT/research-lock.json" 2>/dev/null || true)"
  pin_sha="${pin_info%% *}"
  pin_ver="${pin_info##* }"
  actual_sha="$(sha1sum "$VERSION_JSON" | cut -d' ' -f1)"
  if [ -n "$pin_sha" ] && [ "$pin_ver" != "$pin_sha" ] && [ "$actual_sha" != "$pin_sha" ]; then
    command -v curl >/dev/null 2>&1 || err "curl is required to fetch the pinned version manifest (or pass --version-json with Mojang's own)"
    echo "version JSON sha1 $actual_sha != pinned $pin_sha (launcher rewrite); fetching Mojang's pinned manifest"
    VERSION_JSON="$WORK_DIR/$pin_ver.json"
    curl -sSfL -o "$VERSION_JSON" "https://piston-meta.mojang.com/v1/packages/$pin_sha/$pin_ver.json"
    fetched_sha="$(sha1sum "$VERSION_JSON" | cut -d' ' -f1)"
    [ "$fetched_sha" = "$pin_sha" ] || err "downloaded manifest sha1 $fetched_sha != pinned $pin_sha"
  fi
fi

cleanup() {
  if [ "$KEEP_WORK" -ne 1 ]; then rm -rf "$WORK_DIR"; fi
}
trap cleanup EXIT

PREPARE_ARGS=(--prepare --root "$REPO_ROOT" --output "$STAGING")
[ "$SOUNDS" -eq 1 ] && PREPARE_ARGS+=(--complete)
[ -n "$CLIENT_JAR" ] && PREPARE_ARGS+=(--client-jar "$CLIENT_JAR")
[ -n "$SERVER_JAR" ] && PREPARE_ARGS+=(--server-jar "$SERVER_JAR")
[ -n "$VERSION_JSON" ] && PREPARE_ARGS+=(--version-json "$VERSION_JSON")
[ -n "$ASSETS_DIR" ] && PREPARE_ARGS+=(--assets-dir "$ASSETS_DIR")
[ -n "$LIBRARIES_DIR" ] && PREPARE_ARGS+=(--libraries-dir "$LIBRARIES_DIR")
[ -n "$MINECRAFT_DIR" ] && PREPARE_ARGS+=(--minecraft-dir "$MINECRAFT_DIR")
[ -n "$JAVA_HOME_ARG" ] && PREPARE_ARGS+=(--java-home "$JAVA_HOME_ARG")

echo "Preparing resources with horizon-prepare..."
"$PREPARE_BIN" "${PREPARE_ARGS[@]}"

echo "Verifying prepared resources (--check)..."
"$PREPARE_BIN" --check --root "$REPO_ROOT" --output "$STAGING"

[ -f "$STAGING/registries.json" ] || err "registries.json missing in prepared output"
[ -f "$STAGING/commands.json" ] || err "commands.json missing in prepared output"
if [ "$SOUNDS" -eq 1 ]; then
  sound_count="$(find "$STAGING/assets/minecraft/sounds" -type f 2>/dev/null | wc -l)"
  [ "$sound_count" -gt 0 ] || err "--complete ran but no sounds were copied; see prepare output above"
  echo "sounds: $sound_count files"
fi

mkdir -p "$(dirname "$OUTPUT")"
OUTPUT_ABS="$(cd "$(dirname "$OUTPUT")" && pwd)/$(basename "$OUTPUT")"
if [ "$SQUASHFS" -eq 1 ]; then
  command -v mksquashfs >/dev/null 2>&1 || err "mksquashfs not found: install squashfs-tools (pacman -S squashfs-tools / apt install squashfs-tools) or drop --squashfs"
  if [ "$OUTPUT" = "./assets.zip" ]; then
    OUTPUT="./assets.squashfs"
    OUTPUT_ABS="$(cd "$(dirname "$OUTPUT")" && pwd)/$(basename "$OUTPUT")"
  fi
fi

echo "Writing $OUTPUT_ABS ..."
if [ "$SQUASHFS" -eq 1 ]; then
  mksquashfs "$STAGING" "$OUTPUT_ABS" -comp "${SQUASHFS_COMP:-xz}" -b 1048576 -noappend
  echo "assets.squashfs written from $STAGING"
else
python3 - "$STAGING" "$OUTPUT_ABS" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for base, dirs, files in os.walk(src):
        dirs.sort()
        for name in sorted(files):
            full = os.path.join(base, name)
            z.write(full, os.path.relpath(full, src))
print("assets.zip entries written from", src)
PY
fi

ls -lh "$OUTPUT_ABS"
if command -v sha256sum >/dev/null 2>&1; then sha256sum "$OUTPUT_ABS"; fi
echo "Copy assets.zip into the horizon/ folder of the port on the device (next to the port script's game binary), then launch."
[ "$KEEP_WORK" -eq 1 ] && echo "staging kept at $WORK_DIR" || trap - EXIT
if [ "$KEEP_WORK" -ne 1 ]; then rm -rf "$WORK_DIR"; fi
