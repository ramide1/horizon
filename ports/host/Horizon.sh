#!/bin/bash
# Desktop launcher for the native x86_64 build on this machine
# (tools/build-runtime.sh: release, target-cpu=native).
#
# Run it from anywhere:
#   ports/host/Horizon.sh [--fullscreen] [--world NAME] [game args...]
#
# Environment:
#   HORIZON_CLIENT_BIN   client binary (default: <repo>/target/release/
#                        horizon-client, falling back to the fast profile)
#   HORIZON_GAME_DIR     saves/options folder (default: ~/Games/Horizon)
#   HORIZON_RESOURCES    prepared resources folder or assets.zip
#                        (auto-detected otherwise, see below)
#   HORIZON_WIDTH / HORIZON_HEIGHT / HORIZON_RENDER_DISTANCE
#                        passed through when set
#   HORIZON_MSA_CLIENT_ID  your own Azure app id: enables the in-game
#                        Microsoft sign-in (Options > Account). Builds
#                        from source have none baked in by default, so
#                        the button stays greyed ("not configured in
#                        this build") until this is set at run time or
#                        was set when compiling (option_env!). Register
#                        your own app per docs/microsoft-account.md;
#                        never reuse another launcher's client id.
#
# Resources auto-detection, in order: $HORIZON_RESOURCES, assets.zip or
# assets.squashfs in the game dir, the launcher's prepared folder
# (<repo>/.local/horizon-client/26.4 or ~/.local/share/horizon/...),
# and the prepared zip left by the R36S packaging in dist/. Generating
# your own: ports/r36s/make-assets-zip.sh --output assets.zip and copy
# it into the game dir.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

BIN="${HORIZON_CLIENT_BIN:-}"
if [ -z "$BIN" ]; then
  if [ -x "$REPO_ROOT/target/release/horizon-client" ]; then
    BIN="$REPO_ROOT/target/release/horizon-client"
  elif [ -x "$REPO_ROOT/target/fast/horizon-client" ]; then
    BIN="$REPO_ROOT/target/fast/horizon-client"
  else
    echo "error: no client binary under $REPO_ROOT/target/{release,fast}/" >&2
    echo "build one first: tools/build-runtime.sh (native release) or tools/build-dev.sh (fast)" >&2
    exit 1
  fi
fi

GAME_DIR="${HORIZON_GAME_DIR:-$HOME/Games/Horizon}"
mkdir -p "$GAME_DIR"

RESOURCES="${HORIZON_RESOURCES:-}"
if [ -z "$RESOURCES" ]; then
  for candidate in \
    "$GAME_DIR/assets.squashfs" \
    "$GAME_DIR/assets.zip" \
    "$REPO_ROOT/.local/horizon-client/26.4" \
    "$HOME/.local/share/horizon/horizon-client/26.4" \
    "$REPO_ROOT/dist/horizon-portmaster-r36s/horizon/assets.zip"
  do
    if [ -e "$candidate" ]; then
      RESOURCES="$candidate"
      break
    fi
  done
fi
if [ -z "$RESOURCES" ]; then
  echo "error: no prepared resources found (looked in the game dir, the launcher folders and dist/)" >&2
  echo "generate one with: ports/r36s/make-assets-zip.sh --output \"$GAME_DIR/assets.zip\"" >&2
  echo "or point HORIZON_RESOURCES at a prepared folder/assets.zip" >&2
  exit 1
fi

ARGS=(--resources "$RESOURCES" --game-dir "$GAME_DIR" --home "$GAME_DIR/home")
[ -n "${HORIZON_WIDTH:-}" ] && ARGS+=(--width "$HORIZON_WIDTH")
[ -n "${HORIZON_HEIGHT:-}" ] && ARGS+=(--height "$HORIZON_HEIGHT")
[ -n "${HORIZON_RENDER_DISTANCE:-}" ] && ARGS+=(--render-distance "$HORIZON_RENDER_DISTANCE")

echo "Horizon (host): $BIN"
echo "  resources: $RESOURCES"
echo "  game dir:  $GAME_DIR"
exec "$BIN" "${ARGS[@]}" "$@"
