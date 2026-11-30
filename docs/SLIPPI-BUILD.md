# Slippi builds

## Current state

From 0.4.0 (build 45), PadMint builds Slippi's game module on the player's
Mac, like the offline module and the native engine. Its `slippi-module` step
runs `scripts/build-slippi-module.py`:

1. `scripts/fetch-slippi-data.py` downloads Slippi's public Sys files from
   Project Slippi's Dolphin at `41a7a3a`, the commit MeleePad's Slippi adapter
   comes from, and checks each against its pinned SHA-256: the code set
   (`GameSettings/GALE01r2.ini`), `bootloader.gct` and the `GameFiles/GALE01`
   resource pack. They go to `ref/slippi-data/Sys`, which git ignores.
2. It rebuilds the game as Slippi's codes leave it in memory: the player's own
   v1.02 `main.dol`, plus Slippi's required codes placed at `0x8065CC80`,
   plus the 489 words in [`config/slippi-module-patch.txt`](../config/slippi-module-patch.txt).
   Those are the words the codes change: values their Gecko writes put in the
   game text (from the INI and `bootloader.gct`), the branch back from each
   hook, and values Slippi's own code stores in its region. None comes from
   the game.
3. DolRecomp compiles that, and the module is built for iOS in
   `/tmp/meleepad-module-ios-device-r2-slippi`. `scripts/stage-ios-modules.py`
   stages it with the Sys files, after checking that it covers Slippi's code
   region and matches the v1.02 identity.

The step takes about ten minutes. The public IPA still contains no module.

The patch was made from RAM captures on an iPad Pro, after Slippi's menus
loaded. Two captures, with two different modules, changed exactly the same
words, and a module rebuilt from the patch matches one built from a capture
byte for byte. To make a new patch for a new pinned code set, boot Slippi with
`MELEEPAD_SLIPPI_RAM_CAPTURE=<seconds>` (it saves `slippi-ram.bin` in the
Slippi run folder, and needs no account), then run
`scripts/build-slippi-module.py --ram slippi-ram.bin`.

On the owner's iPad Pro, Slippi's Online Play menus run at 59.9 FPS with this
module, against 5.5 FPS with the offline module standing in. Matches online
still use the translated runtime, and their quality is as before; Slippi on the
native engine is NE9 in [the native engine goal loop](NATIVE-ENGINE-GOAL-LOOP.md).

Slippi still needs your own account: download `user.json` and import it as
described in the README.

**Slippi 3.7.0.** On 17 November 2026 Project Slippi released Dolphin 3.7.0
(mainline `v4.0.0-mainline-beta.20`) and made it a required update. With build
45 and the owner's account on the iPad, Slippi's servers answer "Required
update available", so matchmaking is blocked. MeleePad's adapter reports
`3.6.4+meleepad.probe`. Raising that number alone would not work: 3.7.0 moves
matchmaking to a websocket service, adds input suggestions to the netcode, and
changes the code set, the GALE01 resource pack and Slippi's Rust extensions
(43 commits from `41a7a3a` to `v4.0.0-mainline-beta.21`). The update means:

1. Port those changes into `ref/ModernGekko/vendor/dolphin/SlippiAdapter`
   (`SlippiMatchmaking`, `SlippiNetplay`, `SlippiPad`, `EXI_DeviceSlippi`,
   `SlippiGameFileLoader`) and rebuild the iOS Rust extensions at their new pin.
2. Move `scripts/fetch-slippi-data.py` to the new commit and its hashes.
3. Make a new `config/slippi-module-patch.txt` with
   `MELEEPAD_SLIPPI_RAM_CAPTURE` and `build-slippi-module.py --ram`.
4. Play Unranked matches on the iPad and iPhone.

## Historical builds

The native iOS/iPadOS Slippi host is part of the public source build.
The public IPA remains an unsigned module-free shell. The owner-tested playable
iPad app also contains private generated game modules and data; those cannot be
recovered by merely importing an ISO into the public shell.

## Rebuild the public shell

On Apple Silicon with Xcode, CMake, Ninja, ripgrep and rustup:

```sh
bash scripts/bootstrap-dependencies.sh
rustup toolchain install 1.88.0 --profile minimal
rustup target add --toolchain 1.88.0 aarch64-apple-ios
bash scripts/check-repository.sh
bash scripts/ios-build-core-device.sh --core-only
python3 scripts/build-slippi-dependencies.py
bash scripts/ios-provision.sh device
xcodebuild -project MeleePad.xcodeproj -scheme MeleePad -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build-release \
  CODE_SIGNING_ALLOWED=NO build
bash scripts/package-public-ios-ipa.sh build-release/Build/Products/Release-iphoneos/MeleePad.app
```

The [Intel build probe](../.github/workflows/intel-ios-shell-build.yml) also
passed on a GitHub-hosted x86_64 Mac: it built the host `dolrecomp` compiler,
cross-built the ARM64 iOS app, and passed the unsigned module-free IPA audit.
That verifies the public shell build on Intel, not generation of the private
game/Slippi modules, signing, or playable iPhone/iPad operation. The complete
Intel-only path remains unvalidated.

The Rust build requires a new output directory. Preserve or relocate an existing
`build-slippi-device/rust` before rebuilding; old archives are never silently reused.
The pinned RecompCore `SlippiAdapter` holds the C++ adapter, upstream externals
and Rust submodule. There is no source-patch replay in bootstrap.

## Playable private builds

Use your own USA v1.02 image and Slippi account. Prepare the base game and native
modules using the repository's game preparation tooling. Slippi also requires a
native module compiled for its matching hook/code set, the Slippi GameSettings,
bootloader and matching game resources. The diagnostic generation scripts under
`scripts/build-slippi-*.py` document the current private pipeline through their
`--help` options. This remains a developer workflow, not a turnkey end-user
on-device compiler. A base offline module is not a substitute for a Slippi module.
Native Slippi currently starts only with USA v1.02. A v1.00 import remains
usable for standalone play; choose or import v1.02 for the Slippi route. The
home card reports this version mismatch before requesting your account.
Home and runtime boot now use the same retained-disc lookup. If extracted files
remain but the disc image is gone, Home offers reimport before starting either
game mode. A moved app container is handled by finding the image in the current
game-data folder; a declared private QA bundle image remains a valid fallback.
The Original Melee card also checks for its matching native module. A public
module-free shell points to build instructions instead of offering Play after
game-data import; selecting another installed revision returns to Home to show
that revision's readiness.
When the game, module and account are ready, the home card also flags Low Power
Mode, serious heat, or a wireless audio route that can affect timing. Audio
advice refreshes when the output route changes; these are guidance, not blocks
on starting a match.

The supported, owner-tested preparation path uses an Apple Silicon Mac. An
Intel Mac can sign or sideload an already complete ARM64 iPhone/iPad IPA, but
the repository has no validated Intel-only playable-module build path. The
public module-free IPA cannot become playable by sideloading, importing an ISO,
or importing a Slippi account. Do not share a private completed IPA: it can
contain generated game code or game data.

Stage the resulting matching inputs with `scripts/stage-ios-modules.py`, then
sign the complete bundle using your own identity. Do not publish that bundle.
Retain the source pin, executable and module hashes, settings/code-set identity,
compiler and SDK versions for each test build. Verify the app's readiness message
before entering online play. Update existing devices in place with the same
bundle identifier and signing team to preserve user data.

Home **Settings → Slippi Input Delay** selects 1–4 local input-delay frames
(default 2). The choice is captured when the next native Slippi session starts and sent
to Slippi's existing online-delay configuration. It is separate from the older
experimental lobby's buffer setting. Changing it does not alter a running
match or repair packet loss or local performance stalls.
The ready-to-play home card now flags Low Power Mode or serious heat before a
Slippi run. Startup diagnostics record those conditions and the screen refresh
rate to help interpret a later timing report; this is advice, not a network fix.
The card also updates when the device's network path becomes unavailable or
cellular-only. A usable path does not prove Slippi's servers are reachable or
measure latency, so this guidance does not block starting a match.

Use **Settings → Slippi & Online → Slippi Connection Check** on Home, or
**three-dot menu → Slippi & Online → Slippi Connection Check** during a game,
to check the current network path and response time from
Slippi's website. The check makes three short web requests and does not send
your account or game data. A successful web check cannot predict UDP
matchmaking or an opponent's connection. During a match, a compact indicator
below the three-dot menu warns about sustained high peer latency, severe
latency, rollback stalls, and missing fresh ping samples. Preview 7/build 29
uses this layout; Preview 6 had a larger centered banner.
The peer reading is more relevant to a match than the website check, but
rollback stalls can also reflect a slow device.

## Import your Slippi profile

Follow the [README account-import steps](../README.md#import-your-slippi-profile-on-iphone-or-ipad): download your own `user.json`, save it in Files, then choose
**Slippi Multiplayer → SET UP SLIPPI → Import Account**. The account import
is separate from preparing the game and native module.
The account stays in this device's Keychain. A temporary plaintext copy is
needed while the native runtime runs; the next app startup removes any copy
left by a force-quit without deleting run diagnostics or the imported account.
To switch accounts later, use **Home → Settings → Slippi Account**. A successful
replacement returns to Home; it does not start a match.

## Modes and support boundary

Completed Unranked games have been tested on the maintainer's physical iPad.
Ranked uses Slippi's ordinary subscription/free-day eligibility. Direct, Teams
and Party are admitted by the host but are not equivalently hardware-validated.
Poor connection quality and local performance stalls remain under investigation.
Build 27 adds per-sample-window ENet throttle values and a sample count to the
numeric network CSV. The older session-wide minimum could stay low after the
peer recovered; a zero window sample count means there was no current peer
observation. This changes diagnostics only, not packet scheduling or timeouts.
Replay and numeric diagnostic files stay local until shared by the user; treat
replays as potentially identifying when submitting reports.
**Settings → Recent Slippi Replays** lists up to eight saved files after a run
and opens the system share sheet for the one you select. An interrupted run can
leave an incomplete replay; this list does not verify game completion or a
winner. Sharing is disabled while Slippi is running so the selected file is no
longer being written. No replay is uploaded automatically.

## Compare completed replays during development

DashDance's replay reader inspired a strict, offline comparison command. Supply
one recorded `.slp` and a separately generated reference for the same game:

```sh
python3 scripts/compare-slippi-replays.py \
  --recorded /private/path/recorded.slp \
  --reference /private/path/reference.slp \
  --output /private/path/comparison.json
```

The command checks matching replay versions, coverage from Slippi's first frame,
required fields and the full game-end payload, then reports the first differing
finalized pre- or post-frame field or unmapped payload byte. Exit codes are
0 equivalent, 1 divergent, 2 incomplete, 3
invalid and 4 unsupported. Repeated rollback records are counted, but equality
of the final records does not prove each rollback step matched. The tool does not
generate the reference replay or authenticate to Slippi. Keep both replays and
the report private unless you have reviewed their contents for player data.
