# MeleePad

<p align="center">
  <img src="apple/ios/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="128" height="128" alt="MeleePad icon: an analog stick flicked inside a glowing octagonal gate">
</p>

<p align="center">
  <a href="https://github.com/chrissotraidis/meleepad/releases/latest"><img alt="Release 0.4.1" src="https://img.shields.io/badge/release-0.4.1-FF9F0A"></a>
  <img alt="iOS and iPadOS 16+" src="https://img.shields.io/badge/iOS%20%2F%20iPadOS-16%2B-0A84FF?logo=apple">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-0A84FF?logo=apple">
  <img alt="Native decompiled game code on v1.02" src="https://img.shields.io/badge/v1.02-native%20decompilation-30D158">
  <img alt="60 FPS on iPhone 14 and iPad Pro" src="https://img.shields.io/badge/60%20FPS-iPhone%20%26%20iPad-30D158">
  <img alt="Slippi 3.7.0" src="https://img.shields.io/badge/Slippi-3.7.0-21BA45">
  <img alt="Game data not included" src="https://img.shields.io/badge/game%20data-not%20included-FF453A">
  <a href="https://github.com/chrissotraidis/padmint"><img alt="Build MeleePad with PadMint" src="https://img.shields.io/badge/PadMint-build%20your%20own-3EB489"></a>
  <a href="https://discord.gg/xwHfUD2bxW"><img alt="Join the community on Discord" src="https://img.shields.io/badge/Discord-Join%20the%20community-5865F2?logo=discord&amp;logoColor=white"></a>
</p>

<p align="center">
  <a href="#get-meleepad"><strong>Get MeleePad</strong></a> ·
  <a href="#whats-new-in-041">What's new</a> ·
  <a href="#slippi-support">Slippi</a> ·
  <a href="#current-status">Status</a> ·
  <a href="#frequently-asked-questions">FAQ</a> ·
  <a href="https://discord.gg/xwHfUD2bxW">Discord</a>
</p>

**Super Smash Bros. Melee on iPhone, iPad and Apple Silicon Mac, at 60 FPS.**
MeleePad brings touch controls, controller support, Metal rendering and Slippi
online play to Melee. You build it from your own copy of the game.

Since 0.4.0, Original Melee on USA v1.02 runs on a native engine built from
[melee-pc](https://github.com/999sian/melee-pc), the completed decompilation of
Melee, by 999sian and contributors. On an iPhone 14 and an iPad Pro, a
10-minute four-player match held 60 FPS. v1.00, Slippi, Online Play and the Mac
app use the game's PowerPC code, translated ahead of time by
[DolRecomp](https://github.com/ExpansionPak/DolRecomp) and run on
[ModernGekko](https://github.com/ExpansionPak/ModernGekko), a Dolphin-derived
runtime. MeleePad provides the Apple app, controls and integration. See
[credits](#credits-licensing-and-contributing).

> [!NOTE]
> **AI disclosure:** MeleePad uses substantial AI assistance for code, tests,
> documentation, debugging and maintenance. The maintainer reviews accepted
> changes. Build, test and device records describe what was checked. Upstream
> authors are not responsible for MeleePad-specific changes.

## Get MeleePad

The app on the [releases page](https://github.com/chrissotraidis/meleepad/releases/latest)
contains no game code. [PadMint](https://github.com/chrissotraidis/padmint) builds
the game part on your own computer from your own disc and adds it.

You need an Apple Silicon Mac with full Xcode, [Homebrew](https://brew.sh), your
own Super Smash Bros. Melee USA (GALE01) v1.02 or v1.00 disc image, and
AltStore Classic, SideStore or Sideloadly. Once, in Terminal:

```sh
brew install ripgrep gcc
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
rustup toolchain install 1.88.0 --target aarch64-apple-ios
```

GCC compiles the native engine, and Rust builds Slippi's game module.

1. Download [PadMint](https://github.com/chrissotraidis/padmint/releases/latest)
   (0.6.12 or newer), unzip it and double-click `PadMint.command`.
2. In the PadMint page that opens in your browser, choose MeleePad and your disc
   image, then click **Make my copy**. PadMint builds the game module, the native
   engine and Slippi's module from your disc and saves your MeleePad IPA in your
   Downloads folder. Plan on 12 GB of free space and about 30 to 50 minutes.
3. Install the IPA with your sideloading tool. Then open MeleePad and import the
   same disc image: **IMPORT GAME DATA** on the Original Melee card, then
   **Import a Disc Image**.

The first launch on the native engine prepares graphics for two to five
minutes and shows "Preparing graphics" while it does.

**Updating:** install over your existing MeleePad with the same signing setup.
Saves, settings, controls and your Slippi account carry over.

**Mac app:** in PadMint, choose **This Mac** to get `MeleePad.app` in a zip. Move it
to Applications and choose your disc image under **Game Data**.

**No Mac? (experimental)** PadMint builds MeleePad for iPhone or iPad on
Windows 11 (x64 or ARM64) with Visual Studio 2022 Build Tools (**Desktop
development with C++**). The native engine is built only on a Mac, so a
Windows-built copy plays on the translated engine. Builds pass on Windows 11
ARM64, but a Windows-built copy hasn't been played on a device yet. See the
[portable module backend](docs/PADMINT-MODULE.md).

**On Linux (experimental).** PadMint 0.5.34 or newer builds MeleePad for iPhone or iPad on Linux (x64 or ARM64) the same way, from your own Super Smash Bros. Melee (GALE01) disc image. Install a C++ compiler first (`sudo apt install build-essential`, or `sudo dnf install gcc-c++`); PadMint checks for it, and for the libxml2 library its linker needs, before downloading anything. On 8 November PadMint 0.5.34 built it from the v0.3.0 release on Debian 12 ARM64 (885 s) and x86-64 (1,116 s, under Rosetta), in clean containers on a Mac; a Linux-built copy has not yet been played on a device. Installing the IPA still needs a Windows PC or Mac, because Sideloadly has no Linux version.

The IPA and the Mac app contain code made from your disc. Keep them for
yourself and never share them.

## What's new in 0.4.1

- **Native engine for v1.02.** Original Melee on USA v1.02 runs on melee-pc.
  On an iPhone 14 and an iPad Pro (M2), a 10-minute four-player match on Big
  Blue held 60 FPS with no frame over 20 ms. The home screen, ••• menu,
  controls, settings and memory card are unchanged, and existing v1.02 saves
  load as they are.
- **Slippi 3.7.0.** MeleePad's Slippi follows Slippi 3.7.0, the required version
  since 17 November 2026, so Slippi's servers accept it again. PadMint now builds
  Slippi's game module from your v1.02 disc.
- **New icon** and a home screen that fits a landscape iPhone.
- If the engine ever stops on its own, MeleePad returns to Home and says so.

See the [release notes](https://github.com/chrissotraidis/meleepad/releases) and
[older release notes](docs/releases/).

## Slippi support

PadMint builds Slippi's game module from your own v1.02 disc and Slippi's
public code. MeleePad 0.4.1 follows Slippi 3.7.0, and the Online Play menu opens
with your imported account. Slippi matches use the translated runtime. Full
online matches on 0.4.1 haven't been played yet. In September 2026, developer
builds completed real Unranked matches on the maintainer's iPad, with lag and
disconnects still under investigation. Project Slippi has not endorsed this
port.

Ranked follows Slippi's access rules, so a subscription prompt from Slippi is
expected. Direct, Teams and Party are enabled but haven't completed the same
match testing. macOS Slippi hasn't had the same hardware testing.

Before matchmaking, run **Home Settings → Slippi & Online → Slippi Connection
Check** (or **••• → Slippi & Online → Slippi Connection Check** in a game). It
makes three short requests to Slippi's website and shows a median response
time. It can't test matchmaking UDP or predict an opponent's ping. During a
match, a small warning below the menu button reports high peer ping, rollback
stalls or missing ping samples.

### Import your Slippi profile on iPhone or iPad

MeleePad imports your Slippi **account file, `user.json`**. A replay (`.slp`),
controller profile or profile link won't work, and MeleePad has no shared
account.

1. In Safari, open [Slippi's account export page](https://slippi.gg/online/enable),
   sign in and download `user.json`. If you download it on your Mac, AirDrop
   it to your iPhone or iPad and save it in **Files**.
2. On the home screen, tap **SET UP SLIPPI**, then **Import Account**, and
   select `user.json` in Files.
3. MeleePad starts Slippi. From then on the home card shows **PLAY SLIPPI**.
   Start with **Unranked**.

The home card shows anything still missing. Slippi needs a PadMint build from a
v1.02 disc, with your game data imported. **SET UP SLIPPI → Build
Instructions** explains a missing module.

Your account is saved in this device's Keychain, and Slippi gets a restricted
temporary copy while it runs. The downloaded file contains your login key, so
keep it private and never attach it to Discord posts or bug reports. You can
delete it from Files after importing.

If MeleePad says "Select your own Slippi user.json export," download a fresh
export and try again without editing it. "Native Slippi code set is incomplete"
or a missing-module message is about the build, and your profile is fine. See
[Slippi build requirements](docs/SLIPPI-BUILD.md).

## Current status

| Area | Working now | Known limits |
|---|---|---|
| iPhone and iPad | Metal gameplay, touch controls, controller mapping, the ••• menu, disc import, saves, settings and diagnostic export | Water, reflection and shadow rendering defects remain, and the full visual, audio, controller and lifecycle test matrix hasn't passed |
| Performance | On the v1.02 native engine, a 10-minute four-player Big Blue match averaged 60.0 FPS on an iPad Pro (M2) and 59.9 FPS on an iPhone 14, with no frame over 20 ms | The first launch prepares graphics for two to five minutes. v1.00 on the translated runtime slows down in heavy iPhone 14 scenes. Other iPhone models are untested |
| Slippi | Slippi 3.7.0, account import, the Online Play menu and the connection check | No full online match played on 0.4.1 yet |
| Mac | Native Apple Silicon app with Metal, keyboard and controller profiles, matches, saves and settings | Runs on the translated runtime |
| Distribution | Source and an unsigned IPA without game code. PadMint builds the game module, native engine and Slippi module from your disc | No App Store or TestFlight build. Game code is never distributed |

Evidence and remaining work are in [project status](docs/STATUS.md),
[the native engine record](docs/NATIVE-ENGINE-GOAL-LOOP.md) and
[technical debt](docs/TECH-DEBT.md).

## Frequently asked questions

<details>
<summary><strong>Is this emulation? Does it need a JIT?</strong></summary>

On USA v1.02, Original Melee runs melee-pc, the completed decompilation of
Melee compiled ahead of time as native ARM64 code. Nothing is translated or
interpreted while you play. The memory card keeps Dolphin's format, so saves
carry over.

v1.00, Slippi, Online Play and the Mac app use **static recompilation**.
DolRecomp turns the game's compiled PowerPC code into C on your Mac, Apple
Clang compiles it into an ARM64 module, and ModernGekko, built on a
Dolphin-derived runtime, supplies the console's memory, timing, disc, graphics,
audio and controller services. Neither path needs a JIT on iOS or iPadOS.

</details>

<details>
<summary><strong>Which disc image do I need?</strong></summary>

Your own **Super Smash Bros. Melee USA (`GALE01`)** image, v1.02 (recommended)
or v1.00. Use a raw ISO or GCM image, which both PadMint and the app accept.
PadMint also reads CISO. Slippi and the native engine need v1.02. MeleePad
checks the full image hash and rejects other images. See the
[version guide](docs/MELEE-VERSIONS.md).

MeleePad never downloads game data. A failed reimport keeps the previous
working data, and removing stored game data never touches saves or controls.

</details>

<details>
<summary><strong>Can I download a playable IPA?</strong></summary>

No. The release has the app without game code, and PadMint builds the game part
from your own disc. See [Get MeleePad](#get-meleepad).

</details>

<details>
<summary><strong>How do controls and settings work?</strong></summary>

The landscape touch layout has move and C sticks, L and R, A/B/X/Y/Z, Start and
an editable D-pad. The **•••** menu groups **Slippi & Online**, **Display**
(render scale, aspect ratio, FPS counter), **Controls** (mapping and touch
settings), **Offline Cheats**, **Game Data & Saves** and **Help & About**, with
**Exit to Home** at the bottom. A connected controller can hide the touch
overlay.

On the Mac, the built-in keyboard controls are:

| Action | Key |
|---|---|
| Move | W, A, S, D |
| Attack or confirm | J |
| Special or back | K |
| Jump | Space or U (I is the second jump button) |
| C-stick or smash attack | Arrow keys |
| Shield | Q or E |
| Grab | O |
| Start or pause | Return |

</details>

<details>
<summary><strong>Will an update keep my saves?</strong></summary>

Yes, when you install over the existing app with the same bundle identifier and
signing team. Changing either creates a separate app with empty data.

</details>

<details>
<summary><strong>Does multiplayer work outside Slippi?</strong></summary>

Experimentally. Private Room (eight-character room codes through Dolphin's
traversal service) and Direct IP are for tests with people you trust. Both
players need the same app build, game revision, modules and game data. Room chat
is temporary plaintext. These rooms have passed synchronized Mac and iPad
Simulator runs but no complete physical-device Internet match. See the
[Online Play guide](docs/ONLINE-PLAY.md) and the
[Private Room test guide](docs/PRIVATE-ROOM-TESTING.md).

</details>

<details>
<summary><strong>Where are the other answers?</strong></summary>

The [full FAQ](docs/FAQ.md) covers supported images, controllers,
multiplayer, privacy, connection troubleshooting, Slippi and device limits.

</details>

## Report a problem

Open **••• → Help & About → Report a Problem…** to review and share a
diagnostic package. Gameplay timing is recorded automatically, so note the
time and scene when a slowdown happens. Then
[open an issue](https://github.com/chrissotraidis/meleepad/issues/new) with your
device and OS version, touch or the controller you used, the steps that led to
the problem, and the reviewed diagnostic export. For Online Play reports, use
the [community test guide](docs/PRIVATE-ROOM-TESTING.md) template.

Never upload a game image, extracted game data, saves, signing material, IP
addresses or room codes.

## Build and contribute

Development uses an Apple Silicon Mac, Xcode 26 or 27, CMake, Ninja, Git,
ripgrep, Python 3, Homebrew GCC and Rust 1.88.0. In a clean checkout:

```sh
./scripts/bootstrap-dependencies.sh
./scripts/prepare-game.sh /path/to/GALE01.iso
./scripts/check-repository.sh
```

[Build instructions](docs/BUILDING.md) · [Slippi builds](docs/SLIPPI-BUILD.md) ·
[Contribution guidelines](CONTRIBUTING.md) · [Dependency pins](docs/DEPENDENCIES.md) ·
[Native engine](docs/NATIVE-ENGINE-GOAL-LOOP.md)

## Community and support

[Join the Discord](https://discord.gg/xwHfUD2bxW) for help and news. It is one
community for MeleePad and its sibling projects, such as KartPad, BlueWake and
SunPad. Ask about setup, building with PadMint and installing, share how it
runs on your device, and hear about new releases first.

Found a bug? [Open an issue](https://github.com/chrissotraidis/meleepad/issues)
with your device, its OS version and the steps that led to it.

## Credits, licensing, and contributing

The native v1.02 engine is [melee-pc](https://github.com/999sian/melee-pc) by
999sian and contributors, with Alex Scott's
[replay parity work](https://github.com/alexscott2718-gif/melee-pc-parity).
The translated runtime is [ModernGekko](https://github.com/ExpansionPak/ModernGekko),
by Hyperway, ExpansionPak and contributors, and
[DolRecomp](https://github.com/ExpansionPak/DolRecomp), on the
[RecompCore](https://github.com/ExpansionPak/RecompCore) /
[Dolphin](https://github.com/dolphin-emu/dolphin) runtime. The Apple integration
builds on [SunPad](https://github.com/chrissotraidis/sunpad). MeleePad
contributes the Apple app, controls, integration and game-specific fixes.

**Maintained dependency forks:** [melee-pc](https://github.com/chrissotraidis/melee-pc/tree/meleepad),
[ModernGekko](https://github.com/chrissotraidis/ModernGekko/tree/codex/meleepad-slippi-preview5),
[RecompCore](https://github.com/chrissotraidis/RecompCore/tree/codex/meleepad-slippi-preview5),
[DolRecomp](https://github.com/chrissotraidis/DolRecomp/tree/codex/meleepad-integration-20260914) and
[ENet](https://github.com/chrissotraidis/enet/tree/codex/meleepad-slippi-preview5).
Runtime and compiler changes live in these forks, selected through pinned
submodules. See [full credits](CREDITS.md), the
[source graph](docs/DEPENDENCIES.md), [third-party notices](THIRD-PARTY-NOTICES.md)
and [contribution guidelines](CONTRIBUTING.md).

MeleePad's integration code is licensed under [GPL-3.0-or-later](LICENSE).
Upstream files keep their original licenses, notices and authorship. This grants
no rights to Nintendo's game, generated game code, artwork or trademarks.

## Legal

MeleePad is an unofficial, fan-made project. It is not affiliated with, endorsed
by, or sponsored by Nintendo, HAL Laboratory or the Dolphin project. Super Smash
Bros. Melee and related names and marks are trademarks of Nintendo (and their
respective owners). This repository contains no game data, disc images, or
extracted assets. To use it, you need your own legally obtained copy of the
game, and you build it yourself on your own machine. Please don't share game
files or builds made from them.
