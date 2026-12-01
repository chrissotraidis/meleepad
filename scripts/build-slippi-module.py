#!/usr/bin/env python3
"""Build the Slippi game module (gGALE01r2_slippi_recomp.dylib) for a device.

Slippi's codes change the running game: Gecko writes and hooks patch its
text, and the code handler places the code set at 0x8065CC80. DolRecomp has
to compile that patched game. It is rebuilt here from the player's own v1.02
main.dol, Slippi's pinned GALE01r2.ini (scripts/fetch-slippi-data.py) and
config/slippi-module-patch.txt, which holds every word the codes change: the
text words they write (from the INI and bootloader.gct), the branch back from
each hook, and values Slippi's own code stores in its region. Nothing in the
patch comes from the game. The runtime checks every compiled block against
live memory before running it.

--ram regenerates the patch from a RAM capture taken after Slippi's menus
load (MELEEPAD_SLIPPI_RAM_CAPTURE in scripts/slippi-direct-probe.cpp), for a
new pinned code set.

Output: /tmp/meleepad-module-ios-device-r2-slippi/gGALE01_recomp.dylib, which
scripts/stage-ios-modules.py --slippi-module stages into the app.
"""
import argparse
import hashlib
from pathlib import Path
import re
import struct
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
V102_DOL_SHA256 = "dc21504513424350bda17a7c65e82371b45112a5dfc1e9f2749a8b7ab0eff646"
RAM_SIZE = 0x1800000
CODE_START, CODE_END = 0x8065CC80, 0x8066AF68
CODE_HEADER, CODE_FOOTER = bytes.fromhex("00d0c0de00d0c0de"), bytes.fromhex("ff00000000000000")
INI = ROOT / "ref/slippi-data/Sys/GameSettings/GALE01r2.ini"
INI_SHA256 = "2392fbc9da281eb8c8ceb5aa13222d45ea83e3cfd38389fec6e0705aead49609"
PATCH = ROOT / "config/slippi-module-patch.txt"
REQUIRED_CODES = ("Required: General Codes", "Required: Slippi Recording", "Required: Slippi Online")


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def text_sections(dol):
    """(file offset, address, size) of each DOL text section in use."""
    sections = []
    for index in range(7):
        offset, address, size = (struct.unpack_from(">I", dol, base + index * 4)[0]
                                 for base in (0, 0x48, 0x90))
        if size:
            sections.append((offset, address, size))
    return sections


def code_list():
    """The code set as the code handler receives it: Slippi's required codes."""
    data = bytearray(CODE_HEADER)
    in_gecko = active = False
    for line in INI.read_text().splitlines():
        if line.startswith("["):
            in_gecko = line == "[Gecko]"
        elif in_gecko and line.startswith("$"):
            active = line[1:].split(" [", 1)[0] in REQUIRED_CODES
        elif in_gecko and active:
            words = re.match(r"^([0-9A-Fa-f]{8})\s+([0-9A-Fa-f]{8})", line)
            if words:
                data += bytes.fromhex(words[1] + words[2])
    data += CODE_FOOTER
    if CODE_START + len(data) != CODE_END:
        sys.exit("the Slippi code set does not fill 0x8065CC80-0x8066AF68")
    return data


def unpatched_memory(dol):
    """Game text from the DOL and the code list at 0x8065CC80, by address."""
    memory = {}
    for offset, address, size in text_sections(dol):
        memory[address] = dol[offset:offset + size]
    memory[CODE_START] = code_list()
    return memory


def write_patch(dol, ram):
    lines = [f"# Words Slippi's code set changes in v1.02 memory; GALE01r2.ini {INI_SHA256}"]
    for start, data in sorted(unpatched_memory(dol).items()):
        live = ram[start - 0x80000000:start - 0x80000000 + len(data)]
        for word in range(0, len(data), 4):
            if data[word:word + 4] != live[word:word + 4]:
                lines.append(f"{start + word:08X} {live[word:word + 4].hex().upper()}")
    PATCH.write_text("\n".join(lines) + "\n")
    print(f"Wrote {len(lines) - 1} words to {PATCH}")


def slippi_dol(dol):
    """The player's DOL as Slippi's codes leave it in memory."""
    memory = {start: bytearray(data) for start, data in unpatched_memory(dol).items()}
    for line in PATCH.read_text().splitlines():
        if line.startswith("#"):
            continue
        address, word = int(line[:8], 16), bytes.fromhex(line[9:17])
        start = next(s for s, data in memory.items() if s <= address < s + len(data))
        memory[start][address - start:address - start + 4] = word
    dol = bytearray(dol)
    sections = text_sections(dol)
    for offset, address, size in sections:
        dol[offset:offset + size] = memory[address]
    free = next(i for i in range(7) if struct.unpack_from(">I", dol, 0x90 + i * 4)[0] == 0)
    while len(dol) % 32:
        dol.append(0)
    struct.pack_into(">I", dol, free * 4, len(dol))
    struct.pack_into(">I", dol, 0x48 + free * 4, CODE_START)
    struct.pack_into(">I", dol, 0x90 + free * 4, CODE_END - CODE_START)
    dol += memory[CODE_START]
    return dol


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dol", type=Path,
                        default=ROOT / "ref/ModernGekko-Template/extracted/Super-Smash-Bros-Melee-GALE01-r2/sys/main.dol")
    parser.add_argument("--ram", type=Path, help="regenerate the patch from this RAM capture")
    parser.add_argument("--work", type=Path, default=Path("/tmp/meleepad-slippi-codegen"))
    parser.add_argument("--build", type=Path, default=Path("/tmp/meleepad-module-ios-device-r2-slippi"))
    args = parser.parse_args()
    if sha256(args.dol) != V102_DOL_SHA256:
        sys.exit("Slippi needs the USA v1.02 main.dol; run scripts/prepare-game.sh with a v1.02 disc")
    subprocess.run([sys.executable, str(ROOT / "scripts/fetch-slippi-data.py")], check=True)
    if sha256(INI) != INI_SHA256:
        sys.exit("Slippi's code set is missing or unpinned; run scripts/fetch-slippi-data.py")
    dol = args.dol.read_bytes()
    if args.ram:
        ram = args.ram.read_bytes()
        if len(ram) != RAM_SIZE or ram[CODE_START - 0x80000000:][:8] != CODE_HEADER:
            sys.exit("expected a 24 MiB RAM capture taken after Slippi's menus load")
        write_patch(dol, ram)

    mg = ROOT / "ref/ModernGekko"
    compiler = mg / "build-desktop-tools-meleepad/dolrecomp"
    if not compiler.is_file():
        sys.exit("DolRecomp is missing; run scripts/prepare-game.sh first")
    args.work.mkdir(parents=True, exist_ok=True)
    fixture = args.work / "slippi-main.dol"
    fixture.write_bytes(slippi_dol(dol))
    generated = args.work / "codegen"
    subprocess.run([str(compiler), "--gamecube", "--cpu", "gekko", "-j8", str(fixture), str(generated)],
                   check=True)
    (generated / "generated/main.dol").write_bytes(fixture.read_bytes())

    # The build folder is shared by every MeleePad folder on this Mac, and
    # PadMint makes a new one for each version. CMake refuses a folder set up
    # from another source, so move that one aside (nothing is deleted), as
    # scripts/ios-build-core-device.sh does for the offline module.
    cache = args.build / "CMakeCache.txt"
    template = mg / "vendor/dolphin/module-template"
    if cache.is_file() and f"CMAKE_HOME_DIRECTORY:INTERNAL={template}\n" not in cache.read_text():
        earlier = args.build.with_name(args.build.name + time.strftime(".earlier-%Y%m%d-%H%M%S"))
        args.build.rename(earlier)
        print(f"Moved a Slippi module build from another MeleePad folder aside: {earlier}")
    subprocess.run(["cmake", "-S", str(mg / "vendor/dolphin/module-template"), "-B", str(args.build),
                    "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release",
                    "-DCMAKE_TOOLCHAIN_FILE=" + str(ROOT / "scripts/ios-device-toolchain.cmake"),
                    "-DCMAKE_SYSTEM_PROCESSOR=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=16.0",
                    "-DGAME_ID=GALE01", "-DGENERATED_DIR=" + str(generated / "generated"),
                    "-DGXRUNTIME_DIR=" + str(mg / "vendor/dolphin/GXRuntime"),
                    "-DCHASSIS_ABI_DIR=" + str(mg / "vendor/dolphin/Source/Core/Core/PowerPC/StaticRecomp"),
                    "-DRECOMPCORE_MODULE_TUNE_CPU=apple-a15"], check=True)
    subprocess.run(["ninja", "-C", str(args.build), "-j8"], check=True)
    module = args.build / "gGALE01_recomp.dylib"
    # Same identity rule as the offline module: the source executable's hash.
    Path(str(module) + ".dol-sha256").write_text(V102_DOL_SHA256 + "\n")
    print(f"Slippi module: {module}")


if __name__ == "__main__":
    main()
