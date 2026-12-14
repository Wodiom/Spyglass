<div align="center">

<h1>Spyglass</h1>

<p>Quick Look for the files Finder can't show: Markdown, code, notebooks, archives, apps and Google Drive documents, for anyone who presses Space in Finder and gets a blank icon.</p>

<a href="https://wodiom.com/spyglass/"><img src="https://wodiom.com/spyglass/assets/spyglass-og-3.jpg" alt="Spyglass previewing files in Quick Look" width="800"></a>

<p>
  <a href="https://github.com/Wodiom/Spyglass/releases/latest"><b>Download</b></a> ·
  <a href="https://wodiom.com/spyglass/"><b>Website</b></a>
</p>

<p>
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="macOS 14 or later">
  <a href="https://github.com/Wodiom/Spyglass/releases/latest"><img src="https://img.shields.io/github/v/release/Wodiom/Spyglass" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-PolyForm%20Shield%201.0.0-lightgrey" alt="License: PolyForm Shield 1.0.0"></a>
</p>

</div>

https://github.com/user-attachments/assets/54f7088c-d7a2-4084-adda-379b80cefda4

Select a file in Finder and press Space. Instead of a big icon, Spyglass shows you the file: rendered Markdown, highlighted code, a notebook with its plots, the inside of a zip, the signing details of an app. For Google Docs, Sheets and Slides synced to your Mac, it shows the real document.

## Install

With Homebrew:

```sh
brew install --cask magicelk235/magicelklabs/spyglass
```

Or [download Spyglass.dmg](https://github.com/Wodiom/Spyglass/releases/latest/download/Spyglass.dmg) and drag Spyglass to Applications.

Open Spyglass and paste your license key. It runs from the menu bar. Then select a file in Finder and press Space.

Spyglass updates itself in the background; you can turn that off in Settings.

For Google Drive previews on the Drive plan, open Settings from the menu-bar icon, go to Google Drive, sign in with Google, and give Spyglass Full Disk Access when it asks, so it can read your Drive folder.

## Requirements

- macOS 14 or later.
- A license key (see [Pricing](#pricing)).
- Full Disk Access, only for Google Drive previews.

## What it previews

- Markdown: GitHub-style rendering with tables, task lists, footnotes, alerts, math and Mermaid diagrams. Images next to the file show up too. R Markdown, Quarto and TextBundle files render the same way.
- Mermaid files: `.mermaid` and `.mmd` files show the diagram.
- Code: about 190 languages with syntax highlighting and line numbers, including scripts without an extension.
- JSON, XML, plist, YAML, TOML: minified JSON is reformatted with its key order kept, binary plists show as XML, and signed configuration profiles are unwrapped. JSON5, web app manifests and source maps open as JSON.
- Jupyter notebooks: Markdown cells, highlighted code, plots, tables, LaTeX and colored error tracebacks.
- Diffs and patches: colored hunks with one tab per file.
- Tables: TSV and JSON Lines as a sortable table. Xcode string catalogs show every key with its translations and how much of each language is done. HAR files list every request with its status, size and time.
- SQLite databases: every table and view, with column types.
- Archives: zip, tar, gzip, bzip2, xz, 7z, RAR, CAB, LHA, cpio, xar and ISO images, browsed without extracting. Java, Android, Python, NuGet, VS Code, Firefox and Chrome packages also show their name and version, and `.deb` and `.rpm` packages show their package details.
- Apps and installers: `.app`, `.ipa`, `.pkg`, `.dmg` and frameworks, with version, bundle ID, signing and entitlements.
- Developer bundles: XCFrameworks list their platform slices, Xcode archives their app and dSYMs, and dSYMs the UUID of each architecture. App extensions, kernel extensions and other plug-ins get the same card as an app.
- Binaries: executables, dylibs, object files and static libraries, with their architectures, minimum macOS and linked libraries. WebAssembly modules show their imports, exports and memory.
- Machine learning and data: safetensors, GGUF and NumPy files list their tensors with shapes and types, and Parquet files show their schema and row counts. Only the header is read, so multi-gigabyte files open instantly.
- EPUB books: cover, title, author, description and table of contents.
- Comics: `.cbz`, `.cbr`, `.cb7` and `.cbt` open on the cover; page through with the arrow keys or by clicking either side. ComicInfo details (series, issue, writer) show above the page.
- Design files: the flattened artwork from Procreate, Affinity, Sketch, Clip Studio Paint, Krita, OpenRaster and Figma files, with canvas size, layers and pages where the file records them. You don't need the app installed.
- Video macOS can't play: MKV, WebM, AVI and FLV play right in Quick Look, with a scrubber and a list of every video, audio and subtitle track. Spyglass uses the decoders built into macOS: H.264, HEVC, VP9, AV1 (on Macs with an AV1 decoder) and MPEG-4 Simple Profile video, and AAC, MP3, AC-3, E-AC-3, FLAC, Opus, Vorbis and PCM audio. Tracks in other codecs (Xvid and DivX with B-frames, VP8, Theora, MPEG-2, WMV, DTS, TrueHD) are named in the track list instead of played.
- Subtitles: SRT, WebVTT and ASS/SSA files as a searchable list of cues with their times, speakers and styles.
- Logs: `.log` files open at the end, with levels colored, timestamps dimmed (or hidden), and a filter for warnings and errors.
- `.env` files: every value is hidden until you click it, and each row has a copy button.
- Certificate requests and bundles: `.csr` files and PKCS #7 bundles (`.p7b`, `.p7c`) show subject, issuer, expiry, alternative names, key type and fingerprints, and whether the certificates form a chain. macOS keeps `.pem`, `.crt`, `.cer`, `.der` and `.p12` files for its own certificate preview.
- 3D models: glTF and GLB scenes you can rotate and zoom.
- Folders: a Finder-style list with icons, item count and total size.
- Torrents: files, trackers and the info hash.
- Links: `.webloc`, `.url`, `.inetloc` and `.fileloc` files show where they point.
- Google Drive: `.gdoc`, `.gsheet`, `.gslides`, `.gdraw`, `.gform` and `.gsite` files, plus link files some Drive clients write. Every one gets an info card. On the Drive plan, Docs, Sheets, Slides and Drawings show the real document; Google can't export Forms and Sites, so those keep the card.

| Markdown | Jupyter notebook |
| --- | --- |
| <img src="https://github.com/user-attachments/assets/5c82001a-75ca-45a6-928e-49698f435eae" alt="Spyglass previewing a Markdown file" width="420"> | <img src="https://github.com/user-attachments/assets/4607b175-85ff-470e-8fe3-056c83b65a88" alt="Spyglass previewing a Jupyter notebook with a plot" width="420"> |
| **Diff** | **App bundle** |
| <img src="https://github.com/user-attachments/assets/59bd3359-4d80-4d68-8184-49b0a6ead834" alt="Spyglass previewing a patch file" width="420"> | <img src="https://github.com/user-attachments/assets/2df055bd-d038-425d-9c7a-5c81955ab132" alt="Spyglass showing an app's version, signing and entitlements" width="420"> |

### In the preview

- ⌘F searches a code, Markdown, notebook, diff or data file preview (or click the magnifier in the top corner).
- Code blocks have a copy button. In a JSON file, clicking a key copies its path, like `.items[2].name`. In tables, ⌘C copies the selected rows.
- An open preview updates when you save the file.
- Settings lets you pick a light or dark theme, set the code font size, or switch off any format.

### Finder thumbnails

Finder thumbnails show the real thing too: rendered R Markdown, Quarto and TextBundle documents, 3D models, comic covers, design file artwork, a frame from MKV, WebM, AVI and FLV videos, and `.ipa` app icons.

### Files Spyglass leaves alone

macOS keeps `.txt` and `.csv` for its own preview, so Spyglass leaves those alone. If you have another Quick Look app installed and it wins for some file type, choose which one handles it in System Settings > General > Login Items & Extensions > Quick Look.

## Pricing

Spyglass is a paid app. It asks for a license key the first time you open it, and until it has one, Quick Look shows a note asking for the key instead of a preview.

| Plan | Price | Includes |
|---|---|---|
| Spyglass Pro | $9 once | Every format preview, for good |
| Spyglass Drive | $4 a month | Everything in Pro, plus rendered Google Drive documents and their Finder thumbnails |

A Drive membership that ends doesn't fall back to Pro; buy Pro to keep format previews.

If you bought Spyglass 1.0, your key still works and now includes Spyglass Drive at no charge.

Buy at [wodiom.com/spyglass](https://wodiom.com/spyglass/), then paste your license key into the window Spyglass shows when you open it (or later in Settings, under Plan). Polar keeps the key on your purchases page at [polar.sh/magicelklabs/portal](https://polar.sh/magicelklabs/portal); sign in there with the email you bought with. Keys bought on Gumroad before the move to Polar still work. Settings opens from the Spyglass menu-bar icon.

## Privacy

Format previews happen entirely on your Mac and never touch the network. Spyglass reads the file you're previewing and, when needed, files next to it (images in a Markdown file, sizes inside a folder). The only thing it keeps is a small tally of how many files you previewed this week, by format. File names aren't recorded. RAR, 7z and tar comics are unpacked page by page into a private temporary folder that's deleted when the preview closes.

Only two things leave your Mac. On the Drive plan, Spyglass asks Google for your own documents with read-only access and keeps the sign-in token in your Keychain. And when you press a Buy button in the app, the Polar checkout link includes your most-used format and a rough count of this week's previews, so we can tell which kinds of use lead to a purchase. Nothing is sent at any other time. There is no Spyglass server.

## Feedback and contributing

Found a bug or a file type Spyglass gets wrong? [Open an issue](https://github.com/Wodiom/Spyglass/issues). [CONTRIBUTING.md](CONTRIBUTING.md) covers bug reports, building from source and pull requests. Report security problems privately as described in [SECURITY.md](SECURITY.md).

## License

PolyForm Shield 1.0.0: free to use and modify; you can't use it to build a competing product. See [LICENSE](LICENSE). Copyright (c) 2026 Wodiom.
