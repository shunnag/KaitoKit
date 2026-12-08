#!/usr/bin/env python3
"""Generate the small Mac Cyrillic / Windows-1251 initial-pair tables from two text collections."""
import argparse
from collections import Counter
from hashlib import sha256
from pathlib import Path
import re
import xml.etree.ElementTree as ET
from zipfile import ZipFile

# NLTK gives the Unicode UDHR translations as public domain. CLDR 48 annotations use Unicode License v3.
LANGUAGES = {"be": "bel", "bg": "bul", "mk": "mkd", "ru": "rus", "sr": "srp_cyrl", "uk": "ukr"}
UDHR_DIGEST = "0796c314b09a930c989c6f9d93d226af9af13feccd88496e196c743dd266c7f3"


def openings(text):
    words = set(re.findall(r"[\u0400-\u04ff]{2,}", text.lower()))
    return Counter(word[:2] for word in words)


def generate(archive, annotations):
    if sha256(archive.read_bytes()).hexdigest() != UDHR_DIGEST:
        raise ValueError("unexpected UDHR corpus revision")
    models = []
    with ZipFile(archive) as corpus:
        for language, tag in LANGUAGES.items():
            declaration = corpus.read(f"udhr2/{tag}.txt").decode("utf-8")
            tree = ET.parse(annotations / f"{language}.xml")
            labels = " ".join(item.text or "" for item in tree.iter("annotation"))
            models.append((openings(declaration), openings(labels)))

    def prefers(chosen, other):
        # Each source must independently attest two distinct words in the same
        # language. Keep both readings if any sampled language attests the other.
        return (any(a[chosen] >= 2 and b[chosen] >= 2 for a, b in models)
                and all(a[other] == 0 and b[other] == 0 for a, b in models))

    table = {"mac": [], "windows": []}
    for first in range(128, 256):
        for second in range(128, 256):
            raw = bytes([first, second])
            try:
                mac = raw.decode("mac_cyrillic")
                win = raw.decode("cp1251")
            except UnicodeDecodeError:
                continue
            if mac == win or mac[1] != win[1] or not all("\u0400" <= c <= "\u04ff" for c in mac + win):
                continue
            if not (mac[0].isupper() and win[0].isupper() and mac[1].islower()):
                continue
            for codec, chosen, other in [("mac", mac, win), ("windows", win, mac)]:
                if prefers(chosen.lower(), other.lower()):
                    table[codec].append(raw.hex().upper())
    for codec, pairs in table.items():
        print(f"    private static let {codec}CyrillicOpenings: Set<UInt16> = [")
        for start in range(0, len(pairs), 8):
            print("        " + ", ".join("0x" + pair for pair in pairs[start:start+8]) + ",")
        print("    ]")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("udhr_zip", type=Path)
    parser.add_argument("annotations", type=Path)
    args = parser.parse_args()
    generate(args.udhr_zip, args.annotations)
