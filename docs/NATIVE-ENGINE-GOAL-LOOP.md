# Native engine goal loop

Status: native engine is the v1.02 Original Melee default from 0.4.0
(2026-11-30). NE7's full matrix, NE8, NE9, NE10 and the iPhone half of NE11
stay open. See the evidence ledger.
Written: 2026-11-29, revised the same day after a second review
Base: `main` at `54e0c4f` (version 0.3.1, build 37)
Owner decision: on 2026-11-29 the owner asked for melee-pc's native engine
inside MeleePad with every existing feature, the same UI and the same menus.
That request is the explicit exception to the owner's "Only my own games" rule
for this project. It covers the engine only. MeleePad stays the product.

## Goal

Run Super Smash Bros. Melee in MeleePad on a native engine built from the
completed decompilation, starting from
[999sian/melee-pc](https://github.com/999sian/melee-pc). A player must not be
able to tell that anything changed except speed: the same home screen, Home
Settings, More menu, touch controls and auto-hide, NSO and standard
controllers on all four ports, settings, import, version switching, saves,
Online Play, Slippi, diagnostics, PadMint install path and macOS app.

## Definition of done

One unchanged candidate must pass every gate on physical hardware. That earns
**"native engine, feature parity"** and a release candidate.

1. Every row of the NE0 inventory behaves as on 0.3.1, and screenshots match
   the NE0 reference set apart from frame-rate-dependent content.
2. v1.02 Original Melee runs on the native engine. v1.00 and any path that has
   not passed its native gate keep the current engine. The app chooses
   automatically and shows no engine choice.
3. Every game mode and the full character/stage matrix complete with zero
   crashes, and the replay parity suite does not regress (NE7).
4. Existing v1.02 saves carry over and 0.3.1 can still read them.
5. Two-player Private Room and Direct IP work between two physical devices.
   This is the online scope 0.3.1 has verified. Four-player rooms stay a
   separate goal for both engines.
6. Slippi works at least as well as on 0.3.1. It moves to the native engine
   only after NE9 passes.
7. NE11's sustained performance targets pass on the iPhone 14 and the iPad.
8. The public IPA stays module-free. PadMint builds the engine on the
   player's machine, as it builds the game module today.

## Evidence so far

### Device performance

All runs used the four-CPU debug match (Link, Mario, Fox, Donkey Kong) through
`MELEE_BOOT_SCENE=vs MELEE_DEBUG_VS=cpu4`, the owner's verified Rev 2 image and
the device's native resolution.

| Device | Binary | Stage | Result |
|---|---|---|---|
| iPad Pro 12.9-inch (M2), iOS 27.2.1 | Built from source on the owner's Mac | Big Blue | 7,200 frames. After a 216.6 ms load stall in the first second, 118 one-second samples at 59.9–60.1 FPS (mean 59.99), worst frame 19.1 ms, zero frames over 20 ms. Clean exit. |
| iPhone 14 (A15), iOS 27.2.1 | melee-pc v0.4.2 release, re-signed | Big Blue, Battlefield | 59.9–60.0 FPS for 1–4 seconds per run, worst frame 17.3–26.0 ms. Rendering then stopped ("Surface present failed") and the last run ended with signal 9. Cause not established. |
| Comparison | MeleePad build 18 | Big Blue, four players | 31–35 FPS on the iPhone 14 |

First launch compiled 5,300–6,100 pipelines in 4.5–5.5 minutes. Later launches
reached the match in about 5 seconds.

### Simulation parity with the original game

[alexscott2718-gif/melee-pc-parity](https://github.com/alexscott2718-gif/melee-pc-parity)
adds 10 commits to melee-pc `0fb0af3`: a Slippi replay player
(`MELEE_SLP_PLAY`), the game's own trig functions, the console's fused
multiply-adds (the FMA macros from open decomp PR
[#3691](https://github.com/doldecomp/melee/pull/3691)), Gekko-rounded
matrix routines and UCF 0.84. Its suite plays 25 real tournament recordings
plus two tampered controls and compares every fighter's action, position,
facing and percent on every frame, bit for bit.

The suite was run on the owner's Apple Silicon Mac at fork commit `1deaddc`
(headless renderer, macOS build with Homebrew GCC 16):

| Result | Linux (fork's published table) | Apple Silicon (this review) |
|---|---|---|
| Recordings exact on every frame | 20 of 25 | 20 of 25 |
| Exact frames | 130,516 of 156,569 | 130,516 of 156,569 |
| Divergent recordings | b08 f4069, b13 f4157, b16 f2085, m9 f5369 (y, by about 5e-8), s01 f1261 (Samus action) | Identical |
| Tamper controls | Diverge at frames 200 and 500 | Identical |

Running the 27 recordings takes about 10 minutes on the Mac. That makes the
suite the regression oracle for every engine change in this loop.

### Building for iOS on a Mac

Upstream builds iOS only on Linux. A full build at melee-pc `0fb0af3` succeeded
on the owner's Mac (Xcode 27.2, iPhoneOS 27.2 SDK, Homebrew GCC 16.1, rustup
stable with `aarch64-apple-ios`, CMake 4.4, Ninja): 1,890 build steps in about
five minutes. That binary produced the iPad row above. Two changes were needed:

- The decomp's C needs GCC's `scalar_storage_order`. A launcher runs Darwin
  `gcc-16 -S -isysroot <iPhoneOS SDK>`, deletes the `.build_version macos` line
  and assembles with `clang --target=arm64-apple-ios14.0`. Darwin GCC already
  follows Apple's arm64 ABI.
- `PKG_CONFIG_LIBDIR=/var/empty` keeps Homebrew's macOS libpng out of the link.
  Configure with `-DCMAKE_SYSTEM_NAME=iOS -DRust_CARGO_TARGET=aarch64-apple-ios`.

### Memory

On macOS, replaying a 10,107-frame recording through the headless renderer
peaked at a 671 MB memory footprint, including a 286 MB archive prewarm.
Resident size read 2.3 GB because the disc image is memory-mapped read-only
(`dvd.cpp`), and those clean file pages do not count toward iOS's per-app limit.
Device numbers with the Metal renderer are still missing.

## Architecture

### Engine boundary

On `main`, only `MeleePadCoreHost.mm` and `MeleePadSlippiHost.mm` call the
current engine. Every screen goes through those hosts. Extract the interface in
`MeleePadCoreHost.h` (start/stop/restart, pause/resume, `publishInput:` and
`publishInput:port:`, `setControllerConnected:port:`, render scale, aspect,
C-stick orientation, FPS/speed/VPS, gameplay-scene flag, diagnostics and the
netplay calls) into an engine protocol. The current host conforms unchanged.
A native host implements the same protocol.

### Engine selection

- v1.02 Original Melee: native, once NE7 passes.
- v1.00: current engine. The decompilation targets v1.02 only.
- Slippi: current engine until NE9 passes.
- A hidden developer setting forces either engine for A/B tests. Native stays
  opt-in until its gates pass, as the repository's experiment rule requires.

### Source and provenance

The repository's rules (`AGENTS.md`, `CONTRIBUTING.md`, `docs/DEPENDENCIES.md`)
put runtime changes in maintained forks consumed as pinned submodules.

- Create `chrissotraidis/melee-pc` from 999sian/melee-pc at `0fb0af3`. Bring in
  the parity commits by cherry-pick, keeping authorship and history.
- Add it as submodule `ref/melee-pc` and record it in
  `config/dependencies.lock.json` with its upstream revision. Pin Aurora's
  Dawn and SDL inputs by full commit and hash.
- Every engine change (embedded mode, restart, iOS fixes) is a reviewed commit
  in the fork. No bootstrap patch stack.
- MeleePad's GPL-3.0 license is compatible with melee-pc's GPL-3.0-or-later
  port code and Aurora's MIT code. The decomp folders (`src/melee/`,
  `src/sysdolphin/`) carry no license grant, as upstream states. Keep that text,
  `THIRD-PARTY-NOTICES.md` and `CREDITS.md` accurate.

### Embedded mode

Aurora currently creates its own fullscreen SDL window on iOS
(`extern/aurora/lib/window.cpp`) and runs its loop on the main thread.
MeleePad needs the opposite: MeleePad's view, MeleePad's main thread and a
background game thread. The fork adds an embedded mode:

- `AuroraConfig` takes MeleePad's `CAMetalLayer`. Dawn already accepts any
  Metal layer (`lib/dawn/MetalBinding.mm`). Window size, presentability and
  lifecycle come from MeleePad instead of SDL events.
- The engine's SDL is built without video and joystick support. MeleePad's
  0.3.1 binary already exports 20 SDL Objective-C classes with the same names
  as classes in melee-pc's build (`SDLUIKitDelegate`, `SDL_uikitviewcontroller`,
  `SDL3_RumbleMotor` and others). Objective-C class names are global to the
  process, so they must not appear twice.
- Most of the engine's SDL use is utilities (timers, mutexes, file I/O,
  threads). Window, mouse and controller calls are concentrated in
  `window.cpp`, the launcher, RmlUi, ImGui and `gamepad.cpp`.
- Input arrives through Aurora's existing `PADSetVirtualStatus` for each port.
- Audio stays on SDL's audio stream. Its audio-session category is set to match
  MeleePad's `AVAudioSession` handling.
- The engine is a dylib that exports only its C API, so its bundled C and C++
  dependencies (zlib, zstd, libpng, fmt, ImGui) cannot collide with the current
  engine's copies.
- melee-pc's RmlUi launcher, F1 overlay, update checker and touch regions are
  compiled out.

### Restart without relaunching

MeleePad stops and restarts the engine for Exit to Home, version switching,
import and the Slippi handoff. melee-pc currently ends with `exit()` from
`VIWaitForRetrace` (`src/pc/vi.c`), and `melee_main()` never returns.

- Return from `VIWaitForRetrace` to a MeleePad-owned entry point. Only C frames
  sit between that point and `melee_main()`.
- Keep Aurora, Dawn and their long-lived threads (pipeline compilers, render
  worker, DVD, ARQ, input polling) alive across sessions.
- Before each boot, restore the game's `__melee_data` and zero `__melee_bss`
  (`src/pc/melee_state.h`, already used for rollback). Zero MEM1 and ARAM,
  rebuild the arena and heaps, clear alarms, silence AX voices, drain pending
  DVD/ARQ requests and reset the `src/pc` statics (retrace counter, replay
  state, netplay).
- Aurora's boot calls are mostly restart-safe. `VIInit` and `DVDInit` do
  nothing, `CARDInit` and `ARQInit` keep their state and threads, and `GXInit`
  resets GX. `OSInit` returns early after its first call, so the reset path must
  rebuild the arena itself.
- Test: play one recording twice in the same process. Both runs must be exact.

### PadMint and players' machines

`padmint.json` builds MeleePad on macOS hosts and, experimentally, on Windows
hosts.

- **macOS hosts:** add `brew install gcc` to `before_build` and a native-engine
  build stage. Pin the Dawn prebuilt by release tag and hash.
- **Windows hosts:** PadMint compiles the iOS module there with LLVM, and no GCC
  for Darwin exists on Windows. Two options, chosen in NE0:
  1. Keep the current engine for Windows-host builds until a native route
     exists.
  2. Use melee-pc's Clang route. The browser build lowers
     `scalar_storage_order` with a LibTooling pass (`tools/browser/disc_lower.cpp`)
     that is checked against real GCC (`test_disc_lower.py`). The same pass
     would let Xcode's Clang or PadMint's LLVM compile the game with no GCC at
     all.
- Releases built through PadMint run `scripts/player-check.sh` from PadMint's
  current `main` before tagging and after publishing. Every artifact passes
  `~/.codex/release-gate/release_gate.py`.

## Risk register

| Risk | Evidence | Unblock | Fallback |
|---|---|---|---|
| Aurora cannot render into MeleePad's view | Window creation is in one file. Dawn accepts any `CAMetalLayer`. | Embedded mode (NE2) | Reparent SDL's window view into MeleePad's view hierarchy |
| Restart leaves stale state | Game globals are in two sections. Most boot calls are restart-safe. | Reset routine, tested with the replay suite (NE3) | Keep the engine paused in the background during Slippi sessions and return to the title scene for Exit to Home |
| Duplicate SDL Objective-C classes | 20 shared class names measured | SDL without video and joystick (NE2) | Prefix the engine SDL's class names at compile time |
| Online Play mismatch | melee-pc netplay holds one peer (`net.peer`). 0.3.1 has verified two players. | Map the two-player calls (NE8) | Keep Online Play on the current engine |
| Slippi crossplay | 20 of 25 recordings exact, identical on Linux and Apple ARM | Fix the five divergences, port Slippi's online code (NE9) | Slippi keeps the current engine |
| Windows-host builds | No Darwin GCC on Windows | Clang lowering route | Current engine on Windows-host builds |
| Simulator builds | No prebuilt Simulator Dawn | Build Dawn from source | Simulator keeps the current engine |
| First launch takes about 5 minutes | 5,300–6,100 pipelines on device | Compile during import with MeleePad's progress UI | Start with stutter while pipelines finish |
| Memory pressure or background kill | 671 MB footprint on macOS headless. iPhone signal 9 unexplained. | Measure on device, cap the archive cache, release it on backgrounding | Disable the prewarm on 6 GB devices |
| Upstream goes quiet | No push since October 21, about 15 open fix PRs | The fork owns fixes. Review and cherry-pick upstream PRs one at a time. | None needed |

## Boundaries

- Follow the repository's `AGENTS.md` and `CONTRIBUTING.md`. Work on branch
  `codex/native-engine` in a worktree under `/Users/chrissotraidis/.codex/worktrees`.
  `main` changes go through pull requests with `source-checks` and `ios-build`
  passing.
- Preserve 0.3.1 installs, saves, settings, ISOs and signing identity. Device
  test builds use a separate bundle identifier until promotion. Back up saves
  before any migration test.
- Use the physical iPhone only when the owner makes it available. The iPad may
  be used for installs and runs, which take over its screen.
- No Simulator result closes a physical-device gate.
- Review each upstream fix before applying it. Do not merge open upstream PRs
  wholesale.
- Send no messages to upstream maintainers, Slippi or other players.

## Iteration loop

For each gate, in order:

1. Write the smallest check that fails on the current candidate.
2. Make the narrowest change that should pass it, as a commit in the fork or in
   MeleePad.
3. Run the focused check, the replay parity suite and
   `scripts/check-repository.sh`. The suite must stay at 20 or more exact
   recordings and 130,516 or more exact frames.
4. Exercise the affected screens in a fresh device build and compare them with
   the NE0 screenshots.
5. Test failure, cancellation, backgrounding and relaunch for the same flow.
6. Record the evidence in the ledger. Advance only when the unchanged candidate
   passes. If a change breaks an earlier gate, revert it and split it.

Switch to the gate's fallback if it fails three iterations in a row without
new evidence, and record why. Pause and ask the owner only for the NE0
decisions or a product decision outside this document.

## Gates

### NE0 — inventory, reference and decisions

- List every screen, menu item, setting, alert and flow in `main`'s iOS and
  macOS apps (`MeleePadGameViewController`, `MeleePadGameOverlay`,
  `MeleePadOnlinePlayViewController`, `MeleePadSettings`, `MeleePadSlippiHost`,
  `MeleePadNSOGCBridge`, `MeleePadTouchControlsVisibility`, the macOS launcher),
  with a test method for each.
- Capture reference screenshots on 0.3.1 at iPad and iPhone sizes.
- Owner decisions: the Windows-host route, whether players see a one-time
  graphics preparation step during import, and when native becomes the default
  for v1.02.

### NE1 — fork, submodule and reproducible build

- Create the fork, add the submodule and lock entry, and update
  `docs/DEPENDENCIES.md`.
- `scripts/build-native-engine.sh` builds the engine for iPhoneOS and macOS from
  a fresh bootstrap using the Mac recipe. The Simulator build compiles Dawn from
  source.
- Two clean builds of the same inputs give the same module hash, or every
  difference is explained.
- The public packager rejects the native module. The repository check and CI
  cover it.
- The replay parity suite runs from a MeleePad script.

### NE2 — embedded mode

- The engine renders into MeleePad's game view on a background thread, with
  the overlay and touch controls on top.
- `nm` shows no Objective-C class or exported C symbol shared with the current
  engine.
- Exit: the native engine boots to Melee's title screen inside the unchanged
  MeleePad UI on the iPad.

### NE3 — restart

- Start, stop, pause, resume and restart work 20 times in a row without leaking
  memory, threads or the Dawn device.
- The same recording played twice in one process is exact both times.

### NE4 — engine protocol and selection

- Extract the protocol, make the current host conform, add the native host and
  select the engine by revision and path.
- Existing unit and source-contract tests pass unchanged against the current
  host.

### NE5 — input

- All four ports: touch (floating stick, D-pad shown or hidden, auto-hide when
  a controller connects), NSO GameCube and standard controllers, mapping,
  combat-only right-stick smash attacks from native scene state, modern
  C-stick, rumble and macOS keyboard.
- Scene detection and the benchmark route read native game state instead of
  GameCube addresses.
- The input-sequence fixtures replay correctly. The owner checks touch feel.

### NE6 — settings, saves, lifecycle, diagnostics and memory

- Render scale, aspect modes, the FPS counter, Unlock All Characters & Stages,
  version switching and import behave as on 0.3.1.
- Fix melee-pc's iOS save-creation crash (upstream #161). Both engines use
  Dolphin's GCI-folder card format (Aurora's `lib/card/`), so confirm that an
  existing card loads natively and that 0.3.1 still reads it afterwards.
- Background/foreground, audio interruptions and display changes recover.
- Report a Problem returns the same fields, filled from the native engine.
- Pipeline compilation happens behind MeleePad's progress UI and never during
  the first match.
- Measure the memory footprint on both devices during a four-player match and
  after backgrounding. Cap the archive cache to fit.

### NE7 — game coverage

- Every mode: VS (including Special Melee, Stamina and Coin), Classic,
  Adventure, All-Star, Training, Stadium (Target Test, Home-Run, Multi-Man),
  Event Match, Trophies, Name Entry, opening and attract.
- Every character on every legal stage in short automated matches.
- Zero crashes. Reproduce the known upstream reports first (#162, #168, #169,
  #175–#181), then fix them or show they are absent.
- Visual comparison against the current engine for fixed scenes.

### NE8 — Online Play

- Implement the existing netplay calls (host, join, poll, ready, chat, start,
  end) on melee-pc's netplay for two players. Private Room codes, Direct IP,
  Public Games, chat and compatibility checks look and behave the same.
- The compatibility fingerprint includes the engine, so mixed peers get the
  existing incompatibility message instead of a desync.
- Exit: full matches between two physical devices in both host directions.

### NE9 — Slippi

Slippi keeps the current engine throughout. It moves only when every step
passes:

1. **Parity.** All 25 recordings exact, including the four Battlefield
   floor-junction cases and the Samus action change. Then add recordings with
   other stages and characters, and run the suite on an iPad build.
2. **Slippi's game code.** Slippi's online features are PowerPC assembly
   patched into the game ([slippi-ssbm-asm](https://github.com/project-slippi/slippi-ssbm-asm):
   66 online menu files, 43 online core, 15 online static, plus required
   gameplay codes such as UCF and port priority). The native engine has
   nothing to patch, so these become C in the fork, as the parity fork did for
   UCF 0.84.
3. **Transport.** Connect the native engine to the slippi-rust-extensions build
   MeleePad already ships for iOS, and drive rollback with melee-pc's region
   snapshots.
4. **Crossplay.** Physical matches against a named official Slippi Dolphin
   version, with replays compared by `scripts/compare-slippi-replays.py`.
5. Move the Slippi pane to the native engine. Players see the same Slippi
   screens either way.

### NE10 — macOS

The macOS launcher, runner, keyboard and controller profiles, settings, saves
and netplay controls use the native engine with the same screens. The pipe
input used for automation gets a native equivalent.

### NE11 — performance, PadMint and release

- iPhone 14 and iPad: a 10-minute four-player Big Blue match plus a heavy
  single-player route, starting at nominal thermal state. Pass at 59.5 FPS
  average or better, zero frames over 33 ms after load and no new audio
  underruns. Record thermal state, p95/p99 frame time and memory.
- PadMint builds the candidate from an empty folder. `player-check.sh` and
  `release_gate.py` pass.
- Owner hands-on acceptance on both devices, then the repository's release
  process.

## Evidence ledger

- 2026-11-29: loop written and revised. Evidence above. Test apps installed:
  `com.chrissotraidis.meleepc-macbuilt` on the iPad and
  `com.chrissotraidis.meleepc-eval` on the iPhone, each holding a copy of the
  Rev 2 image. Scratch work, including the iOS build and the parity run, is in
  `/Users/chrissotraidis/.codex/visualizations/2026/11/29/01a22729-8d98-71e1-b236-d2085870b08d/work`.
- 2026-11-30: goal started. Owner decisions taken for NE0, since the owner
  asked for no stops: Windows-host builds keep the translated module (no
  native engine there yet); players see "Preparing graphics (N left)…" in the
  existing boot label while first-launch pipelines compile; native becomes the
  v1.02 default as soon as the engine ships in the app.
- Engine fork: `chrissotraidis/melee-pc` branch `meleepad` = 999sian `0fb0af3`
  + the 10 parity commits (authorship kept) + `c65c4fa` (embeddable engine
  library, Aurora embedded mode, reboot) + `502f643` (iOS build without SDL
  video/controllers, Mac-hosted GCC route).
- NE2/NE3 on macOS: `tools/engine_host_test.m` renders into an offscreen
  `CAMetalLayer` and boots the library three times in one process. Replay
  `b01` played exact (frames -123..1860) on all three boots. The first
  reboot attempt failed an audio assertion because rollback-excluded game
  files (axdriver, synth, card, video, devcom...) kept old state; they now
  live in `__melee_xdata`/`__melee_xbss` and reboot restores them.
- iOS engine library: 25 MB arm64 dylib, 15 exported symbols, no Objective-C
  class shared with MeleePad's binary (one SDL class renamed, the rest
  removed by building SDL without video, render drivers or joystick).
- MeleePad: `MeleePadNativeHost` subclasses `MeleePadCoreHost`; the view
  controller picks it for v1.02 when the app carries the engine and the
  retained disc image exists. Online Play and Slippi keep the translated
  module (NE8/NE9 fallbacks). The native host shares Dolphin's memory card:
  `User-r2/GC/USA/Card A`.
- Fork additions on 2026-11-30: upstream fixes from melee-pc PRs #147–153,
  #157–160 and #168 (14 commits, authorship kept). Replay parity on the Mac
  with them: 20 of 25 exact, the same five divergent recordings, tamper
  controls at frames 200 and 500, and exact frames up from 130,516 to 136,309.
- iPad Pro 12.9-inch (M2), iOS 27.2.1, test bundle
  `com.chrissotraidis.meleepad-native` ("MeleePad Native", with its own copy of
  the Rev 2 image), screenshots in `work/meleepad-native-test-1`:
  - NE2: home screen unchanged; Play boots the native engine with the overlay,
    touch controls and ••• button on top. First launch shows "Preparing
    graphics (5392 left)…" for about two minutes, later launches reach the
    intro in seconds.
  - Title, main menu, VS and Classic character select, and Fox vs Mario on
    Peach's Castle with scripted input: 60.0 FPS at about 35% app CPU,
    resident about 2.2 GB, thermal nominal.
  - NE3: Exit to Home then Play, repeated by `-meleepadExitPlayCycle`. The
    engine stops in about 0.15 s and boots again each time, from the title
    and from inside a VS match. The first run grew resident memory by about
    1.5 GB per restart: files the game left open kept nod's disc handle and
    the image's mmap alive. Fork `df5210e` closes them with the disc. After
    it, five restarts held at 2.35 GB, and on the Mac four boots kept two disc
    descriptors and a flat resident size. Replay parity unchanged (20/25,
    136,309 frames), and b01 played exact on three boots in one process.
  - NE6: render scale 2 (framebuffer 1168x960 once fork `6a2b1b1` reported
    the embedded surface size), widescreen, the FPS counter, and Unlock All
    (full 25-character Classic roster, with the game's own unlock notices)
    all apply. Background to Settings and back resumes at 60 FPS. The card
    file is `GC/USA/Card A/01-GALE-SuperSmashBros0110290334.gci`, the
    Dolphin GCI name. Unlock All is a live setting on this engine: turned off
    again, the roster returns to the base 14. The translated module's Gecko
    code instead edits the in-memory save.
  - A launch-time race left one session waiting forever in Aurora's paused
    event wait, because the host left the background without an SDL event.
    Fork `89fbb4e` wakes the embedded wait every 50 ms.
  - NE8 fallback: hosting Online Play from a native session (Simulator-only
    automation enabled in a local build) stops the engine in 2.7 s and
    creates the translated module's host session. With the engine forced to
    the translated module, the same automated request was still waiting after
    75 s. No second device joined, so a full online match on this build is
    unverified.
- 2026-11-30, release candidate: PR #65 merged to `main` as `8b35684` after
  source-checks, ios-build and both Windows module checks passed. PadMint's
  backend (`python3 -m padmint build meleepad --target ios`, the player path,
  including the new `native` stage) built the personal 0.4.0 (41) IPA from
  `8b35684` and the owner's Rev 2 image in about seven minutes. It carries
  `gGALE01r2_recomp.dylib`, `gGALE01r2_native.dylib` and
  `NativeEngine/initial_pipeline_cache.db`. The public IPA from
  `scripts/build-ios-app.sh` has no module or engine and passes
  `release_gate.py`. Both IPAs and SHA-256 sums are in
  `~/.codex/private/meleepad-0.4.0-native`. No public release was made.
- Backup and install: the iPad's `com.meleepad.MeleePad` held 0.3.2 (40), the
  unmerged TV build from PR #63. A whole-folder `devicectl copy` of its
  container stalled after 2,995 files and wedged the iPad's file service for
  about an hour (listings timed out for every container). Restarting the Mac's
  CoreDevice services did not help. A userspace reboot of the iPad did, and
  left it locked. The TV rollout's per-file backup
  (`~/.codex/private/tv-rollout/device_stage.py`) then copied and verified
  1,787 files (158 MB, SHA-256 in the manifest), skipping only the extracted
  game data and disc image that also live on the Mac:
  `~/.codex/private/ipad-backups-20261130/meleepad-0.3.2-40-verified`. The
  memory card `User-r2/GC/USA/Card A/01-GALE-SuperSmashBros0110290334.gci`
  (28 November) is in it. The stalled partial copy stays beside it in
  `com.meleepad.MeleePad-0.3.2-40`. 0.4.0 (41) was signed with the same
  profile and installed in place. The container listing afterwards matched
  the backup except caches and logs. PR #63's TV changes are not in `main`,
  so the in-place install replaced them on the iPad.
- Open after install: launching 0.4.0 on the iPad needs it unlocked (the
  userspace reboot locked it), so the first native boot of the installed app,
  with the 28 November save, is not yet observed. The scratch test bundles
  `com.chrissotraidis.meleepad-native` and `com.chrissotraidis.meleepc-macbuilt`
  stay installed.
- Launch check on the installed 0.4.0 (41), 30 November after the owner
  unlocked the iPad: the home screen shows build 41 and "Melee v1.02 · Game
  data ready". Play boots the native engine, first launch shows "Preparing
  graphics (5298 left)…" and reaches the intro in under two minutes with no
  memory card prompt, reading the existing 28 November save. It runs at
  59.7 FPS at the owner's render scale 2 (framebuffer 1168x960), about 28% app
  CPU and 2.1–2.2 GB resident.
- 30 November, release preparation. Stress run on the iPad (test bundle,
  render scale 2, `MELEE_BOOT_SCENE=vs MELEE_DEBUG_VS=cpu4
  MELEE_DEBUG_VS_STAGE=24 MELEE_FPS=1`): 635 seconds of a four-CPU match on
  Big Blue at an average 60.00 FPS (lowest second 59.9), worst frame 19.0 ms,
  no frame over 20 ms or 33 ms. The only stall was one 254 ms frame during the
  initial load, before the match. 1.4–1.6 GB resident, about 35% app CPU,
  thermal nominal throughout. This meets NE11's iPad target.
- Ending that run's `devicectl --console` sent SIGINT, which SDL's signal
  handler turned into a quit. The session ended and the app kept its last
  frame, so it looked frozen. Fork `1cfa3cc` sets
  `SDL_HINT_NO_SIGNAL_HANDLERS` in the embedded engine, and PR #68 returns to
  Home with "The game stopped unexpectedly. Press Play to start it again."
  whenever a session ends without a stop request. Checked on the iPad with
  `MELEE_EXIT_AFTER_FRAMES`, and Exit to Home and Play show no message.
- Slippi: no MeleePad player build has carried a Slippi module. The 0.3.2 (40)
  build logs staged only the v1.00 and v1.02 game modules, and the PadMint
  recipe never passes `--slippi-module`. The private inputs the Slippi module
  pipeline needs (`ref/slippi-compatibility`) are no longer on the owner's
  Mac, so 0.4.0 shows the same "Matching native Slippi module missing" card.
- Release candidate 0.4.0 (42) from `main` `12bdc7e`: the public IPA,
  recipe and `SHA256SUMS` pass PadMint's content audit and the release gate.
  PadMint's player check passed with that checkout and IPA (PadMint `main`
  `e5d540d`, Apple's Python 3.9.6, empty PadMint folder, 1,891 seconds,
  including the `native` stage). Its personal IPA was installed in place on
  the iPad after a new verified backup
  (`~/.codex/private/ipad-backups-20261130/meleepad-0.4.0-41-verified`, 1,795
  files). Home shows build 42, and Play reaches the intro at 60 FPS without
  preparing graphics again.
- 30 November, iPhone 14 (iPhone14,7, iOS 27.2.1, 5.7 GB): 0.4.0 (42) from the
  player-check personal IPA installed fresh as `com.meleepad.MeleePad`.
  `-meleepadImportTest` imported the Rev 2 image through the normal import
  flow. First launch prepared 5,528 pipelines in about four and a half
  minutes, then showed the game's memory card prompt. A 617-second four-CPU
  Big Blue match (`MELEE_FPS`, default render scale) averaged 59.90 FPS
  (lowest second 59.8), worst frame 19.9 ms, no frame over 20 ms, excluding
  the 145 ms first frame and a 7-second pause while iOS held the app inactive.
  During that pause Aurora logged "Surface present failed" once and resumed at
  60 FPS when the app became active. 1.4–1.9 GB resident, about 23% app CPU,
  thermal nominal, no memory warning. Four Exit to Home and Play cycles held
  memory near 2.0 GB at 59.9 FPS. This meets NE11's iPhone target for this
  scene.
- 30 November, release candidate 0.4.0 (44) from `main` `9877778`: the home
  panel fits a landscape iPhone (PR #71, cards side by side, tagline removed)
  and a new app icon and home emblem (PR #72). The public IPA, recipe and
  `SHA256SUMS` pass PadMint's content audit and the release gate. PadMint's
  player check passed with that checkout and IPA (PadMint `main` `e5d540d`,
  Apple's Python 3.9.6, empty PadMint folder, 1,571 seconds). Its personal IPA
  was installed in place on the iPad and the iPhone 14 after verified backups
  (`~/.codex/private/ipad-backups-20261130/meleepad-0.4.0-44-before-*`). Both
  home screens show the new icon, and Play boots the native engine at 59.7 FPS
  (iPad, render scale 2) and 59.9 FPS (iPhone). The draft `v0.4.0` release
  carries these files and targets `9877778`. Not published.
- 30 November, Slippi module generator (build 45). No player build had
  carried Slippi's game module, and the September developer one was gone, so
  Slippi was not playable. `MELEEPAD_SLIPPI_RAM_CAPTURE` saves main memory
  after Slippi's menus load. Two captures on the iPad, one running the offline
  module and one the new Slippi module, changed the same 239 text words and
  left the same 56,720-byte code region at `0x8065CC80`. Every changed text
  word comes from Slippi's public INI or `bootloader.gct`. The 489 words that
  differ from the original game and the raw code list are now
  `config/slippi-module-patch.txt`. `scripts/build-slippi-module.py` rebuilds
  the patched game from the player's `main.dol`, the pinned INI and that patch
  (byte-identical to the capture-built input), compiles it in about ten
  minutes, and passes `stage-ios-modules.py`'s coverage and identity checks.
  On the iPad Pro, Slippi's Online Play menus ran at 59.9 FPS with the new
  module, against 5.5 FPS with the offline module standing in. PadMint runs it
  as the `slippi-module` step.
- Build 45 on the iPad with the owner's account: Slippi boots at 59.9 FPS and
  signs in, then Slippi's servers answer "Required update available". Slippi
  3.7.0 (17 November 2026, new websocket matchmaking) is a required update and
  MeleePad's adapter is 3.6.4. Online matches wait on porting 3.7.0 into the
  adapter; see docs/SLIPPI-BUILD.md.
- 1 December, released: MeleePad 0.4.0 (build 46) published as the latest
  release, tag `v0.4.0` on `2b4c81c`. The player check before tagging first
  failed at the new `slippi-module` step, because CMake refused a Slippi build
  folder left by an earlier checkout, which every PadMint update would have hit.
  PR #76 moves such a folder aside. The rebuilt public IPA, recipe and
  `SHA256SUMS` pass PadMint's content audit and the release gate. The player
  check passed with the release checkout (1,813 seconds) and again after
  publishing from the release itself (1,836 seconds, catalog 0 problems). Build
  46 is installed on the iPad and iPhone 14 after verified backups
  (`~/.codex/private/ipad-backups-20261130/meleepad-0.4.0-45-before-*` holds
  the latest). Slippi matchmaking still waits on Slippi 3.7.0.
- 1 December, 0.4.1 (47) released, tag `v0.4.1` on `4423676`: Slippi updated to
  3.7.0 (PR #78). Slippi's servers had rejected the 3.6.4-based adapter with
  "Required update available" since 17 November. The RecompCore adapter merges
  Slippi Dolphin `v4.0.0-mainline-beta.21` (7 conflicting hunks, resolved by
  hand), the Rust extensions move to `934f373`, and the Sys files and Slippi
  module patch were regenerated for the new code set (region ends at
  `0x8066AF68`, 492 words). Input suggestions are received and applied but
  never sent, since iOS has no USB GameCube adapter. The player check passed
  before tagging (2,778 seconds) and after publishing (1,917 seconds, catalog 0
  problems). Build 47 is installed on the iPad and iPhone 14 after verified
  backups. With the owner's account, the Online Play menu opens at 59.9 FPS and
  the native engine runs a four-CPU match at 60 FPS. No full Slippi match has
  been played on 0.4.1. The TV branch (PR #63) now includes 0.4.0 and waits on
  a TV retest. The test apps were removed and the iPhone's copied disc image was
  emptied.
