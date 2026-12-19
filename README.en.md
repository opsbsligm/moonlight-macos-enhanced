# Moonlight for macOS — Enhanced Edition

[![Build](https://github.com/opsbsligm/moonlight-macos-enhanced/actions/workflows/build.yml/badge.svg)](https://github.com/opsbsligm/moonlight-macos-enhanced/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/opsbsligm/moonlight-macos-enhanced)](https://github.com/opsbsligm/moonlight-macos-enhanced/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/opsbsligm/moonlight-macos-enhanced/total)](https://github.com/opsbsligm/moonlight-macos-enhanced/releases)
[![Platform](https://img.shields.io/badge/platform-macOS%2027%2B-lightgrey)](https://developer.apple.com/macos/)
[![License](https://img.shields.io/badge/license-GPL--3.0-green)](LICENSE)

A standalone enhanced macOS client derived from the [Moonlight Game Streaming Project](https://github.com/moonlight-stream), historically originating from [skyhua0224/moonlight-macos-enhanced](https://github.com/skyhua0224/moonlight-macos-enhanced). Since October 2026 this repository is the independent mainline and no longer syncs with any upstream.

> **Trademark notice**: This repository is a community-enhanced fork, unaffiliated with and not endorsed by the official Moonlight project ([moonlight-stream](https://github.com/moonlight-stream) / Moonlight Game Streaming Project). "Moonlight" is a trademark or name of its respective owners.

**What differs from the original, in one line**: keyboard and mouse input follow the same industrial-standard mapping used by Parsec, UU Remote and Steam Link, and that mapping is testable and diagnosable. Everything else — codecs, HDR, audio, controllers — comes from upstream. The mapping table, the design rules and the root causes behind the fixed issues are in [`docs/input-mapping-design.md`](docs/input-mapping-design.md); the head-to-head comparison is in [`docs/input-mapping-benchmark.md`](docs/input-mapping-benchmark.md).

## What it does

- GameStream / Sunshine host discovery and pairing
- H.265/HEVC and AV1 hardware decoding
- HDR, with a choice of HDR→SDR tone-mapping strategies (including a `No Exposure Shift` option)
- Multi-channel audio plus microphone streaming
- Virtual Xbox 360 controller, with device-identification fixes for Xbox Elite 2 and Betop Zeus pads
- Core HID high-precision mouse input, in both locked and free-pointer modes
- **Streaming sidebar**: the collapsed white grip is about 3×28 pt in a 14×48 pt target by default. Click to open or drag to any edge. With a local pointer, an edge dwell can open the bar or just highlight the grip, depending on your settings. In locked game mode use `⌃⌥C` by default. See the [pointer ownership design notes](docs/history/incidents/edge-sidebar-locked-entry-2026-09-28.md).
- **MetalFX upscaling** enlarges the decoded image, not the host resolution or bitrate. **VideoToolbox interpolation** adds intermediate frames, not source frames. It requires the enhanced Metal renderer, SDR, compatible hardware and a suitable stream size. Forcing interpolation relaxes only the refresh cadence check.
- A live performance overlay, plus the real state of the video pipeline — whether MetalFX and VideoToolbox frame interpolation actually took effect
- Chinese and English interfaces: menus, permission prompts and the log panel are all localised
- **A devices pane**: lists what is on the local USB bus, attributes each device to a specific reason (reserved class / local input device / no matching rule / precondition unmet), reports whether *this* build's signature could load a driver extension at all, and reads the host's claim as one of four answers — offered, refused, unreachable, or never asked. `unreachable` is deliberately not a refusal: no route, an error status, or an answer signed by a different machine all land there, and calling it a refusal would be reporting a decision nobody heard.

## Host compatibility

| Host software | Compatibility | Notes |
|---------------|---------------|-------|
| [Foundation Sunshine](https://github.com/qiin2333/foundation-sunshine) | ⭐ Recommended | Best support for microphone uplink, YUV 4:4:4, multi-channel audio and two-way clipboard for text and single images |
| [Sunshine (LizardByte)](https://github.com/LizardByte/Sunshine) | ✅ Supported | Most features work; some advanced paths are limited |
| GeForce Experience | ⚠️ Basic | Deprecated, and missing newer features such as microphone uplink |

## What it does not do yet

- **No USB device redirection.** The devices pane diagnoses only. A certificate alone cannot enable passthrough. The [host protocol](docs/usb-redirection-host-contract.md) is a proposal.
- **Requires macOS 27.0 or newer.** Earlier versions are not supported.

## Download and install

1. Download a DMG and its matching `.sha256` from [Releases](https://github.com/opsbsligm/moonlight-macos-enhanced/releases/latest). Use `arm64` on Apple Silicon. All builds require macOS 27.0+. The cross-compiled slices in `x86_64` and `universal` do not imply Intel Mac support.
2. In the download folder, run `shasum -a 256 -c Moonlight-macOS-Enhanced-arm64.dmg.sha256` for the arm64 image. Stop if verification fails.
3. Once you trust the source and see `OK`, quit the enhanced client and drag `MoonlightEnhanced.app` into Applications. It can coexist with the original `Moonlight.app`. Keep both.

> This build is ad-hoc signed, not notarized by Apple. macOS may block it. A checksum verifies file integrity, not developer identity. Grant permissions only as needed; do not reset them.

## Building from source

```bash
git clone --recurse-submodules https://github.com/opsbsligm/moonlight-macos-enhanced.git
cd moonlight-macos-enhanced
bash scripts/build.sh --debug
bash scripts/build.sh
```

The build script prepares dependencies. Without `--debug` it builds Release and packages a DMG. Release builds use Xcode 27.3 and the macOS 27.3 SDK. See the [build requirements](docs/contributing.md).

## Reporting a problem

**Copy the diagnostics report first.** `Settings → App → Debug Log → Copy Diagnostics Report…` puts a paste-ready report on the clipboard, and the pairing-failure popup carries the same button. If a mouse stopped moving, turn on `Settings → App → Debug Log → Input Diagnostics`, reproduce once, then copy — the switch has to be on during the reproduction, because the ledger records the session that was being watched.

Then add: which host software and version (Sunshine or GeForce Experience), whether Mos / BetterMouse / SteerMouse or another pointer utility is running, and the steps you took next to what you expected. What the report contains, why the switch comes first, and what is redacted before anything leaves the machine is in [`docs/diagnostics-report.md`](docs/diagnostics-report.md).

## Documentation

[`docs/README.md`](docs/README.md) indexes every document by reader, and [`docs/contributing.md`](docs/contributing.md) covers the gates — each one ships with a self-test, because a gate that has never failed is not evidence. Per-release detail with root causes is in [`CHANGELOG.md`](CHANGELOG.md), and the content archived off this page is in [`docs/history/rounds.md`](docs/history/rounds.md).

> Written in English: `input-mapping-benchmark.md`, `upstream-issue-status.md`,
> `windows-auto-signin-design.md`. Written in Chinese: `docs/README.md` and
> `contributing.md`, `diagnostics-report.md`, `input-mapping-design.md` and the two
> `usb-redirection-*.md` documents. A translation pull request for that second group would
> be genuinely welcome rather than politely declined.

## Screenshots

| Host list | App list |
|:---------:|:--------:|
| <img src="readme-assets/images/host-list.png" width="400" alt="Host list"> | <img src="readme-assets/images/app-list.png" width="400" alt="App list"> |

| Performance overlay | Connection manager |
|:-------------------:|:------------------:|
| <img src="readme-assets/images/performance-overlay.png" width="400" alt="Performance overlay"> | <img src="readme-assets/images/connection-manager.png" width="400" alt="Connection manager"> |

| Streaming overlay | Connection error |
|:-----------------:|:----------------:|
| <img src="readme-assets/images/streaming-overlay.png" width="400" alt="Streaming overlay"> | <img src="readme-assets/images/connection-error.png" width="400" alt="Connection error"> |

## Contributing

Fork → feature branch → commit in [Conventional Commits](https://www.conventional-commits.org/) form → pull request. Gate list, commit types and the version/tag convention are in [`docs/contributing.md`](docs/contributing.md).

## Contact

- 🐙 Issues: [opsbsligm/moonlight-macos-enhanced](https://github.com/opsbsligm/moonlight-macos-enhanced/issues) — please attach a diagnostic report, see [How to report](README.md).

This project is maintained independently; the contact details of the original author it
originated from are no longer the channel for this codebase.

## Acknowledgements

- [Moonlight Game Streaming Project](https://github.com/moonlight-stream) — the original upstream
- [skyhua0224/moonlight-macos-enhanced](https://github.com/skyhua0224/moonlight-macos-enhanced) — the origin this project started from (now independent)
- [Parsec](https://parsec.app) — reference for keyboard-mapping practice
- Every contributor and test player

## License

GPL-3.0 — see [LICENSE](LICENSE). Bundled third-party components: moonlight-common-c (GPLv3), OpenSSL (Apache 2.0), FFmpeg (LGPLv2.1+), SDL2 (zlib), MASPreferences (BSD-2-Clause), Roboto Font (Apache 2.0).
