#!/usr/bin/env bash
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"

git diff --check
python3 scripts/dependency-lock.py
python3 tests/test-dependency-lock.py
python3 tests/test-padmint-sdk-prerequisite.py
python3 tests/test-padmint-module.py
python3 scripts/test_slippi_enet_startup.py
for script in scripts/*.sh; do
  bash -n "$script"
done
for script in tests/*.sh; do
  bash -n "$script"
done
python3 tests/test-revisions.py
python3 tests/test-macos-modules.py
python3 tests/test-ios-slippi-build-inputs.py
python3 tests/test-slippi-rust-source.py
python3 tests/test-compare-slippi-replays.py
python3 scripts/test_slippi_incident_log.py
python3 scripts/test_slippi_account_cleanup.py
python3 scripts/test_slippi_replay_library.py
python3 tests/test-disc-availability.py
python3 scripts/test_slippi_network_diagnostics.py
tests/test-slippi-connection-quality.sh
python3 scripts/test_slippi_enet_disconnect.py
python3 scripts/test_frame_interval_summary.py
python3 scripts/test_classify_g5_intervals.py
python3 scripts/test_analyze_triggered_native_pcs.py
python3 scripts/test_lightweight_frame_timing_patch.py
python3 scripts/test_triggered_thread_sampler.py
python3 scripts/test_analyze_region_coverage.py
python3 scripts/test_analyze_stable_dispatch_regions.py
python3 scripts/test_analyze_dispatch_time_samples.py
python3 scripts/test_compare_dispatch_time_analyses.py
python3 scripts/test_summarize_frame_phase_windows.py
python3 scripts/test_analyze_dispatch_delta.py
python3 scripts/test_dispatch_sample_phase_patch.py
python3 scripts/test_dispatch_time_attribution_patch.py
python3 scripts/test_secondary_idle_preflight_patch.py
python3 scripts/test_caller_idle_preflight_patch.py
python3 scripts/test_analyze_dispatch_edge_traces.py
tests/test-input-pipe-encoder.sh
tests/test-benchmark-route.sh
tests/test-pipe-short-tap-latching.sh
tests/test-controller-mapping.sh
tests/test-controller-slots.sh
tests/test-slippi-delay-settings.sh
tests/test-diagnostics.sh
tests/test-offline-cheats.sh
tests/test-macos-diagnostics-export.sh
tests/test-macos-keyboard-profile.sh
tests/test-experimental-performance-config.sh
tests/test-native-frame-mode.sh
tests/test-iphone-touch-layout-defaults.sh
tests/test-touch-stick-accessibility.sh
tests/test-game-data-setup.sh
tests/test-extraction-progress.sh
tests/test-ios-audio-diagnostics.sh
tests/test-ios-external-pipe-input.sh
tests/test-ios-online-play-lobby.sh
tests/test-public-lobby.sh
tests/test-netplay-timebase-telemetry.sh
tests/test-netplay-canonical-boundary.sh
tests/test-netplay-internet-rooms.sh
tests/test-cross-platform-idle-policy.sh
tests/test-r2-yield-idle.sh
tests/test-static-recomp-loop-hoists.sh
tests/test-frame-workload-attribution.sh
tests/test-texture-pool-attribution.sh
tests/test-xfb-boundary-attribution.sh
tests/test-lockstep-cache-side-effect-skip.sh
tests/test-lockstep-loop-replay.sh
tests/test-lockstep-repeat-set.sh
tests/test-static-recomp-dispatch-burst-trace.sh
tests/test-ios-module-cpu-tune.sh
tests/test-ios-simulator-savestate-signals.sh
tests/test-capture-projection-trigger.sh
tests/test-g8-human-acceptance-harness.sh

prohibited=$(git ls-files | grep -vxE 'ref/(ModernGekko|melee-pc)' | grep -E \
  '(^|/)(ref|DerivedData|Provisioned|build[^/]*)/|\.(iso|gcm|ciso|rvz|wia|wbfs|gcz|dylib|ipa|xcarchive|mobileprovision|p12|pem|key|gci|sav|raw|profraw|profdata)$' || true)
if [[ -n "$prohibited" ]]; then
  echo "prohibited tracked material:" >&2
  echo "$prohibited" >&2
  exit 1
fi

if git grep -n -I -E \
  'BEGIN [A-Z ]*PRIVATE KEY|github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}' -- .; then
  echo "possible credential material found" >&2
  exit 1
fi

echo "Repository checks passed"
