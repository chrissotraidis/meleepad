#!/usr/bin/env bash
set -euo pipefail

# v1.02 loads waited at a third of speed until the yield-return idle (RecompCore #71 / 9851567).
# lb_800195D0 is the yield every wait loop calls; its return 0x800195EC idles only for these callers.
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
INI="$ROOT/ref/ModernGekko/vendor/dolphin/Data/Sys/GameSettings/GALE01r2.ini"
[ -f "$INI" ] || { echo "Pinned GALE01r2.ini is missing; run the dependency checkout first" >&2; exit 1; }

grep -Fxq 'StaticRecompCallerIdlePC = 0x800195D0' "$INI"
grep -Fxq 'StaticRecompCallerIdleLR = 0x801A4DAC' "$INI"
grep -Fxq 'StaticRecompYieldIdlePC = 0x800195EC' "$INI"
grep -Fxq 'StaticRecompYieldIdleCallerOffset = 12' "$INI"
callers="$(sed -n 's/^StaticRecompYieldIdleCallers = //p' "$INI")"
expected='0x801A4DAC,0x800161B0,0x8001771C,0x80018A08,0x80018C48,0x80018EB0,0x80018ED8,0x80018F14,0x80388B30,0x8038DB38'
[ "$callers" = "$expected" ] || { echo "Unexpected yield idle callers: $callers" >&2; exit 1; }
# The main loop's two frame-work calls must never idle.
for work in 0x801A4DBC 0x801A5034; do
  case ",$callers," in *",$work,"*) echo "Frame-work caller $work must not idle" >&2; exit 1 ;; esac
done

CORE="$ROOT/ref/ModernGekko/vendor/dolphin/Source/Core/Core/PowerPC/StaticRecomp"
grep -Fq 'MAIN_STATICRECOMP_YIELD_IDLE_CALLERS' "$ROOT/ref/ModernGekko/vendor/dolphin/Source/Core/Core/Config/StaticRecompSettings.cpp"
grep -Fq 'IsYieldIdle()' "$CORE/StaticRecompCore_Run.cpp"
echo "v1.02 yield-return idle checks passed"
