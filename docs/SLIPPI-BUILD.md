# Slippi builds

## Current state

As of 0.4.0 (30 November 2026), no MeleePad build that PadMint makes can play
Slippi. The Slippi host, account import and network code are in the app, but a
playable Slippi build also needs four inputs that the PadMint recipe never
stages:

| Input | Source | Status |
|---|---|---|
| Slippi `GALE01r2.ini` code set | Slippi's public [Ishiiruka](https://github.com/project-slippi/Ishiiruka/tree/slippi/Data/Sys) `Data/Sys/GameSettings` | Public, pin a commit |
| `bootloader.gct` | Same `Data/Sys` folder | Public |
| `GameFiles/GALE01` resource pack (`MxScn.dat`, `GameSetup.dat`, `.diff` patches) | Same `Data/Sys` folder; the `.diff` files apply to the player's own disc files | Public, patched per player |
| `gGALE01r2_slippi_recomp.dylib` | Generated from the player's v1.02 DOL plus the code region Slippi's bootloader writes at `0x8065CC80`–`0x8066AA10` | Must be rebuilt |

The September 2026 developer builds produced that module by running a desktop
boot probe, capturing the loaded code region from RAM, and compiling it with
DolRecomp (`scripts/probe-slippi-boot.py`, `scripts/build-slippi-snapshot-module.py`).
Those runs depended on a patch stack (`patches/slippi`) and private
`ref/slippi-compatibility` folders that were retired when the Slippi host moved
into the ModernGekko fork, and the private module was never kept. The scripts
no longer run as written.

Restoring Slippi takes these steps, in order:

1. Pin Slippi's `Data/Sys` inputs above and stage them from
   `scripts/stage-ios-modules.py`.
2. Rebuild the capture step against the current ModernGekko `SlippiAdapter`:
   boot v1.02 headless with Slippi's required code groups and capture the code
   region. Because the region holds Slippi's codes after the bootloader
   relocates them, a capture from one disc is valid for every identical v1.02
   disc.
3. Compile the module with that region included and verify its native coverage
   with `require_native_slippi_coverage` in `stage-ios-modules.py`.
4. Add a `slippi` stage to `padmint.json` so PadMint builds it on the player's
   Mac, as it builds the offline module and the native engine.
5. Test on the owner's iPad and iPhone: account import, Unranked search and full
   matches, then frame pacing over a full match.

Slippi on the native engine is a separate, larger goal (NE9 in
[the native engine goal loop](NATIVE-ENGINE-GOAL-LOOP.md)).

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
