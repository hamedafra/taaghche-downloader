# Taaghche Downloader

A [KOReader](https://github.com/koreader/koreader) plugin: search, browse and
download from [Taaghche](https://taaghche.com) — طاقچه, the Persian ebook store —
without leaving the reader.

Each reader signs in with **their own** Taaghche account. Nothing is baked in.

## What it does

- **Search** — `GET /v3/search`, one request per page, sorted by the store's own
  order (relevant · best-selling · shortest · cheapest · newest · popular).
- **Browse** — the four pages the store leads with: new releases, electronic
  books, *بی‌نهایت* picks, free books. Any other filter is one object away.
- **My library** — the store's four tabs: electronic, audio, bookmarked,
  *بی‌نهایت*.
- **A book screen** — cover, author, price, metadata, ISBN, description. Tap the
  author to search for them, the ISBN to copy it, the cover to see it full screen.
- **Three ways to take a book**, which are the three the app itself offers:

  | button | what it sends |
  |---|---|
  | دریافت رایگان از بی‌نهایت | `order/book` type `2` (Borrow) |
  | خرید دائمی کتاب / صوتی | `order/book` type `1` (FullBook) |
  | خواندن / شنیدن نمونه‌ی رایگان | `order/book` type `0` (PreviewBook) |

  Not a guess at the labels: the app's own order request model declares exactly
  `PreviewBook = 0, FullBook = 1, Borrow = 2`.
- **The cover goes inside the book.** A Taaghche epub carries **no images at all**
  — 40 files and not one jpg — so the download ends by rewriting the epub with
  the cover from `img.taaghche.com`: `cover-image` in the manifest, the EPUB 2
  metadata, a cover page first in the spine, and a `guide` reference.
- Covers in the list, fitted and fetched the way [zlibrary.koplugin](https://github.com/zlibrary-io/zlibrary.koplugin)
  does it, and paged by the menu rather than by a «next page» row.

## Install

[**taaghche.koplugin-0.2.0.zip**][release] — unzip it and copy the
`taaghche.koplugin` folder into KOReader's plugins directory, then restart
KOReader and find **طاقچه** in the main menu:

```bash
unzip taaghche.koplugin-0.2.0.zip -d /tmp/
scp -r -P 2222 /tmp/taaghche.koplugin root@<kindle>:/mnt/us/koreader/plugins/
```

Or take the folder straight out of this repo:

```bash
scp -r -P 2222 koreader/taaghche.koplugin root@<kindle>:/mnt/us/koreader/plugins/
```

[release]: https://github.com/hamedafra/taaghche-downloader/releases/latest

Then **طاقچه → ورود به طاقچه** and type your contact and password once. They live
in `<koreader>/taaghche.koplugin/config.lua` in plaintext on purpose: the login
body needs the password as a SHA-1 hex *and* as `plainPassword`, so a
hash-only store would mean re-typing it whenever the session expires.

Requires KOReader with `ffi/crypto` or a pure-Lua fallback — both are there, so
any build from the last few years works.

## How a download works

```
POST /mybook/v2/order/book        session — must be an *Android* one
  → downloadUrl, filePath, key, and indexData in the status-14 notification
indexData  →  AES-CBC → a 108-byte record  →  AES-CBC → the 16-byte key
GET  downloadUrl                  pre-signed, no auth
AES-128-ECB + PKCS#7              the wire form
```

Steps 1–4 run in a **forked child** so the UI keeps painting and a tap can cancel;
the child writes to a file whose name the parent already knows, so progress is
watched by reading that file rather than by driving a callback the child cannot
reach.

Two things in there are load-bearing and were found the hard way:

- **The session has to say `op:"Android"`.** The site's own login mints
  `op:"Site"`, which answers `indexData:""` forever and every download fails with
  a message saying exactly that.
- **`indexData` is two rounds of AES-CBC**, not the key. The reply's `key` field
  looks like it should be — it base64-decodes to 16 bytes which, decrypted with
  one of the build's obfuscation tables, give the *file's id* as a zero-padded
  decimal.

The crypto is pure Lua — AES, ChaCha20, base64 — with libcrypto as a fast path
when it is there. No shipped binary, no JIT assumptions.

`book.files[]` from the details endpoint lists every rendition with its
**plaintext** size, so the decoded byte count is checked before the temp file is
renamed over anything. That check has caught real mismatches.

## The harnesses

| | |
|---|---|
| `harnesses/lua/` | the crypto vectors and `test_crypto.lua`, which decrypts real containers |
| `harnesses/lua/smoke/` | the whole plugin off the device: KOReader stubbed, the live API real |
| `harnesses/kindle/` | `deploy.sh` (scp + a per-file md5 manifest), `probe.sh` (the modules under the Kindle's own luajit), `verify_epub.sh`, `screenshot.sh` (the framebuffer out of `/dev/fb0`, cropped to the panel) |

```bash
cd harnesses/lua/smoke
./run.sh              # local checks, no network
./run.sh --network    # browse, search, details, a login, and a whole download
```

`--network` ends by reproducing a known md5 through the entire chain — order →
indexData → keystr → fetch → decrypt — which is the one result that says the Lua
side matches the reverse-engineered scheme byte for byte.

`harnesses/kindle/verify_epub.sh` is the other half of that: it downloads through
the plugin's own chain **on the device**, then parses the rewritten zip's central
directory by hand and runs every entry through a CRC32. Reading an archive back
with libarchive does not say the archive is well formed; a wrong offset still
reads.

**310 checks** off the device, **41** on the Kindle.

## Notes

- `require("json")` in KOReader is **`common/json.lua`**, an lpeg decoder — not
  the dkjson sitting next to it.
- `ffi/sha2` returns the digest **already hex-encoded**, for `sha1` and `md5`
  alike. Hexing it again doubles every character and the server answers with a
  75-byte "your password is not correct".
- `(?i)` inline flags do not exist in LuaJIT's Lua 5.1 patterns and **fail
  silently**.
- A `separator = true` row marks the row the line goes **under**, not the one
  below the gap.
- Zip integers are little-endian, and a bare `)` in a Lua pattern closes the
  capture.

## Licence

MIT.

Taaghche Downloader is not affiliated with طاقچه. It talks to the same endpoints
the app and the site talk to.