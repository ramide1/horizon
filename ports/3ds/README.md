# Horizon on Nintendo 3DS — port scaffold (not a playable port yet)

Status: **toolchain probe + feasibility, not a playable game.** Unlike the
R36S port (`../r36s`), which is the same native client cross-compiled for
Linux/aarch64, the 3DS target cannot build the game as-is. This directory
exists so the path is documented, the toolchain is exercised in CI, and
nobody wastes weeks rediscovering the blockers below.

## Target facts (rustc `armv6k-nintendo-3ds`)

- Tier 3 target: no prebuilt std; nightlies build `core`/`alloc` via
  `build-std`, and `std` is only partially supported (`std::process` etc.
  return errors). Builds go through
  [cargo-3ds](https://github.com/rust3ds/cargo-3ds) + the devkitARM
  toolchain (linker, newlib, libctru) inside a nightly toolchain.
- Helper crates from the [rust3ds org](https://github.com/rust3ds) are
  mandatory for `std` binaries: `ctru-rs` (OS services + link symbols),
  `pthread-3ds` (`std::thread`), `shim-3ds` (missing libc APIs).
  Graphics would be `citro3d-rs` (PICA200), not Vulkan/OpenGL.
- Hardware budget: ARM11 @ 268 MHz, 256 MB RAM total (128 MB normal
  userland), no MMU-governed Linux userspace, SD-card storage.

## Why the game doesn't build/run there today

| Blocker | Detail |
|---|---|
| `wgpu` (Vulkan-only in `horizon-client`'s feature set) | No Vulkan on 3DS; wgpu has no `armv6k-nintendo-3ds` backend. Rendering would need a new citro3d renderer — a rewrite of `horizon-client-render`, not a flag flip. |
| `winit` windowing/input | No 3DS backend; input/window lifecycle is winit-shaped throughout the client. |
| Audio/controllers crates | `cpal`/ALSA and `gilrs`/evdev assume a Linux OS; `std` on 3DS lacks those device paths. |
| RAM/CPU envelope | Prepared data alone is ~100 MB of tables plus ~400 MB of assets; the client preloads registries/facts/worldgen and meshes chunks with worker threads. 128 MB userland cannot hold the current client. |
| `std` surface used across crates | Threads (cooperative on 3DS via pthread-3ds), fs paths, networking sockets, `std::process`, mmap-ish loaders — each needs auditing even for a headless build. |

Even the *dedicated server engine* (`horizon-client --dedicated
--no-default-features`) links the client crates (wgpu/winit are compiled
in), so “just run the server on a 3DS” is also blocked today. A real 3DS
engine port would first need an upstream, feature-gated headless build
(no render/input/audio crates) — that refactor is the actual project,
and it is out of scope for this scaffold.

## Assets and user config on the SD card

When (if) a real engine build exists for this target, it follows the same
layout as the R36S port, under `sd:/horizon/`:

- `sd:/horizon/assets.zip` — the exact zip `ports/r36s/make-assets-zip.sh`
  produces (prepared folder zipped: `registries.json` at the root, sounds
  included with the default `--complete`). The probe below only stats it;
  a future loader would either extract it to `sd:/horizon/assets/` on
  first run or read entries in place (the pure-Rust `zip`+`miniz_oxide`
  path compiles without OS help, unlike mmap-based loaders).
- `sd:/horizon/config/` — user configuration, next to the assets.
- Saves would live alongside them under `sd:/horizon/` as well, so the
  whole `horizon/` folder is the backup unit, exactly like the R36S
  port folder.

## What is here

- `hello/` — minimal `cargo 3ds new`-style project (`ctru-rs` console
  probe, template `main.rs` from cargo-3ds itself, plus an
  `sd:/horizon/assets.zip` presence check and `config/` creation). It
  proves the nightly + cargo-3ds + devkitARM path and produces a
  `.3dsx` homebrew binary. It is **not** Horizon code and shares no
  crates with the game. Verified working locally on 2026-12-15 with the
  *latest* nightly + ctru-rs HEAD + `strip = false` (see below); the
  previously pinned combo (nightly-2025-07-25 + vendored ctru-rs) no
  longer compiles against current libctru headers.
- CI job `build-3ds-example` in `.forgejo/workflows/build.yml` builds
  `hello/` inside the `devkitpro/devkitarm` container (nightly +
  `cargo install --locked cargo-3ds`, then `cargo 3ds build --release`).
  It is marked `continue-on-error` until the first green run on the
  Forgejo runner; locally it can be reproduced with the same container.

## Building the probe locally

Verified recipe (2026-12-15, Arch host with devkitPro packages
`devkitARM libctru citro3d citro2d tex3ds general-tools 3dslink`
installed, i.e. devkitARM r68 / libctru 2.7.1):

```sh
rustup toolchain install nightly --profile minimal
rustup component add rust-src --toolchain nightly
cargo install --locked cargo-3ds        # 0.1.5
# cargo-3ds shells out to smdhtool / 3dsxtool / mkromfs3ds, which the
# Arch devkitpro packages do NOT ship (the upstream installer and the
# devkitpro/devkitarm docker image do). Build them from source into a
# scratch bin dir and put it first in PATH:
git clone https://github.com/devkitPro/3dstools.git && cd 3dstools
./autogen.sh && ./configure && make -j   # smdhtool, 3dsxtool, mkromfs3ds

export PATH="$PWD:$HOME/.cargo/bin:/opt/devkitpro/devkitARM/bin:$PATH"
export DEVKITPRO=/opt/devkitpro DEVKITARM=/opt/devkitpro/devkitARM
export CFLAGS_armv6k_nintendo_3ds="-mfloat-abi=hard -mtune=mpcore -mtp=soft -march=armv6k"
export BINDGEN_EXTRA_CLANG_ARGS="-I$(arm-none-eabi-gcc -print-file-name=include)"
cd ports/3ds/hello && cargo +nightly 3ds build --release
# -> target/armv6k-nintendo-3ds/release/horizon-3ds-hello.3dsx (copy to SD: /3ds/)
```

No ctru-rs vendor patch: HEAD ctru-rs tracks current libctru headers
and needs a current nightly (the old vendored rev 2b2e0edd fails to
compile against libctru 2.7.1 — bindgen renamed struct fields).

Known state: **`.3dsx` builds locally** with the recipe above. The
long-standing final-link failure (`ld: final link failed: invalid
operation`) turned out to be `strip = true` in `hello/Cargo.toml`
(`--strip-all`); with `strip = false` the link succeeds on latest
nightly. The Forgejo CI job now mirrors this combo (latest nightly,
`devkitarm:latest` image, no vendor patch) but stays
`continue-on-error` until the first green runner run. Emulator check:
Azahar/Citra locally, or `cargo 3ds run` via `3dslink` on hardware.

## Realistic next steps (if this port is ever pursued seriously)

1. Headless, render-free build of the engine behind features (no
   wgpu/winit/cpal/gilrs), audited `std` usage per crate.
2. `cargo 3ds check` matrix for the leaf crates (`horizon-core`,
   `horizon-protocol`, …) to size the `std` gap with real errors.
3. A minimal citro3d renderer trial (clear screen + textured quad)
   before any talk of chunks/meshing.
4. Memory diet: streaming/lazy tables so a 128 MB userland has a chance.

Until step 1 exists, treat “Horizon on 3DS” as a toolchain exercise,
which is what `hello/` is.
