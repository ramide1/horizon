#!/bin/bash
# Interactive assets.zip builder for the R36S port.
#
# Asks for ONE input path and turns it into assets.zip automatically:
#   * a prepared folder (registries.json at its root) -> zipped as-is
#   * a launcher asset store (indexes/ + objects/, e.g. Modrinth's
#     meta/assets) -> full horizon-prepare pipeline via make-assets-zip.sh
#   * a game jar (.../versions/<v>/<v>.jar) -> the asset store, version
#     JSON and libraries are derived from the launcher layout around it
#     (Modrinth meta/, official ~/.minecraft, Prism .minecraft alike)
#   * a launcher root folder (contains versions/) -> same derivation
# Pressing Enter with no input auto-detects a Modrinth App install.
#
# The output defaults to <repo>/assets.zip. NOTHING is committed or
# uploaded: assets.zip is a Mojang-derived payload (your own game files,
# prepared) and must stay local — copy it to the device port folder by
# hand. The repo-root assets.zip path is excluded via .git/info/exclude.
#
# Usage:
#   ports/r36s/create-assets-zip.sh [--input PATH | --assets-dir PATH | --jar PATH] [--output PATH] [--squashfs]
# --squashfs writes a squashfs image instead of a zip (the launcher
# mounts it read-only; no extraction on device). Needs mksquashfs.
# With no flags it prompts interactively (reads from stdin, so piping
# the answers in also works).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEFAULT_OUTPUT="$REPO_ROOT/assets.zip"
MAKE_SCRIPT="$SCRIPT_DIR/make-assets-zip.sh"

INPUT="" JAR_ARG="" OUTPUT="" SQUASHFS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --input|--assets-dir) INPUT="${2:?'--input needs a path'}"; shift 2 ;;
    --jar) JAR_ARG="${2:?'--jar needs a path'}"; shift 2 ;;
    --output) OUTPUT="${2:?'--output needs a path'}"; shift 2 ;;
    --squashfs) SQUASHFS=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "::error::unknown argument: $1 (try --help)" >&2; exit 2 ;;
  esac
done

err() { echo "::error:: $*" >&2; exit 1; }

expand_tilde() {
  case "$1" in
    "~") printf '%s' "$HOME" ;;
    "~/"*) printf '%s/%s' "$HOME" "${1#~/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

ask() { # ask <prompt> ; sets REPLY_ANSWER
  printf '%s' "$1" >&2
  REPLY_ANSWER=""
  IFS= read -r REPLY_ANSWER || true
}

[ -n "$JAR_ARG" ] && INPUT="$JAR_ARG"

if [ -z "$INPUT" ]; then
  ask "Carpeta con los assets o jar del juego (Enter = auto-detectar Modrinth): "
  INPUT="$REPLY_ANSWER"
fi
if [ -z "$INPUT" ]; then
  INPUT="$HOME/.local/share/ModrinthApp/meta/assets"
  [ -d "$INPUT" ] || err "sin ruta y no se encontró el store de Modrinth en $INPUT (pasá --input o --jar)"
  echo "Usando el store de Modrinth: $INPUT" >&2
fi
INPUT="$(expand_tilde "$INPUT")"
[ -e "$INPUT" ] || err "no existe: $INPUT"
INPUT="$(cd "$(dirname "$INPUT")" && pwd)/$(basename "$INPUT")"

JAR_PATH="" VERSION_JSON="" LIBRARIES_DIR="" ASSETS_DIR="" MODE=""

resolve_launcher_root() { # $1 = meta/minecraft root candidate
  local root="$1"
  [ -d "$root/assets" ] && ASSETS_DIR="$root/assets"
  [ -d "$root/libraries" ] && LIBRARIES_DIR="$root/libraries"
  if [ -z "$JAR_PATH" ]; then
    for cand in "$root"/versions/26.4/26.4.jar "$root"/versions/*/26.4.jar; do
      [ -f "$cand" ] && JAR_PATH="$cand" && break
    done
    if [ -z "$JAR_PATH" ]; then
      JAR_PATH="$(ls "$root"/versions/*/*.jar 2>/dev/null | head -n 1 || true)"
    fi
  fi
  if [ -n "$JAR_PATH" ] && [ -z "$VERSION_JSON" ]; then
    cand_json="${JAR_PATH%.jar}.json"
    [ -f "$cand_json" ] && VERSION_JSON="$cand_json"
  fi
}

if [ -f "$INPUT" ]; then
  case "$INPUT" in
    *.jar)
      JAR_PATH="$INPUT"; MODE="store"
      jar_dir="$(dirname "$JAR_PATH")"
      versions_dir="$(dirname "$jar_dir")"
      if [ "$(basename "$versions_dir")" = "versions" ]; then
        resolve_launcher_root "$(dirname "$versions_dir")"
      fi
      ;;
    *) err "el archivo dado no es un .jar: $INPUT" ;;
  esac
elif [ -f "$INPUT/registries.json" ]; then
  MODE="prepared"
elif [ -d "$INPUT/indexes" ] && [ -d "$INPUT/objects" ]; then
  MODE="store"; ASSETS_DIR="$INPUT"
  # Modrinth layout: the store lives at <meta>/assets; derive the rest.
  case "$INPUT" in
    */assets) resolve_launcher_root "$(dirname "$INPUT")" ;;
  esac
elif [ -d "$INPUT/versions" ]; then
  MODE="store"
  resolve_launcher_root "$INPUT"
else
  err "no reconozco esa carpeta. Debe ser: una carpeta preparada (registries.json en la raíz), un store de assets (indexes/ + objects/), la raíz de un launcher (versions/) o un .jar."
fi

if [ "$MODE" = "store" ]; then
  [ -n "$ASSETS_DIR" ] || err "no encontré la carpeta de assets (indexes/ + objects/) junto a esa ruta; pasá --assets-dir explícito con make-assets-zip.sh"
  [ -d "$ASSETS_DIR/indexes" ] && [ -d "$ASSETS_DIR/objects" ] || err "asset store incompleto en $ASSETS_DIR (faltan indexes/ u objects/)"
fi

if [ "$SQUASHFS" -eq 1 ] && [ -z "$OUTPUT" ]; then
  DEFAULT_OUTPUT="$REPO_ROOT/assets.squashfs"
fi

if [ -z "$OUTPUT" ]; then
  ask "Destino del zip [$DEFAULT_OUTPUT]: "
  OUTPUT="$REPLY_ANSWER"
  [ -n "$OUTPUT" ] || OUTPUT="$DEFAULT_OUTPUT"
fi
OUTPUT="$(expand_tilde "$OUTPUT")"
mkdir -p "$(dirname "$OUTPUT")"
OUTPUT="$(cd "$(dirname "$OUTPUT")" && pwd)/$(basename "$OUTPUT")"

if [ -e "$OUTPUT" ]; then
  ask "Ya existe $OUTPUT — ¿sobrescribir? [s/N]: "
  case "$REPLY_ANSWER" in
    s|S|si|SI|sí|SÍ|y|Y) ;;
    *) err "abortado: $OUTPUT ya existe y no se sobrescribió" ;;
  esac
fi

verify_zip() {
  case "$OUTPUT" in
    *.squashfs)
      if command -v unsquashfs >/dev/null 2>&1; then
        list="$(unsquashfs -l "$OUTPUT" 2>/dev/null)" || err "no se pudo listar $OUTPUT (¿squashfs corrupto?)"
        printf '%s\n' "$list" | grep -q "registries.json" || err "assets.squashfs inválido: falta registries.json"
        n_sounds="$(printf '%s\n' "$list" | grep -c "/sounds/" || true)"
        echo "squashfs OK: registries.json presente, sounds: $n_sounds entradas"
      else
        echo "::warning::sin unsquashfs no puedo verificar el squashfs internamente" >&2
      fi
      return 0
      ;;
  esac
  python3 - "$OUTPUT" <<'PY'
import sys, zipfile
path = sys.argv[1]
z = zipfile.ZipFile(path)
n = z.namelist()
n_sounds = len([x for x in n if "/sounds/" in x])
print(f"zip OK: {len(n)} entradas, sounds: {n_sounds}, registries.json en raíz: {'registries.json' in n}")
if "registries.json" not in n:
    sys.exit("::error:: assets.zip inválido: falta registries.json en la raíz")
if "commands.json" not in n:
    print("::warning:: falta commands.json en la raíz (¿prepare sin --complete?)", file=sys.stderr)
PY
}

if [ "$MODE" = "prepared" ]; then
  if [ "$SQUASHFS" -eq 1 ]; then
    command -v mksquashfs >/dev/null 2>&1 || err "mksquashfs not found: install squashfs-tools (pacman -S squashfs-tools / apt install squashfs-tools) or drop --squashfs"
    echo "Modo carpeta preparada: creando squashfs desde $INPUT ..." >&2
    mksquashfs "$INPUT" "$OUTPUT" -comp "${SQUASHFS_COMP:-xz}" -b 1048576 -noappend >/dev/null
  else
    echo "Modo carpeta preparada: zipeando $INPUT ..." >&2
    python3 - "$INPUT" "$OUTPUT" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for base, dirs, files in os.walk(src):
        dirs.sort()
        for name in sorted(files):
            full = os.path.join(base, name)
            z.write(full, os.path.relpath(full, src))
PY
  fi
else
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/horizon-assets-interactive.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT

  # Server jar: candidate paths first, then download the pinned one
  # from the version JSON (metadata only; the prepare step needs it).
  SERVER_JAR=""
  for cand in "${HORIZON_SERVER_JAR:-}" "$REPO_ROOT/server-26.4.jar" \
              "${JAR_PATH:+$(dirname "$JAR_PATH")/server-26.4.jar}" \
              "$HOME/.local/share/ModrinthApp/meta/versions/26.4/server-26.4.jar"; do
    [ -n "$cand" ] && [ -f "$cand" ] && SERVER_JAR="$cand" && break
  done
  if [ -z "$SERVER_JAR" ]; then
    vjson="${VERSION_JSON:-$HOME/.local/share/ModrinthApp/meta/versions/26.4/26.4.json}"
    if [ -f "$vjson" ]; then
      url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["downloads"]["server"]["url"])' "$vjson" 2>/dev/null || true)"
      sha1="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["downloads"]["server"]["sha1"])' "$vjson" 2>/dev/null || true)"
      if [ -n "$url" ]; then
        echo "Descargando server jar pineado (lo usa horizon-prepare)..." >&2
        curl -sSfL -o "$WORK/server-26.4.jar" "$url"
        if [ -n "$sha1" ]; then
          actual="$(sha1sum "$WORK/server-26.4.jar" | cut -d' ' -f1)"
          [ "$actual" = "$sha1" ] || err "sha1 del server jar descargado no coincide ($actual != $sha1)"
        fi
        SERVER_JAR="$WORK/server-26.4.jar"
      fi
    fi
  fi
  [ -n "$SERVER_JAR" ] || err "no encontré server jar; dejá uno en $REPO_ROOT/server-26.4.jar o usá make-assets-zip.sh --server-jar"

  DELEGATE_ARGS=(--assets-dir "$ASSETS_DIR" --server-jar "$SERVER_JAR" --output "$OUTPUT" --work-dir "$WORK/staging")
  [ "$SQUASHFS" -eq 1 ] && DELEGATE_ARGS+=(--squashfs)
  [ -n "$JAR_PATH" ] && DELEGATE_ARGS+=(--jar "$JAR_PATH")
  [ -n "$VERSION_JSON" ] && DELEGATE_ARGS+=(--version-json "$VERSION_JSON")
  [ -n "$LIBRARIES_DIR" ] && DELEGATE_ARGS+=(--libraries-dir "$LIBRARIES_DIR")
  # Keep the prepare binary build out of the repo tree when needed:
  # make-assets-zip.sh honors CARGO_TARGET_DIR for its own build.
  if [ -z "${HORIZON_PREPARE_BIN:-}" ] && [ ! -x "/mnt/ssd2/horizon-target2/release/horizon-prepare" ] && [ ! -x "$REPO_ROOT/target/release/horizon-prepare" ]; then
    export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$WORK/cargo-target}"
  fi
  echo "Modo store/jar: corriendo make-assets-zip.sh (assets: $ASSETS_DIR)..." >&2
  "$MAKE_SCRIPT" "${DELEGATE_ARGS[@]}"
fi

verify_zip

if command -v sha256sum >/dev/null 2>&1; then
  echo "sha256: $(sha256sum "$OUTPUT" | cut -d' ' -f1)"
fi
ls -lh "$OUTPUT"
cat >&2 <<EOF

Listo: $OUTPUT
Es un payload derivado de Mojang: NO lo trackees ni lo subas a ningún repo
(quedó excluido en .git/info/exclude si es el assets.zip de la raíz).
Copialo a mano dentro de la carpeta horizon/ del port en el dispositivo,
junto al script del port.
EOF
