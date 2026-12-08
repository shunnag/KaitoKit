"""Compare names in original Aminet archives with the distributor's member lists."""
import argparse
from collections import Counter
import hashlib
import html
import importlib
from pathlib import Path
import subprocess
import tempfile
from urllib.request import urlopen


SAMPLES = (
    ("docs/hyper/BibelGuide01", "de", "6aab0459bcf8183ae2383e7198cb9d7ab82ce36388c43c1381c76fc124474c1f"),
    ("misc/edu/DITO_Espanol", "de", "c760eabe4f0bae33fa96fba6662363769320c64dfda3ce7f78d48736f407098c"),
    ("misc/edu/DITOitalian", "de", "a371ba6fb71a64de679d2cae1878c82e13be9de4f37f92d339e34f74fa3e50b1"),
    ("biz/dbase/datagi21pd", "it", "a903b8fda6b7ea26541796bf7b3dd7dcfb919a8ec28b2f4cfe3b52025c8762cc"),
    ("docs/misc/FoundFranM", "fr", "4bc8f27b101768c49a0bf764309c2014f1648e1535a87ef72cb62c32dee00469"),
    ("docs/hyper/JarreGuideDemo", "fr", "9bff2769f180613229aed43f395d3247ed526f97727a068ae6d877935fa67c68"),
    ("docs/misc/ManualDOS3espa", "es", "fb9ac2fce64edf57beadb080e265200d5a6ff5bf420f17803647e46c55d33e1a"),
    ("misc/edu/Vocabulum", "de", "c1821225b8492fa9aa302ba99f1f8f6f6899f167aa5c2483c616e57c076a59a2"),
    ("docs/hyper/X-FAG230d", "fr", "f325f21945195b4927c0408e80d9e53a0d6750f63eaffbba93fec8751959fbfa"),
)


def obtain(target, url, fetch):
    if not target.is_file() and fetch:
        with urlopen(url, timeout=60) as response:
            data = response.read(4_000_001)
        if len(data) > 4_000_000:
            raise ValueError(f"Unexpected response size for {url}")
        target.write_bytes(data)
    return target.read_bytes()


def distributor_paths(page):
    # The member list uses UTF-8. Older text outside the listing can use Latin-1.
    block = page.split(b"<a name=contents>", 1)[1].split(b"</pre>", 1)[0]
    return [html.unescape(line.split(None, 9)[9].decode("utf-8"))
            for line in block.splitlines() if line.startswith(b"[")]


def verify(kaito, directory, fetch, package, language, digest):
    stem = Path(package).name
    archive = directory / f"{stem}.lha"
    original = obtain(archive, f"https://ftp.fau.de/aminet/{package}.lha", fetch)
    if hashlib.sha256(original).hexdigest() != digest:
        raise ValueError(f"Archive checksum differs for {stem}")
    listing = obtain(directory / f"{stem}-publisher.html", f"https://aminet.net/package/{package}", fetch)
    published = Counter(distributor_paths(listing))
    output = subprocess.check_output([kaito, "list", archive, "--raw"], text=True)
    records = [line.split("\t") for line in output.splitlines()]
    raw = [bytes.fromhex(row[-1]) for row in records]
    expected = [value.decode("latin-1") for value in raw]
    expected_paths = [value.replace("\\", "/") for value in expected]
    if (not published or published != Counter(expected_paths)
            or [row[5] for row in records] != expected_paths):
        raise ValueError(f"Member paths differ from the distributor's listing for {stem}")

    measure = importlib.import_module("measure-name-detection")
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8") as batches:
        batches.write("group\tlang\ttruth_iana\tk\thex1,hex2,...\n")
        batches.write(f"{stem}\t{language}\tiso-8859-1\t{len(raw)}\t{','.join(x.hex() for x in raw)}\n")
        batches.flush()
        for flags in (["--no-language"], [], ["--language", language]):
            result = subprocess.check_output(
                [kaito, "detect-encoding", "--archive", *flags, batches.name], text=True
            ).rstrip("\n").split("\t")
            decoded = [measure.cf_comparison_text(name, result[1])
                       for name in measure.decoded_fields(result[3])]
            if decoded != expected:
                raise ValueError(f"Detected text differs for {stem} with {flags}")
    non_ascii = {path for path in expected_paths if not path.isascii()}
    leaves = {path.rsplit("/", 1)[-1] for path in non_ascii}
    return stem, language, len(raw), len(non_ascii), sum(not leaf.isascii() for leaf in leaves)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kaito", type=Path)
    parser.add_argument("directory", type=Path, help="Directory for the archives and distributor listings")
    parser.add_argument("--fetch", action="store_true", help="Download missing public samples")
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    print("archive\tname_language\tentries\tnon_ascii_paths\tnon_ascii_basenames")
    for sample in SAMPLES:
        print(*verify(args.kaito.resolve(), args.directory, args.fetch, *sample), sep="\t")


if __name__ == "__main__":
    main()
