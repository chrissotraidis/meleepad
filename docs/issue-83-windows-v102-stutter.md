# Issue #83: Windows-built 0.4.1 v1.02 stutter and menu FPS drops

Issue [#83](https://github.com/chrissotraidis/meleepad/issues/83) reports
repeated stuttering in offline matches at Native (1×) resolution and 16–60 FPS
fluctuations in menus and character selection on an iPhone 15 Pro Max running
MeleePad 0.4.1 (build 47) built on Windows x64 with PadMint 0.6.14 and a USA
v1.02 disc image.

## Root causes

1. **Windows builds do not include the native v1.02 engine.**
   In `padmint.json`, the `native` stage (`scripts/build-native-engine.sh`,
   which builds `gGALE01r2_native.dylib` from `ref/melee-pc`) runs only on
   macOS because compiling the decompilation's `scalar_storage_order` currently
   uses Homebrew Darwin GCC and Xcode's iPhoneOS SDK. Windows runs only
   `scripts/build-padmint-module.py`, which packages `gGALE01r2_recomp.dylib`
   (the translated DolRecomp/ModernGekko engine). At launch,
   `MeleePadNativeHost +canRunRevision:discImagePath:` returns `NO` when
   `gGALE01r2_native.dylib` is absent, and `MeleePadGameViewController` falls
   back to `MeleePadCoreHost`. Matches on the translated engine remain CPU-bound
   on iOS even at 1× Native resolution.

2. **0.4.1 lacks PR #63's v1.02 yield-return idle fix.**
   `v0.4.1` (`main`) pins `RecompCore` `88657e9` (Slippi 3.7.0), whose
   `Data/Sys/GameSettings/GALE01r2.ini` omits `StaticRecompYieldIdlePC` and
   `StaticRecompYieldIdleCallers` from `RecompCore` `3b3ca79` (open draft
   PR [#63](https://github.com/chrissotraidis/meleepad/pull/63)). Without it,
   v1.02's DVD and sound-load wait loops call `lb_800195D0` directly from
   callers other than `0x801A4DAC`, so the idle skip never fires and menus and
   character selection drop to roughly 12–20 FPS.

3. **Compiler flags on Windows are not the cause.**
   Auditing `scripts/build-padmint-module.py`, `padmint/ios_module.py`, and
   `RecompCore/module-template/CMakeLists.txt` (and running `CheckIPOSupported`
   against PadMint's open-source iOS SDK and LLVM 22.1.8) confirms `-O2`,
   `-flto=thin`, `-mtune=apple-a15`, and `-ffp-contract=off -fno-fast-math` are
   active, matching the Mac translated-module flags.

4. **Diagnostic reporting gap.**
   `MeleePadCoreHost`'s `diagnosticSummary` omitted `engine=translated` (unlike
   `MeleePadNativeHost`, which reports `engine=native`), making diagnostic
   exports less clear about which engine ran.

## Replication

- Running `0.4.1`'s `moderngekko-run` on extracted USA v1.02 with
  `STATICRECOMP_NO_FALLBACK_JIT=1` and dispatch profiling in an isolated user
  directory for 15 seconds logged `secondary idle pc=8034b164`,
  `caller idle pc=800195d0 lr=801a4dac`, and no yield-return idle.
- Shutdown counters showed `native=8626023` dispatches with `caller_idle=0`,
  and top sampled dispatch PCs included `0x800195d0` (148), `0x800195ec` (145),
  and `0x80388b30` (138) — one of the exact wait-loop callers addressed by
  `StaticRecompYieldIdleCallers` in PR #63.

## Resolution and next steps

- **Done in this change:** `MeleePadCoreHost`'s `diagnosticSummary` now starts
  with `engine=translated`, and `tests/test-diagnostics.sh` checks both
  `engine=translated` and `engine=native` contracts.
- **Next for translated-engine menus/loads:** combine PR #63's yield-return
  idle (`RecompCore` `3b3ca79`) with Slippi 3.7.0 (`RecompCore` `88657e9`) in
  the maintained `RecompCore`/`ModernGekko` forks and ship in 0.4.2 after
  device retesting.
- **Next for 60 FPS offline matches from Windows:** implement the Clang
  `scalar_storage_order` lowering route for `ref/melee-pc` (`tools/browser/disc_lower.cpp`)
  with PadMint's open-source iOS SDK so Windows builds can produce
  `gGALE01r2_native.dylib`.

## Verification

Run the focused diagnostics check and the portable-module unit tests:

```sh
bash tests/test-diagnostics.sh
python3 tests/test-padmint-module.py
```

Full repository checks (`bash scripts/check-repository.sh`) require initialized
submodules per [BUILDING.md](BUILDING.md).
