# framed Snappy fixtures

Project-owned text (with 1 / 2 / 3 byte periodic runs, so the encoder emits copies whose offset is
shorter than their length), random, empty and USTAR inputs compressed by snzip 1.0.5
(kubo/snzip, BSD-2-Clause, Homebrew bottle) with `-t framing2`, the framing of Google's
`framing_format.txt`. `generate.py` decodes every stream with the same CLI before storing it,
lists the chunks (type, length) and re-checks every masked CRC-32C with its own RFC 3720 CRC-32C,
then records archive / payload SHA-256 values in `manifest.json`. KaitoKit decodes Snappy with its
own Swift decoder, so snzip is the independent writer / reader oracle. Malformed streams and the
70,000-chunk stream are built at test time (`SnappyFrameTests`).

```sh
brew install snzip
python3 Tests/Fixtures/snappy/generate.py
swift test --filter SnappyFrameTests
```
