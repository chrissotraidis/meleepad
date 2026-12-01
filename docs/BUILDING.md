# Building MeleePad

Most players should build MeleePad with PadMint: see
[Get MeleePad](../README.md#get-meleepad). This page is for development builds.

## Requirements

- an Apple Silicon Mac
- Xcode 26 or 27 (0.4.1 was built with Xcode 27)
- CMake, Ninja, Git, ripgrep and Python 3
- Homebrew GCC (`brew install gcc`) for the native v1.02 engine
- Rust 1.88.0 with the `aarch64-apple-ios` target for Slippi's module
- your own supported USA Melee disc image (`GALE01`), v1.02 recommended or
  v1.00 for existing setups

Use [the version guide](MELEE-VERSIONS.md) to identify supported input and
build the matching module. Preparation verifies content and executable identity
and rejects unlisted images. Each revision has separate extraction and module
storage.

## Build from source

Prepare the pinned public dependencies and your private game input:

```sh
./scripts/bootstrap-dependencies.sh
./scripts/prepare-game.sh /path/to/GALE01.iso
```

These commands build the public tools, validate and extract the supplied game
locally, and generate private build inputs under ignored paths. They never
download or redistribute game data.

Build and open the Apple Silicon macOS app:

```sh
./scripts/package-macos-app.sh
open build-macos/MeleePad.app
```

Build the iOS Simulator core and app:

```sh
./scripts/ios-build-core.sh
./scripts/ios-provision.sh
xcodebuild -project MeleePad.xcodeproj -scheme MeleePad \
  -configuration Release \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' \
  CODE_SIGNING_ALLOWED=NO build
```

Release maintainers build the publishable iPhoneOS app without game code and
package it reproducibly with:

```sh
./scripts/build-ios-app.sh
```

This builds the pinned runtime and app with the version from `version.json`.
The packager refuses game modules, game and save files, provisioning profiles,
signatures and private host paths.

## Build for a physical iPhone or iPad

PadMint's recipe ([padmint.json](../padmint.json)) runs the same steps a player
build uses. By hand, for the recommended USA v1.02 image:

```sh
python3 scripts/build-slippi-dependencies.py
MELEEPAD_GAME_REVISION=2 ./scripts/ios-build-core-device.sh   # offline module
./scripts/build-native-engine.sh                               # native v1.02 engine
python3 scripts/build-slippi-module.py                         # Slippi's module
open MeleePad.xcodeproj
```

For an existing v1.00 setup, omit `MELEEPAD_GAME_REVISION=2` and prepare the
matching v1.00 image instead. The native engine and Slippi need v1.02.

Then, in Xcode:

1. Select the **MeleePad** target and open **Signing & Capabilities**.
2. Select your Apple development team. If Xcode reports that the bundle
   identifier is unavailable, change it to a unique reverse-DNS identifier
   owned by your team.
3. Connect and unlock the iPhone or iPad, enable Developer Mode if required,
   and select that device as the run destination.
4. Choose **Product → Run** to build, sign, install and launch the app.

**Product → Run alone does not stage the game module, native engine or Slippi
resources.** For a playable device build, stage them into the finished app,
then sign the complete bundle before installation. Follow the
[Slippi private-build steps](SLIPPI-BUILD.md#playable-private-builds).
Importing a disc image or Slippi account into the app without game code does
not replace these build steps.

Keep the same bundle identifier for later updates so iOS keeps the app's game
data, saves, controller settings and preferences. Changing the identifier
creates a separate app container.

Generated sources, extracted game data, app packages, profiles, saves and
locally compiled modules are ignored and must not be committed.

## First launch on iPhone or iPad

MeleePad never downloads or bundles game data.

1. Tap **IMPORT GAME DATA** on the Original Melee card. For an existing setup,
   use **Game Data** on Home instead.
2. Choose **Import a Disc Image**, then select your supported raw ISO or GCM
   image in Files.
3. Leave the app open while it validates, extracts and activates the game data.
4. Start playing when Home confirms the matching module is present. Importing
   the image alone cannot make an app without game code playable.

A failed reimport leaves the prior working data active. Removing stored game
data keeps saves and control settings.

## Testing and project policy

The repository uses small, testable changes, focused regressions, live visual
evidence for playability claims and Git history free of game data. Verified,
partial and blocked work are recorded separately.

Run the repository safety suite before publishing:

```sh
./scripts/check-repository.sh
```

The iPad Simulator performance gate must be played by a person. With exactly
one Simulator booted, run:

```sh
./scripts/run-g8-human-acceptance.sh
```

The harness starts a fresh Release build, records the screen and keeps runtime
rows and hashes outside Git. Follow its match instructions, play five
uninterrupted combat minutes, reach results, return to the menu and finish the
capture from the terminal. The script reports numeric thresholds and leaves the
acceptance decision to the person reviewing the recording.

See the [product requirements](PRD.md), [engineering journal](JOURNAL.md),
[current status](STATUS.md) and the
[melee-pc research assessment](MELEE-PC-RESEARCH-2026-09-16.md).
