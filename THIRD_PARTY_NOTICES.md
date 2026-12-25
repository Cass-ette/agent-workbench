# Third-party software

The root MIT license covers this project's original code. Third-party projects
retain their own licenses and copyright notices.

- The macOS client includes CPython 3.12.16 from
  [python-build-standalone](https://github.com/astral-sh/python-build-standalone/releases/tag/20261215).
  The PSF license is in each runtime's `lib/python3.12/LICENSE.txt`.
  The original runtimes retain their third-party notices.
- The macOS client vendors [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm).
  Its MIT license and source revision are in `Vendor/SwiftTerm/LICENSE` and
  `Vendor/SwiftTerm/UPSTREAM.md`.
- The Windows client uses Tauri, React, xterm.js and other dependencies declared
  in `windows/package.json`, `windows/package-lock.json`,
  `windows/src-tauri/Cargo.toml` and `windows/src-tauri/Cargo.lock`.
  Each dependency retains the license supplied by its upstream package.
- The macOS, Windows and Android conversation views bundle markdown-it and
  KaTeX for offline rendering. Their MIT license notices accompany the shared
  assets in `Resources/ChatMarkdown/vendor/` and the distributed clients.
- Android reads SSH pairing QR codes locally with JourneyApps ZXing Android
  Embedded 4.3.0 and ZXing Core 3.5.3 (Apache License 2.0). Windows uses
  `qrcode-generator` 2.0.4 (MIT, copyright Kazuhiko Arase) for SSH pairing.
- The macOS harness selector uses LobeHub Icons brand artwork (MIT, see
  `Resources/Harness/LICENSE`). Product marks belong to their respective owners.
- Antigravity CLI, Claude Code and Codex CLI are installed separately and retain their own
  licenses and service terms. This repository does not grant rights to those
  tools or to any model service.

- The optional relay uses SimpleWebAuthn, openid-client, ws and xterm.js.
  Versions and license identifiers are recorded in `relay/package-lock.json`.
  The browser bundles are served directly from the installed packages.
- The desktop Remote Control helper bundles Node.js 24.24.0 and the `ws` and
  `qrcode-generator` runtime packages. Their upstream notices accompany the
  private helper resources; Node's runtime notice is in `relay/LICENSE`.

The reference pricing JSON files are non-binding snapshots with source URLs.
They are not a promise of model availability or a billing receipt.
