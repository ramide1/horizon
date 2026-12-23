#!/bin/bash

# Horizon (Minecraft: Java Edition 26.4 in Rust) - PortMaster launcher
# for R36S-class aarch64 handhelds (ArkOS / JELOS / ROCKNIX + PortMaster).
#
# Native aarch64 build: no emulator or VM runtime. With no X11/Wayland the
# game draws straight to the DRM screen through its KMS backend (the R36H
# port's path, third_party/winit + wgpu-hal); otherwise the weston_pkg
# runtime provides the headless compositor the client window renders into.
# WINIT_KMS=1 forces KMS, WINIT_KMS=0 the Weston path.
# Asset payload: assets.zip is read directly by the engine
# (--resources <zip>: entries stream from the archive, only the
# registry tables are extracted to the cache on first run). Failing
# that, assets.squashfs is loop-mounted read-only at
# .horizon-client/26.4/; failing that, assets.zip is extracted there
# (set HORIZON_ASSETS_EXTRACT=1 to force the extraction path). Saves,
# config and home also live in the port folder: back it up to keep
# your worlds. Build payloads with ports/r36s/create-assets-zip.sh.
#
# Optional tweaks: create horizon.env in the port folder (horizon/, next to
# the game files on the device) to override the environment: HORIZON_RENDER_DISTANCE
# (default 6), WGPU_BACKEND (default gl), WINIT_KMS (1 = KMS screen, 0 = Weston),
# WINIT_KMS_DEVICE/WINIT_KMS_SIZE, MEMORY_786 (0 leaves the DDR clock alone), and
# any HORIZON_DEBUG_* the engine reads.
# Create server.txt in the port folder with a server address
# (host or host:port) to quick-join it on launch.

XDG_DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}

if [ -d "/opt/system/Tools/PortMaster/" ]; then
  controlfolder="/opt/system/Tools/PortMaster"
elif [ -d "/opt/tools/PortMaster/" ]; then
  controlfolder="/opt/tools/PortMaster"
elif [ -d "$XDG_DATA_HOME/PortMaster/" ]; then
  controlfolder="$XDG_DATA_HOME/PortMaster"
else
  controlfolder="/roms/ports/PortMaster"
fi

source $controlfolder/control.txt
[ -f "${controlfolder}/mod_${CFW_NAME}.txt" ] && source "${controlfolder}/mod_${CFW_NAME}.txt"
get_controls

GAMEDIR="/$directory/ports/horizon"
cd "$GAMEDIR" || exit 1

# Uncomment the following file to log the output, for debugging purpose
> "$GAMEDIR/Launcherlog.txt" && exec > >(tee "$GAMEDIR/Launcherlog.txt") 2>&1

# Optional user overrides (render distance, wgpu backend, ...). Exported so
# every variable reaches the game process, not only the ones this script
# expands itself (`HORIZON_DEBUG_ATLAS=1` without export would stay here).
if [ -f "$GAMEDIR/horizon.env" ]; then
  set -a
  source "$GAMEDIR/horizon.env"
  set +a
  # What reached the game, so a Launcherlog says whether a test variable
  # (HORIZON_DEBUG_ATLAS, a backend override...) was actually applied.
  export -p | grep -E 'declare -x (HORIZON_|WGPU_)' || true
fi

# --- System tuning while the game runs (adapted from the R36H port) -------
# CPU/GPU governors to performance, DDR locked at 786 MHz (the console's
# table maximum; MEMORY_786=0 leaves it), more zram if there is no swap and
# swappiness 100. Everything is put back on exit.
GOVS="$(ls /sys/devices/system/cpu/cpufreq/policy*/scaling_governor 2>/dev/null) $(ls -d /sys/class/devfreq/*gpu* /sys/class/devfreq/dmc 2>/dev/null | sed 's|$|/governor|')"
OLD_GOVS=""
for f in $GOVS; do
  OLD_GOVS="$OLD_GOVS $f=$(cat "$f" 2>/dev/null)"
  echo performance | $ESUDO tee "$f" >/dev/null 2>&1
done
DMC=/sys/class/devfreq/dmc
OLD_DMC=""
if [ -d "$DMC" ] && [ "${MEMORY_786:-1}" = 1 ] && grep -qw 786000000 "$DMC/available_frequencies" 2>/dev/null; then
  OLD_DMC="$DMC/min_freq=$(cat "$DMC/min_freq" 2>/dev/null) $DMC/max_freq=$(cat "$DMC/max_freq" 2>/dev/null)"
  echo 786000000 | $ESUDO tee "$DMC/max_freq" >/dev/null 2>&1
  echo 786000000 | $ESUDO tee "$DMC/min_freq" >/dev/null 2>&1
fi
OLD_SWAPPINESS=$(cat /proc/sys/vm/swappiness 2>/dev/null)
if ! awk 'NR>1{found=1} END{exit !found}' /proc/swaps; then
  [ -x /usr/local/bin/zram_autostart.sh ] && $ESUDO /usr/local/bin/zram_autostart.sh >/dev/null 2>&1
  if ! awk 'NR>1{found=1} END{exit !found}' /proc/swaps; then
    $ESUDO modprobe zram num_devices=1 2>/dev/null
    $ESUDO swapoff /dev/zram0 2>/dev/null
    echo 1 | $ESUDO tee /sys/block/zram0/reset >/dev/null 2>&1
    echo lz4 | $ESUDO tee /sys/block/zram0/comp_algorithm >/dev/null 2>&1
    echo 768M | $ESUDO tee /sys/block/zram0/disksize >/dev/null 2>&1
    $ESUDO mkswap /dev/zram0 >/dev/null 2>&1
    $ESUDO swapon -p 5 /dev/zram0 2>/dev/null
  fi
fi
[ -n "$OLD_SWAPPINESS" ] && echo 100 | $ESUDO tee /proc/sys/vm/swappiness >/dev/null 2>&1
restore_perf() {
  for p in $OLD_GOVS $OLD_DMC; do echo "${p#*=}" | $ESUDO tee "${p%%=*}" >/dev/null 2>&1; done
  [ -n "$OLD_SWAPPINESS" ] && echo "$OLD_SWAPPINESS" | $ESUDO tee /proc/sys/vm/swappiness >/dev/null 2>&1
  return 0
}
trap restore_perf EXIT

# --- Display path ---------------------------------------------------------
# KMS: the game draws straight to the screen of a DRM device (no X11, no
# compositor). That is how the R36H port runs and what this port uses when
# nothing provides a window system. WINIT_KMS=1 forces KMS, WINIT_KMS=0 the
# Weston path below; WINIT_KMS_DEVICE names the DRM device (default
# /dev/dri/card0) and WINIT_KMS_SIZE=WxH overrides the size read from sysfs.
KMS=${WINIT_KMS:-}
if [ -z "$KMS" ]; then
  if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] && [ -e "${WINIT_KMS_DEVICE:-/dev/dri/card0}" ]; then
    KMS=1
  else
    KMS=0
  fi
fi
echo "display: $([ "$KMS" = 1 ] && echo 'KMS (no X11/Wayland)' || echo 'Weston headless')"

if [ "$KMS" != 1 ]; then

if [ "$CFW_NAME" = "ROCKNIX" ] && command -v swaymsg >/dev/null 2>&1; then
  swaymsg seat seat0 hide_cursor 0 2>/dev/null || true
fi

# Mount the Weston runtime (headless compositor for the game window).
weston_dir=/tmp/weston
$ESUDO mkdir -p "${weston_dir}"
weston_runtime="weston_pkg_0.2"
# Current HarbourMaster registers runtimes with an arch suffix
# (weston_pkg_0.2.aarch64.squashfs); the plain name is unknown to it and
# runtime_check with the plain name fails. Same dance as the
# minecraftjava port: rename the arch-suffixed file to the plain name
# so the mount below finds it without asking HarbourMaster at all.
normalize_weston_runtime() {
  if [ -f "$controlfolder/libs/${weston_runtime}.aarch64.squashfs" ]; then
    mv "$controlfolder/libs/${weston_runtime}.aarch64.squashfs" "$controlfolder/libs/${weston_runtime}.squashfs"
  fi
}
normalize_weston_runtime
# Resolution order: PortMaster libs, the copy bundled in this port
# (package-portmaster.sh stages it: some HarbourMaster builds know
# neither runtime name — empty remote registry when offline — so the
# port must not depend on runtime_check succeeding), other known libs
# locations, and only then a HarbourMaster download.
WESTON_SQUASHFS=""
if [ -f "$controlfolder/libs/${weston_runtime}.squashfs" ]; then
  WESTON_SQUASHFS="$controlfolder/libs/${weston_runtime}.squashfs"
elif [ -f "$GAMEDIR/${weston_runtime}.squashfs" ]; then
  WESTON_SQUASHFS="$GAMEDIR/${weston_runtime}.squashfs"
else
  for d in /roms/tools/PortMaster/libs /roms/ports/PortMaster/libs \
           /opt/tools/PortMaster/libs "${XDG_DATA_HOME}/PortMaster/libs"; do
    for f in "$d/${weston_runtime}.squashfs" "$d/${weston_runtime}.aarch64.squashfs"; do
      if [ -f "$f" ]; then
        WESTON_SQUASHFS="$f"
        break 2
      fi
    done
  done
fi
if [ -z "$WESTON_SQUASHFS" ]; then
  if [ ! -f "$controlfolder/harbourmaster" ]; then
    pm_message "This port requires the latest PortMaster to run, please go to https://portmaster.games/ for more info."
    sleep 5
    exit 1
  fi
  # Ask for the arch-suffixed name first (current registry), then the
  # plain name (older HarbourMaster builds), renaming after each try.
  $ESUDO $controlfolder/harbourmaster --quiet --no-check runtime_check "${weston_runtime}.aarch64.squashfs"
  normalize_weston_runtime
  if [ ! -f "$controlfolder/libs/${weston_runtime}.squashfs" ]; then
    $ESUDO $controlfolder/harbourmaster --quiet --no-check runtime_check "${weston_runtime}.squashfs"
    normalize_weston_runtime
  fi
  [ -f "$controlfolder/libs/${weston_runtime}.squashfs" ] && \
    WESTON_SQUASHFS="$controlfolder/libs/${weston_runtime}.squashfs"
fi
echo "PortMaster libs: $(ls "$controlfolder/libs" 2>/dev/null | tr '\n' ' ')"
echo "Weston runtime source: ${WESTON_SQUASHFS:-<none>}"
if [ -z "$WESTON_SQUASHFS" ]; then
  pm_message "The weston_pkg_0.2 runtime is missing (see Launcherlog.txt). Connect the device to the internet and launch the port again, or install the runtime through the PortMaster app."
  sleep 5
  exit 1
fi
if [[ "$PM_CAN_MOUNT" != "N" ]]; then
    $ESUDO umount "${weston_dir}" 2>/dev/null
fi
$ESUDO mount "$WESTON_SQUASHFS" "${weston_dir}"
# Fail loudly here instead of dying seconds later on a missing
# westonwrap.sh (which looks like an instant crash back to the menu).
if [ ! -f "${weston_dir}/westonwrap.sh" ]; then
  pm_message "The weston_pkg_0.2 runtime is missing or failed to mount (see Launcherlog.txt). Connect the device to the internet and launch the port again, or install the runtime through the PortMaster app."
  sleep 5
  exit 1
fi
fi  # KMS: no Weston runtime to mount

# Bundled aarch64 shared libraries (package-portmaster.sh) reach the app
# through WRAPPED_LIBRARY_PATH at the westonwrap invocation below. A plain
# LD_LIBRARY_PATH on the wrapped command would clobber westonwrap's own
# $gllib_path prefix (the gl4es libGL in gl4es_glxpass/); libcrusty then
# resolves its libGL.so.1 against the system Mesa and dies on the missing
# gl4es_GetProcAddress symbol (seen in the R36S Launcherlog).

# Asset payload, in preference order: assets.zip read directly by the
# engine, then assets.squashfs mounted read-only, then assets.zip
# extracted to .horizon-client/26.4/ (HORIZON_ASSETS_EXTRACT=1 forces
# the extraction path). Only the first two avoid the extraction copy.
ASSETS_DIR="$GAMEDIR/.horizon-client/26.4"
RESOURCES_PATH="$ASSETS_DIR"
SQUASHFS_MOUNTED=0
if [ -f "$GAMEDIR/assets.zip" ] && [ "${HORIZON_ASSETS_EXTRACT:-0}" != "1" ]; then
  RESOURCES_PATH="$GAMEDIR/assets.zip"
  echo "Reading assets directly from assets.zip (no extraction)"
elif [ ! -f "$ASSETS_DIR/registries.json" ] && [ -f "$GAMEDIR/assets.squashfs" ]; then
  mkdir -p "$ASSETS_DIR"
  if $ESUDO mount -t squashfs -o loop,ro "$GAMEDIR/assets.squashfs" "$ASSETS_DIR" 2>/dev/null && [ -f "$ASSETS_DIR/registries.json" ]; then
    SQUASHFS_MOUNTED=1
    echo "Mounted assets.squashfs on $ASSETS_DIR (no extraction)"
  else
    $ESUDO umount "$ASSETS_DIR" 2>/dev/null
    rmdir "$ASSETS_DIR" 2>/dev/null || true
    echo "assets.squashfs mount failed; falling back to assets.zip extraction"
  fi
fi
if [ "$RESOURCES_PATH" = "$ASSETS_DIR" ] && [ ! -f "$ASSETS_DIR/registries.json" ] && [ "$SQUASHFS_MOUNTED" != "1" ]; then
  if [ ! -f "$GAMEDIR/assets.zip" ]; then
    pm_message "assets.zip/assets.squashfs is missing. Generate it on your PC with ports/r36s/create-assets-zip.sh and copy it into the horizon port folder."
    sleep 5
    exit 1
  fi
  echo "Extracting assets.zip (first run, this can take a few minutes)..."
  mkdir -p "$ASSETS_DIR.tmp"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q -o "$GAMEDIR/assets.zip" -d "$ASSETS_DIR.tmp"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$GAMEDIR/assets.zip" "$ASSETS_DIR.tmp"
  elif command -v busybox >/dev/null 2>&1; then
    busybox unzip -q -o "$GAMEDIR/assets.zip" -d "$ASSETS_DIR.tmp"
  else
    pm_message "assets.zip extraction needs unzip, python3 or busybox on this firmware."
    sleep 5
    exit 1
  fi
  if [ ! -f "$ASSETS_DIR.tmp/registries.json" ]; then
    pm_message "assets.zip looks wrong: registries.json missing at its root."
    sleep 5
    exit 1
  fi
  rm -rf "$ASSETS_DIR"
  mv "$ASSETS_DIR.tmp" "$ASSETS_DIR"
fi

mkdir -p "$GAMEDIR/saves" "$GAMEDIR/home"

# VSync off for this port: with vsync on the surface runs Fifo, and under
# the headless compositor/Xwayland-sw present path that stalls after the
# first frames (title panorama freezes on the first presented frame,
# Launcherlog). With vsync off the renderer picks Immediate/Mailbox when
# the EGL offers it. Seeded when options.txt is absent, forced when present.
# The accessibility onboarding screen (the first screen a fresh install shows)
# draws nothing but the panorama on this port and looks like a hang, so it is
# skipped: the title menu shows instead, and its options stay in
# Options > Accessibility. Forced off like the vsync above.
if [ -f "$GAMEDIR/options.txt" ]; then
  sed -i 's/^enableVsync:true/enableVsync:false/' "$GAMEDIR/options.txt" 2>/dev/null || true
  if grep -q '^onboardAccessibility:' "$GAMEDIR/options.txt"; then
    sed -i 's/^onboardAccessibility:.*/onboardAccessibility:false/' "$GAMEDIR/options.txt" 2>/dev/null || true
  else
    printf 'onboardAccessibility:false\n' >> "$GAMEDIR/options.txt"
  fi
else
  printf 'enableVsync:false\nonboardAccessibility:false\n' > "$GAMEDIR/options.txt"
fi

# Present mode Immediate (with the vsync off above), forced in
# horizon-graphics.txt (beside options.txt) like the vsync above: the
# GL backend here offers no Mailbox (falls back to Fifo, whose presents
# stall headless). Immediate segfaulted under crusty_x11egl at the title
# renderer rebuild (EGL BAD_CONTEXT, exit 139) even with the client's
# skip-reconfigure-on-handover in place: the first frame is always
# submitted on the window thread, and the crash is the first present
# from Horizon's submit thread (the title frame of the rebuilt
# renderer) — crusty's EGL/SDL swap is main-thread affine. Hence
# HORIZON_SUBMIT_THREAD=0 below (override in horizon.env to test).
GRAPHICS_FILE="$GAMEDIR/horizon-graphics.txt"
if [ -f "$GRAPHICS_FILE" ]; then
  if grep -q '^presentMode:' "$GRAPHICS_FILE"; then
    sed -i 's/^presentMode:.*/presentMode:immediate/' "$GRAPHICS_FILE"
  else
    printf 'presentMode:immediate\n' >> "$GRAPHICS_FILE"
  fi
else
  printf 'presentMode:immediate\n' > "$GRAPHICS_FILE"
fi

# Keyboard/mouse translation for inventory and menus (the gamepad itself
# is read natively through evdev when the controllers feature is built in).
if [ -n "${GPTOKEYB:-}" ] && [ -f "$GAMEDIR/horizon.gptk" ]; then
  $GPTOKEYB "horizon.${DEVICE_ARCH}" -c "$GAMEDIR/horizon.gptk" &
fi

# Optional quick-join: server.txt in the port folder, like the
# minecraftjava reference port (host or host:port, one line).
SERVER_ARGS=()
if [ -s "$GAMEDIR/server.txt" ]; then
  SERVER_ARGS=(--server "$(tr -d '\r\n' < "$GAMEDIR/server.txt")")
fi

# Optional offline player name: first line of player.txt in the port folder
# (3-16 chars, letters/digits/underscore), passed as --name. Without it the
# game keeps the name in horizon-player.txt next to options.txt (generated
# on first run; edit "name:..." there to change it instead).
NAME_ARGS=()
if [ -s "$GAMEDIR/player.txt" ]; then
  PLAYER_NAME="$(head -n 1 "$GAMEDIR/player.txt" | tr -d '\r\n')"
  case "$PLAYER_NAME" in
    *[!A-Za-z0-9_]*|"")
      echo "WARNING: player.txt has no valid name (3-16 letters/digits/underscore), ignoring it"
      ;;
    *)
      if [ "${#PLAYER_NAME}" -ge 3 ] && [ "${#PLAYER_NAME}" -le 16 ]; then
        NAME_ARGS=(--name "$PLAYER_NAME")
        echo "Player name: $PLAYER_NAME (from player.txt)"
      else
        echo "WARNING: player.txt name must be 3-16 chars, ignoring it"
      fi
      ;;
  esac
fi

# Optional Microsoft sign-in without a launcher on the device: copy a fresh
# session file minted on a PC (horizon-launcher account session <name>
# prints its path) to session.json in the port folder and launch promptly.
# The game reads it once and deletes it, and refuses stale files, so mint
# it right before copying. Takes precedence over --name/player.txt.
SESSION_ARGS=()
if [ -f "$GAMEDIR/session.json" ]; then
  SESSION_ARGS=(--session-file "$GAMEDIR/session.json")
  echo "Using Microsoft session from session.json (the game deletes it after reading)"
fi

# Run from the game directory: saves, options.txt and the generated
# player name land in $GAMEDIR; logs/crash reports go to --home.
# crusty_x11egl: our client creates its GL context through EGL (wgpu GL),
# not GLX like the LWJGL/SDL ports that use crusty_glx_gl4es. Modes tried on
# device: crusty_glx_gl4es, crusty_egl15compat and system never created a
# surface ("Failed to create surface for any enabled backend", exit 1);
# crusty_x11egl is the only one that creates surfaces and presents.
# WAYLAND_DISPLAY is cleared for the app so winit takes the X11 path
# (our build links x11rb, no libwayland). Graphics is pinned to OpenGL:
# RK3326/Mali-G31 firmwares ship no Vulkan ICD, and probing Vulkan aborts
# the process inside the loader (SIGABRT) before the renderer's
# Vulkan->GL fallback can catch an Err (seen in the R36S Launcherlog).
# WRAPPED_LIBRARY_PATH is the
# westonwrap channel for our bundled libs (plain LD_LIBRARY_PATH in the
# outer env would be replaced by crusty's own paths).
# Common environment for both display paths: OpenGL (the Mali has no Vulkan
# ICD), the launcher-picked values and every optional debug variable the
# horizon.env may have set.
GAME_ENV=(
  "HORIZON_GRAPHICS_API=opengl" "WGPU_BACKEND=${WGPU_BACKEND:-gl}"
  "HORIZON_HOME=$GAMEDIR/home"
  "HORIZON_SUBMIT_THREAD=${HORIZON_SUBMIT_THREAD:-0}"
)
for v in HORIZON_DEBUG_ATLAS HORIZON_DEBUG_HUD HORIZON_DEBUG_HUD_WHITE HORIZON_DEBUG_HUD_READBACK \
         HORIZON_DEBUG_HUD_NO_COVERAGE HORIZON_DEBUG_HUD_ATLAS_DUMP HORIZON_DEBUG_SHOT_DIR \
         HORIZON_DEBUG_SHOT_SECONDS HORIZON_NO_AUDIO; do
  [ -n "${!v:-}" ] && GAME_ENV+=("$v=${!v}")
done
GAME_ARGS=(
  --resources "$RESOURCES_PATH" --game-dir "$GAMEDIR" --home "$GAMEDIR/home"
  --width 720 --height 720 --render-distance "${HORIZON_RENDER_DISTANCE:-6}"
  "${SERVER_ARGS[@]}" "${NAME_ARGS[@]}" "${SESSION_ARGS[@]}" --fullscreen
)

if [ "$KMS" = 1 ]; then
  echo "Launch: KMS on ${WINIT_KMS_DEVICE:-/dev/dri/card0} (no X11/Wayland)"
  KMS_ENV=(WINIT_KMS=1)
  [ -n "${WINIT_KMS_SIZE:-}" ] && KMS_ENV+=("WINIT_KMS_SIZE=$WINIT_KMS_SIZE")
  env "${GAME_ENV[@]}" "${KMS_ENV[@]}" ./horizon-client "${GAME_ARGS[@]}"
else
# Let gptokeyb create its virtual keyboard before weston enumerates input
# devices: weston configures them only at startup, and a device created after
# it is never seen (menus get no keyboard input). Wait for the device (up to
# 20 s) instead of a fixed delay, since gptokeyb's startup time varies.
for _ in $(seq 1 20); do
  grep -q "Fake Keyboard" /proc/bus/input/devices && break
  sleep 1
done
$ESUDO env CRUSTY_SHOW_CURSOR=1 WRAPPED_LIBRARY_PATH="$GAMEDIR/libs" $weston_dir/westonwrap.sh headless noop kiosk crusty_x11egl \
  env WAYLAND_DISPLAY= "${GAME_ENV[@]}" \
  ./horizon-client \
    "${GAME_ARGS[@]}"
fi

# Clean up after ourselves
[ -n "${GPTOKEYB:-}" ] && $ESUDO kill -9 $(pidof gptokeyb) 2>/dev/null
if [ "$SQUASHFS_MOUNTED" = "1" ]; then
  $ESUDO umount "$ASSETS_DIR" 2>/dev/null
fi
if [ "$KMS" != 1 ]; then
  $ESUDO $weston_dir/westonwrap.sh cleanup
  if [[ "$PM_CAN_MOUNT" != "N" ]]; then
      $ESUDO umount "${weston_dir}"
  fi
fi
pm_finish
