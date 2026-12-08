#!/usr/bin/env python3
"""Build independent benchmarks of CLDR territory, unit, or other display names using local Unicode XML files."""
import argparse
from collections import defaultdict
import hashlib
from importlib import import_module
import json
from pathlib import Path
import random
import xml.etree.ElementTree as ET

corpus = import_module("make-name-corpus")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cldr", required=True, type=Path, help="directory containing CLDR common/main XML files")
    parser.add_argument("--kind", choices=("territories", "units", "display"), default="territories")
    parser.add_argument("--zh-subdivisions", type=Path, help="include Simplified Chinese CLDR subdivision labels in the unit benchmark")
    parser.add_argument("--out-dir", required=True, type=Path)
    args = parser.parse_args()
    if args.zh_subdivisions and args.kind != "units":
        parser.error("--zh-subdivisions requires --kind units")
    args.out_dir.mkdir(parents=True, exist_ok=True)
    members = defaultdict(list)
    sources = {}
    serial = 0
    with (args.out_dir / "names.tsv").open("w", encoding="utf-8", newline="\n") as out:
        out.write("id\tlang\ttruth_iana\thex\ttext\n")
        for lang, encodings in corpus.ENCODINGS.items():
            stem = {"zh-cn": "zh", "zh-tw": "zh_Hant"}.get(lang, lang.replace("-", "_"))
            path = args.cldr / f"{stem}.xml"
            xml = path.read_bytes()
            sources[path.name] = hashlib.sha256(xml).hexdigest()
            root = ET.fromstring(xml)
            if args.kind == "territories":
                nodes = [node for node in root.findall("./localeDisplayNames/territories/territory")
                         if len(node.get("type", "")) == 2]
            elif args.kind == "display":
                nodes = (root.findall("./localeDisplayNames/languages/language")
                         + root.findall("./numbers/currencies/currency/displayName")
                         + root.findall("./dates/timeZoneNames/metazone/long/generic"))
            else:
                nodes = root.findall("./units/unitLength[@type='long']/unit/displayName")
                if lang == "zh-cn" and args.zh_subdivisions:
                    subdivision_xml = args.zh_subdivisions.read_bytes()
                    sources["subdivisions/zh.xml"] = hashlib.sha256(subdivision_xml).hexdigest()
                    nodes.extend(ET.fromstring(subdivision_xml).findall("./localeDisplayNames/subdivisions/subdivision"))
            labels = sorted({node.text for node in nodes if (args.kind == "display" or not node.get("alt")) and node.text
                             and node.text != "↑↑↑" and not any(c in node.text for c in "\t\r\n")})
            for codec, encoding in encodings:
                for title in labels:
                    try:
                        raw = title.encode(codec)
                    except UnicodeEncodeError:
                        continue
                    if raw.isascii() or corpus.utf8_valid(raw):
                        continue
                    serial += 1
                    data = raw.hex()
                    members[lang, encoding].append(data)
                    out.write(f"r{serial}\t{lang}\t{encoding}\t{data}\t{title}\n")
    serial = 0
    with (args.out_dir / "archives.tsv").open("w", encoding="utf-8", newline="\n") as out:
        out.write("group\tlang\ttruth_iana\tk\thex1,hex2,...\n")
        for (lang, enc), names in sorted(members.items()):
            if len(names) < 10:
                continue
            rng = random.Random(f"region10/{lang}/{enc}")
            for _ in range(20):
                serial += 1
                out.write(f"g{serial}\t{lang}\t{enc}\t10\t{','.join(rng.sample(names, 10))}\n")
    hashes = {name: hashlib.sha256((args.out_dir / name).read_bytes()).hexdigest()
              for name in ("names.tsv", "archives.tsv")}
    split = {"territories": "CLDR-regions", "units": "CLDR-units", "display": "CLDR-display"}[args.kind]
    if args.zh_subdivisions:
        split += "-zh-subdivisions"
    summary = {"split": split, "encodings": [{"lang": l, "truth_iana": e} for l, e in sorted(members)],
               "files_sha256": hashes, "cldr_sources_sha256": sources}
    (args.out_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
