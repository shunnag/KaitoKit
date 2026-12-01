# Electron ASAR fixtures

`app.asar` and `root-link.asar` were written by the official `asar` CLI of @electron/asar 4.3.4
(MIT, installed with npm into a scratch prefix on the test host) from project-owned trees built by
`generate.py`: text files, an empty file, an executable, 70,000 random bytes, a `.node` file packed
with `--unpack '*.node'` (so only `app.asar` is stored; the `.unpacked` directory is not), and four
symbolic links (root level, nested into a sibling subtree, into the parent directory and to a
directory). `asar extract` is the independent reader oracle: `manifest.json` records the SHA-256
and size of every extracted file, the `readlink` value of every extracted link, and the raw `link`
values of the JSON header (relative to the archive root). `root-link.asar` stores a link to the
package root, which asar writes as an empty `link` value; `asar extract` itself fails on it (exit 1).
Hostile headers are built at test time (`AsarTests`).

```sh
npm install --prefix /tmp/asar-cli --cache /tmp/asar-npm-cache @electron/asar@4.3.4
python3 Tests/Fixtures/asar/generate.py /tmp/asar-cli/node_modules/.bin/asar
swift test --filter AsarTests
```
