# Horizon PortMaster port for R36S-class handhelds

A native aarch64 build of the Horizon client (Minecraft: Java Edition
26.4 in Rust) packaged as a [PortMaster](https://portmaster.games/) port
for RK3326 handhelds (R36S and classmates) running ArkOS/JELOS/ROCKNIX.

| File | What it is |
|---|---|
| `Minecraft - Java Edition (Horizon).sh` | PortMaster entry point (zip root). With no X11/Wayland it runs the client on the KMS screen (the R36H port's winit/wgpu-hal path); otherwise it mounts `weston_pkg` and runs under Weston. Extracts `assets.zip` on first run when it is not read directly. The Ports list shows this filename, so it carries the display name (a dash, not a colon: FAT SD cards reject `:`). |
| `horizon/port.json`, `gameinfo.xml`, `cover.png`, `horizon.gptk` | PortMaster manifest (also copied to the zip root next to the port script, where the games list reads the title from), frontend entry, cover art, gamepad→keys/mouse layer for menus. |
| `make-assets-zip.sh` | Builds `assets.zip` on your PC from your own jar + launcher assets (see below). |
| `create-assets-zip.sh` | Interactive wrapper: asks for an assets folder or game jar and builds `assets.zip`. |
| `package-portmaster.sh` | Stages binary + bundled libs + templates into the port zip. |

CI: `.github/workflows/build.yml` (job `build-portmaster-r36s`) cross-builds
the client and packages this port; `deploy_release.yml` rebuilds at a release
tag and attaches the zip. Verification there is structural (ELF arch, zip
contents, script syntax). **On-device runtime is a manual check** — see
“Limitations”.

## Display: KMS or Weston

On a device with no X11 or Wayland the game draws straight to the DRM screen
through the KMS backend vendored in `third_party/winit`, presenting with GBM
and page flips (`third_party/wgpu-hal`). `WINIT_KMS=1` forces it,
`WINIT_KMS=0` goes back to Weston (`weston_pkg` + crusty),
`WINIT_KMS_DEVICE` picks the DRM device and `WINIT_KMS_SIZE=WxH` overrides the
size read from sysfs. While the game runs the launcher also sets the CPU/GPU
governors to performance, locks DDR at 786 MHz (`MEMORY_786=0` leaves it),
turns on zram swap when there is none and raises swappiness; all of it is
restored on exit.

## Assets: `make-assets-zip.sh`

No Mojang files ship in the port (and must never be committed). The game
loads its data from a *prepared* folder (`--resources`): `registries.json`,
`commands.json`, facts/worldgen tables and the `assets/` tree. The Horizon
launcher produces that folder with `horizon-prepare` from your own files;
this script does the same dance and zips the result:

```sh
ports/r36s/make-assets-zip.sh --output assets.zip
```

Prefer a guided flow? `ports/r36s/create-assets-zip.sh` asks for one path —
a prepared folder, a launcher asset store (`indexes/`+`objects/`), a launcher
root, or a game jar (Enter auto-detects Modrinth) — and produces the same zip,
downloading the pinned server jar prepare needs when none is around. It never
commits or uploads anything; the resulting `assets.zip` is a Mojang-derived
payload and must stay local (copy it to the device by hand).

Defaults auto-detect a Modrinth App install (`~/.local/share/ModrinthApp/meta/…`:
`versions/26.4/26.4.jar` + `assets/` store with `indexes/`+`objects/`).
For the official launcher use `--minecraft-dir ~/.minecraft`. Useful flags:
`--jar`, `--assets-dir`, `--version-json`, `--libraries-dir`, `--server-jar`
(prepare needs the pinned server jar unless your layout lets the client jar
stand in for it, e.g. Prism), `--java-home` (exporters need the pinned Java
major from `research-lock.json`), `--no-sounds` (skip the ~380 MB sound copy
for a smaller, silent zip; default includes sounds), `--keep-work`.

The zip root is the prepared folder itself (`registries.json` at the top).
On the device, the port script extracts it to `horizon/.horizon-client/26.4/`
on first run and passes that folder with `--resources`. Replacing
`assets.zip` later has no effect until `.horizon-client/` is deleted.

Neither payload needs extraction on the SD any more:

- **`assets.zip` read directly by the engine** (the launcher's first
  choice when the file is present): `--resources assets.zip` streams
  entries from the archive through the same `ResourceSource` the asset
  packs use. The one exception is the prepared *tables* (everything
  outside `assets/`, ~146 MB), which a few legacy readers open by path
  (`Builtin::find`, content identity, the LAN sync loader); those are
  extracted once into `.horizon-cache/resourcepacks/zip-prepared-<hash>/`
  (reused while the zip's size+mtime stamp matches). The 468 MB asset
  tree (sounds/textures) is never extracted.
- **`assets.squashfs`** (both generators accept `--squashfs`; 370 MB
  from the same inputs): the launcher loop-mounts it read-only and
  hands the mount to `--resources` — zero extraction, not even tables.
  If the mount fails (kernel without squashfs/loop support), it falls
  back to `assets.zip` when present.

Set `HORIZON_ASSETS_EXTRACT=1` in `horizon.env` to force the old
full-extraction path to `.horizon-client/26.4/`.

## Build and package locally

```sh
# Cross-compile (needs gcc-aarch64-linux-gnu + arm64 dev libs, or use CI):
CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=aarch64-linux-gnu-gcc \
PKG_CONFIG_ALLOW_CROSS=1 \
  cargo build --release --locked --target aarch64-unknown-linux-gnu \
    -p horizon-game --bin horizon-client

# Package the PortMaster zip (sysroot = where the arm64 libs live):
ports/r36s/package-portmaster.sh \
  target/aarch64-unknown-linux-gnu/release/horizon-client \
  dist/horizon-portmaster-r36s.zip \
  /usr/aarch64-linux-gnu \
  assets.zip   # optional 4th arg: bundle the asset payload
```

Rust: the workspace declares 1.95, but the current `Cargo.lock` needs
**1.97** (wasmtime) — use a 1.97 toolchain like the Docker server build.
Release linking is RAM-hungry; bound jobs (`CARGO_BUILD_JOBS`) on small hosts.

## Install on the device

1. Install the port zip through PortMaster (copy it to the ports folder or
   use the PortMaster app). PortMaster fetches the `weston_pkg_0.2` runtime
   on demand (needs internet once). Current HarbourMaster registers it as
   `weston_pkg_0.2.aarch64.squashfs`; the launcher renames it to the plain
   name before mounting (same trick as the minecraftjava port) and asks
   for the arch-suffixed name when fetching. Packaged builds also bundle
   a fallback copy (`horizon/weston_pkg_0.2.squashfs`, fetched by
   `package-portmaster.sh` via `$WESTON_SQUASHFS`) for devices whose
   HarbourMaster knows neither runtime name. If the port exits instantly
   saying the Weston runtime is missing, check `Launcherlog.txt` — it
   lists PortMaster's `libs/` contents and the runtime source chosen.
2. Copy your `assets.squashfs` (or `assets.zip`) into the port's `horizon/`
   folder, next to `horizon-client`, unless it was bundled. The squashfs
   image needs no first-run extraction; delete `horizon/.horizon-client/`
   if switching between the two payloads.
3. Launch “Minecraft: Java Edition (Horizon)” from the ports list. First
   launch extracts the assets (minutes on RK3326) — wait for it.

Saves, `options.txt`, logs and crash reports live in the port folder
itself (`horizon/saves`, `horizon/home`): back that folder up to keep worlds.

## Controls and configuration

Native gamepad input (evdev) plus `horizon.gptk` for mouse/keyboard in
menus and inventory: left stick WASD, right stick mouse look, A jump,
B drop, X/Y inventory, L2/R2 place/break, L1/R1 hotbar wheel, L3 sprint,
R3 sneak, Start pause, Select (hold) hotkey layer.

Optional `horizon.env` in the port folder (`horizon/`, next to the game files;
`/roms/ports/horizon/horizon.env` on the device), sourced and exported before launch:

```sh
HORIZON_RENDER_DISTANCE=4   # default 6; lower on 1 GB devices
# WGPU_BACKEND=gl           # unset = Vulkan first, GL fallback; force gl/vulkan here
# HORIZON_SUBMIT_THREAD=1   # the launcher forces 0 (crusty only presents on the window thread)
```

To quick-join a multiplayer server on launch, put its address (`host` or
`host:port`, one line) in `horizon/server.txt` — same convention as the
minecraftjava reference port. Without it, the game opens its title screen.

### Player name and Microsoft account

There is no launcher on the device, so accounts work like this:

- **Offline name (default):** on first run the game generates a name
  (`Player#####`) and keeps it in `horizon/horizon-player.txt`
  (`name:...`, next to `options.txt`) — edit that line to choose your
  name, or use **Options → Account…** in game, which edits the same
  file. Putting the name alone (one line, 3–16 letters/digits/underscore)
  in `horizon/player.txt` also works: the launcher passes it as `--name`.
  `player.txt` wins over `horizon-player.txt`. Offline names work for
  single-player, LAN and `online_mode=false` servers.
- **Microsoft account:** sign in on a PC with the Horizon launcher
  (`horizon-launcher account sign-in`, device-code flow in the browser),
  then mint a fresh one-shot session file:

  ```sh
  horizon-launcher account session <your-player-name>   # prints the path
  ```

  Copy that file to `horizon/session.json` in the port folder and launch
  promptly: the game reads it once, deletes it, and refuses stale files
  (mint right before copying). The launcher passes it as `--session-file`,
  which gives the real account name/UUID for online-mode servers.
  Sessions expire (the launcher on the PC renews them), so expect to
  re-mint and re-copy periodically. There is no in-game Microsoft
  sign-in in source builds (that needs this fork's own Azure app
  registration; see `docs/microsoft-account.md`); **Options → Account…**
  edits the offline name and, while a session is active, offers
  **Sign Out** of it.

## Limitations (read before reporting “doesn't start”)

- **Verified only structurally** (CI: aarch64 ELF, zip contents, script
  syntax). First on-device boot is still untested: check
  `horizon/Launcherlog.txt` and `horizon/home/` logs first.
- **Graphics**: the Linux build ships Vulkan *and* OpenGL ES (wgpu
  `gles` is compiled in for non-macOS targets), and the default order
  on Linux is Vulkan → GL (`graphicsApi` in `horizon-graphics.txt`, or
  `WGPU_BACKEND=gl` in `horizon.env`, forces one). On ArkOS/RK3326 that
  means Panfrost Vulkan is tried first, with Panfrost OpenGL ES as the
  fallback. If Weston lives but the game dies creating a
  surface/adapter, that's the first suspect — check `Launcherlog.txt`
  for the adapter error, and try `WGPU_BACKEND=gl` to isolate Vulkan.
- **RAM**: RK3326 handhelds have ~1 GB. The launcher defaults to render
  distance 6 and 640×480; drop `HORIZON_RENDER_DISTANCE` further if the
  kernel OOM-kills the process in big worlds.
- **Controllers**: menus need the `gptokeyb` layer; if your firmware's
  PortMaster lacks it, mouse look in inventory won't translate (in-world
  pad input is native and unaffected).
- **Squashfs payload**: mounting `assets.squashfs` needs kernel squashfs +
  loop support (present on ArkOS/JELOS/ROCKNIX kernels we know of). If the
  mount fails the launcher falls back to `assets.zip` when one is present
  in the port folder. With `assets.zip` the engine extracts only the
  tables (~146 MB) to its cache on first run; the asset tree stays in
  the archive.
