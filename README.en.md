<div align="center">

<img src="assets/icon-candidates/switcher-flow-v6.png" width="88" alt="Claude Switcher">

# Claude Switcher

### Change accounts without losing your place.

A quiet macOS menu bar companion for Claude Desktop and Claude Code.<br>
Accounts, usage, sessions and network checks meet in one place.

[![Release](https://img.shields.io/github/v/release/liuquanqing/claude-switcher?label=release)](https://github.com/liuquanqing/claude-switcher/releases)
[![Platform](https://img.shields.io/badge/platform-macOS%2013%2B%20%C2%B7%20Apple%20Silicon-lightgrey)](https://github.com/liuquanqing/claude-switcher/releases)
[![License](https://img.shields.io/github/license/liuquanqing/claude-switcher)](LICENSE)
[![macOS checks](https://github.com/liuquanqing/claude-switcher/actions/workflows/ci.yml/badge.svg)](https://github.com/liuquanqing/claude-switcher/actions/workflows/ci.yml)

[![Download macOS DMG](https://img.shields.io/badge/macOS-Download_DMG-C66B4E?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.8/ClaudeSwitcher-1.3.8-arm64.dmg)

**1.3.8 Stable** · Apple Silicon · macOS 13+

[Download](#download) · [Features](#features) · [Quick start](#quick-start) · [Scope](#scope) · [中文](README.md)

</div>

<p align="center">
  <img src="docs/images/main-en.png" width="820" alt="Claude Switcher main panel">
</p>

> Claude Switcher is an unofficial community project and is not affiliated with Anthropic.<br>
> It continues from [l2succes/claude-switcher](https://github.com/l2succes/claude-switcher). See [CREDITS.md](CREDITS.md).

## A quieter way to move between accounts

Multiple Claude accounts often mean repeated sign-ins and a terminal that no longer shares the same working identity as Desktop.

Claude Switcher keeps that work in the menu bar: see the current account, check the conditions before a move, and use a dedicated Claude Code directory for each Desktop profile.

## Features

| | |
| --- | --- |
| **Account switching** | Keep separate Claude Desktop data directories for different working identities; click any account email to copy the full address. |
| **Desktop + CLI routing** | Route each subscription account to its own isolated `0700` CLI directory (no credential copying) via an installable per-invocation PATH shim that keeps Claude Desktop on native `~/.claude`, with opt-in same-owner sharing and hardened official OAuth login diagnostics. [Details](docs/design/cli-directory-link/README.md) |
| **Preflight** | Inspect the proxy, TUN interface, Claude domains and expected region before changing accounts. |
| **Background guard** | Observe explicitly confirmed subscription desktops while the panel is closed. |
| **Session sync** | Chain-based fork resolution, auto cutoff, wait-for-quit, post-write verification, plus backup, undo and restore for supported local desktop session indexes. |
| **Config awareness** | Detect Magpie and CC Switch configuration sources without taking over their secrets or exit flow. |
| **Usage at a glance** | Refresh Desktop subscription quota independently (falling back to weekly quota when no 5-hour limit applies) without background Keychain prompts. |

## Switch flow

```mermaid
flowchart LR
    A[Choose account] --> B[Check network and Desktop]
    B --> C[Preserve current state]
    C --> D[Switch Desktop account]
    D --> E[Update active CLI route directory]
```

Known failures, unknown states and unresolved conflicts stop the operation before account data is moved.

## Screens

Refresh subscription usage or check for updates directly in the footer. Global language, launch at login and prerelease preferences remain in Settings. Account names, session content, and paths stay as they are.

<table>
<tr>
<td align="center" width="50%">
<img src="docs/images/main-en.png" alt="English main panel" width="420"><br>
English
</td>
<td align="center" width="50%">
<img src="docs/images/main.png" alt="Chinese main panel" width="420"><br>
中文
</td>
</tr>
</table>

All account details in these screenshots are fictional. See [bilingual protection and copy-flow validation](docs/GLOBAL-LANGUAGE.md#验证记录).

## Download

Version 1.3.8 introduces per-invocation PATH CLI routing (replacing global `~/.zshenv` export so Claude Desktop stays on native `~/.claude`), zero-sharing isolated directories with opt-in verified `settings.json` snapshots, hardened official CLI OAuth sign-in (`--email` hint, clean proxy isolation, and structured failure diagnostics), chain-based Session Sync, Desktop quota refresh with weekly fallback, and click-to-copy full email addresses. See [release notes](docs/releases/1.3.8.md).

**[Download Claude Switcher 1.3.8 · macOS DMG](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.8/ClaudeSwitcher-1.3.8-arm64.dmg)**

For **Apple Silicon (M1 or newer) · macOS 13+**. Open the DMG and drag the app to Applications. Users on `1.3.7` or `1.3.8-rc.x` can also upgrade directly via the built-in updater.

[Release notes](https://github.com/liuquanqing/claude-switcher/releases/tag/v1.3.8) · [SHA256 checksums](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.8/SHA256SUMS) · [All releases](https://github.com/liuquanqing/claude-switcher/releases)

This release is Developer ID signed, notarized and stapled by Apple. Normal first-open and Keychain prompts may still apply. See [the installation guide](docs/INSTALL.md).

## Quick start

1. Download and verify the archive (or use "Check for Updates" from `1.3.7` / `1.3.8-rc.x`).
2. Move the app to Applications; back up or rename any previous copy first if you want to keep it alongside.
3. Follow the macOS first-launch prompts. System and Keychain permissions remain managed by macOS. See [installation guidance](docs/INSTALL.md).
4. Add an account, or switch to an empty account and sign in through Claude. Optionally install the automatic terminal PATH route from the menu so ordinary terminals follow account switches on the next `claude` invocation.
5. If you want background protection, confirm the region, proxy mode and desktop scope in Settings.

Keep only one Claude account manager active. This release and the original Claude Switcher share the same account directories.

## FAQ

<details>
<summary><strong>Does switching an account rewrite cloud conversations?</strong></summary>

No. Claude Switcher changes the active account by rotating local Claude Desktop data directories. Supported local session copies remain local indexes, not a cloud migration.

</details>

<details>
<summary><strong>Why do already-running CLI tasks keep their original identity?</strong></summary>

With the PATH routing shim installed, each new `claude` invocation resolves the active account's isolated directory at launch. Running CLI processes and any child `claude` processes they spawn keep their existing `CLAUDE_CONFIG_DIR` to avoid mid-task account flips; the next `claude` command you run in an open terminal immediately picks up the switched account.

</details>

<details>
<summary><strong>Which network modes are supported today?</strong></summary>

The current release supports Shadowrocket connection status and TUN interfaces in Automatic mode. Protected launch and switching stop when the proxy, TUN interface or expected region cannot be confirmed.

</details>

<details>
<summary><strong>Can it coexist with the original Claude Switcher?</strong></summary>

Rename or back up the original first to avoid replacing an app with the same filename. Both share the same account directories. Do not switch accounts in both apps at once or run two guards together.

</details>

## Scope

This release operates as a **switch gate and periodic observer**, alongside host-level network controls. Network isolation and immediate enforcement are still under separate validation and are not part of this release.

- Each subscription account defaults to an isolated `0700` CLI directory managed by the official Claude CLI without copying credentials across accounts; optional sharing stays off by default and uses a verified `0600` snapshot for `settings.json`.
- API-mode and unknown-mode desktops are not enrolled automatically.
- Session sync supports adapted local desktop indexes, not complete cloud chat migration.
- The background guard checks approximately every 10 seconds, so it cannot observe every event between checks.

## Validation

The public source currently passes 367 Core tests, 608 isolated controller checks, 15 Developer ID signing boundary tests, plus Developer ID signing, Apple notarization, stapling and Gatekeeper verification.

See [VALIDATION.md](docs/VALIDATION.md) and the [GitHub Actions workflow](https://github.com/liuquanqing/claude-switcher/actions/workflows/ci.yml).

## Build from source

Requires Xcode command-line tools with Swift 5.9 or later.

```bash
./build.sh
./build.sh test
scripts/package-release.sh
```

Contributors should read [AGENTS.md](AGENTS.md). Tests must use fictional data and temporary directories.

## Credits and license

With thanks to [Luc Succes](https://github.com/l2succes) and [l2succes/claude-switcher](https://github.com/l2succes/claude-switcher), plus the account-management and configuration-interoperability ideas shared by XueshiQiao/CCSwitcher, YOURSJEYO/claude-switcher, Magpie and CC Switch.

See [CREDITS.md](CREDITS.md) and [LICENSE](LICENSE).

<div align="center">

**Claude Switcher**<br>
Switch lightly. Keep working.

</div>
