#!/usr/bin/env python3
"""Download Slippi's public Sys files that a Slippi build needs.

The Slippi code set (GameSettings/GALE01r2.ini), its bootloader and the GALE01
resource pack come from Project Slippi's Dolphin at the commit MeleePad's
Slippi adapter was derived from. Every file is checked against its pinned
SHA-256. Output: ref/slippi-data/Sys, which git ignores.
"""
import hashlib
from pathlib import Path
import sys
import urllib.request

COMMIT = "41a7a3a110ed52999486ae1901c8fbb9a63d4f13"
BASE = f"https://raw.githubusercontent.com/project-slippi/dolphin/{COMMIT}/Data/Sys/"
FILES = {
    "GameSettings/GALE01r2.ini": "b30b294df5c0d92deb3129afdfbc894a48aabeb1bce0cf92cce8c4e5408a2587",
    "bootloader.gct": "6beeb0d74f58eb7825ed9ceb60e3037f9a55f6265efc3a2085f3073ffe6b3680",
    "GameFiles/GALE01/GameSetup.dat": "2c7842f8864c962ea0e8b9e629552b36e2669b739c86d17ba5dae53d75ed9acc",
    "GameFiles/GALE01/GameSetup_gui.dat": "aa083e7ec6a7ad96c32efb474b6915242aeb0627c2fa6369b205783b844d701e",
    "GameFiles/GALE01/MnExtAll.dat.diff": "b6df247ddf12d0118d4b1deaf1d3cf8878ebb4d60b29fda7ad6a324246b05e22",
    "GameFiles/GALE01/MnExtAll.usd.diff": "c729c61a65d92aeaf4ab15ca7ec5a40ead336055b0defce9c74503e2651c9b18",
    "GameFiles/GALE01/MnMaAll.dat.diff": "4f38bfa9716064fd59315c26210ec6383b62ee0d4445beb9b6cca1f09134ea75",
    "GameFiles/GALE01/MnMaAll.usd.diff": "e0e261203e013f7e51c29f808165ca36dca10296c3e613b1b225e0a6d4978263",
    "GameFiles/GALE01/MnSlMap.dat.diff": "43860c806406b85e05d312401548ef7b0da15e62d44bbd279ff2885e4ea3ec27",
    "GameFiles/GALE01/MnSlMap.usd.diff": "dcf99eeaab8f981a2aad25e341eda79bc9b417dd098fc39ff20cb328fbc1510d",
    "GameFiles/GALE01/MxDb.dat": "58e96852c9b6a1ec1fe53b5de6c307465a72684094d6dbcd16dd89f6a29b76c5",
    "GameFiles/GALE01/MxScn.dat": "7012066e3e039b8f022582d59657d8206eebf13e4c39f4a56fe3b313cc9942bb",
    "GameFiles/GALE01/SdMenu.dat.diff": "b284732a79b787129704e81c110d9ac11210bc3e8f579e27e8e38525b656fe50",
    "GameFiles/GALE01/SdMenu.usd.diff": "00a92643e41af867dd22ba159f7ec022e6aa3b7288b537b2ba00cf162f5579cb",
    "GameFiles/GALE01/SdSlChr.dat.diff": "0194bcbb4fd26df4e499edd52ea7a64743a493515b07d6114cf378c8720a9405",
    "GameFiles/GALE01/SdSlChr.usd.diff": "fde2f393c405244f9100a0522a769d4fcce9e892dd9b87b0e0c38670ef132f38",
    "GameFiles/GALE01/SlippiCSS.dat": "f864eed3f494f1a1710760973f25a7f5be4bb3dc4fc4734c2a721ca62f4916f3",
    "GameFiles/GALE01/slpCSS.dat": "3b1a3f254b37cf5ce4f56b38d237d9809d0b11e72d05320f0e56fa3abd7a1692",
}
SYS = Path(__file__).resolve().parents[1] / "ref/slippi-data/Sys"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def main():
    for name, expected in FILES.items():
        target = SYS / name
        if target.is_file() and sha256(target.read_bytes()) == expected:
            continue
        with urllib.request.urlopen(BASE + name, timeout=60) as response:
            data = response.read()
        if sha256(data) != expected:
            sys.exit(f"{name}: downloaded file does not match its pinned SHA-256")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    print(f"Slippi Sys files ready: {SYS}")


if __name__ == "__main__":
    main()
