# CollabDock

[![CI](https://github.com/boris-w/collabdock/actions/workflows/ci.yml/badge.svg)](https://github.com/boris-w/collabdock/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey.svg)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-orange.svg)](https://www.swift.org)

[简体中文](README.md) | English

A macOS menu bar app that collects the GitHub PRs waiting for your review into one inbox. After you confirm, it dispatches a background review session through [Lody](https://lody.ai) (default) or your local Aries desktop app in an isolated git worktree, and tracks live status and context usage.

<p align="center">
  <img src="docs/images/en/showcase-02-pending-multiplatform-light.png" width="380" alt="Inbox">
  <img src="docs/images/en/showcase-07-detail-confirm-dark.png" width="380" alt="Confirmation before running">
</p>
<p align="center">
  <img src="docs/images/en/showcase-08-detail-rereview-dark.png" width="380" alt="Incremental re-review">
  <img src="docs/images/en/settings-stats-light.png" width="380" alt="Usage statistics">
</p>
<p align="center">
  <img src="docs/images/en/menubar-icons-peekcat.png" width="560" alt="Menu bar icon states">
</p>

## Features

- **GitHub inbox**: polls `/notifications` with `If-Modified-Since` (304 responses don't count against the rate limit). Falls back to the Search API if the token lacks the `notifications` scope (reconciling every 180 s, plus auto-sync when opening the popover after 60 s). You can also click `+` and paste a PR URL or `owner/repo#123`.
- **My PRs (review awareness)**: a dedicated "My PRs" tab lists your open authored PRs (including drafts) grouped by Changes Requested → Awaiting Review → Approved, showing each reviewer's effective verdict, pending reviewers, and unresolved discussion count. New reviews (approved / changes requested / commented) send native macOS notifications, mark the PR unread, and show a menu-bar indicator dot; filterable by review kind, bot ignore, and repository multi-select, with automatic archiving to Done once merged or closed (strictly read-only).
- **Trigger rules**: separate toggles for `@mentions` in PR comments (optionally requiring a keyword such as `review` or `cr`, with keyword bypass when you are already a reviewer), review requests, and team requests; repository allow/deny lists with `owner/*` wildcards; ignore draft PRs and bots.
- **Human confirmation & optional auto-start**: by default every task waits on the confirmation card so you can pick your review tool (Lody or local Aries), agent/provider, model, prompt preset, and project directory (with live prompt preview); switching tools on a single PR card never mutates your global default. You can also opt in to **Auto-Start Review** in Settings → Rules (off by default, following your global default tool) scoped by trigger kind and `owner/*` repository allowlist, pause/resume from the menu bar footer, or stop and reconfigure any auto-started run.
- **👀 reaction on review start**: once a review session is dispatched, CollabDock adds an `eyes` reaction to the triggering comment or PR (on by default; CollabDock's only GitHub write action per ADR-009 / ADR-010, and can be disabled for strictly read-only GitHub access).
- **Lody & local Aries orchestration**:
  - **Lody (default)**: uses the local `lody` CLI (automatically falling back to `npx -y lody@latest`) to sync workspaces, agents, models, local projects, and linked GitHub repositories. Tracks background session progress and jumps straight to Lody Desktop via `lody://` deep links.
  - **Local Aries**: connects over loopback (`127.0.0.1`) to discover ready providers (defaulting to Codex) and dynamic selectable models. GitHub PRs require a local Git checkout; CollabDock fetches and verifies the exact `headSHA` without modifying your branch, then defaults to an Aries-managed isolated worktree (with Aries owning worktree lifecycle/cleanup). Supports `aries://agent/<id>` handoff, live status monitoring, permission-wait indicators, cancellation, restart recovery, and usage syncing; surfaces explicit errors when Aries or a local checkout is unavailable and never silently falls back to Lody.
- **Isolated worktrees**: both Lody and Aries default to isolated worktrees so your active branch and uncommitted changes stay untouched; you can switch to the main directory per card or in Settings.
- **Incremental re-review** archives the previous card as "Moved to Round N" and marks the new card as Round N. Both Lody and Aries default to resuming the same tool’s session even after new commits. You can also start a new session with the follow-up or first-review template. Aries checks the target commit in the original session directory without changing branches or local edits. If the session is unavailable or verification fails, the card shows an error.
  - **Manual Aries follow-ups** can start a new turn after a cancellation. Clicking **Continue Aries Session** restores an archived session along with its workspace and project. CollabDock checks the original directory and target commit before and after restoration. Auto-start skips archived sessions and canceled turns.
- **Auto-archive**: once you approve on GitHub, or the PR is merged or closed, the item moves to "Done". PRs where you requested changes stay in the inbox marked "Awaiting Fix".
- **Usage stats**: local SQLite ledger tracks per-round Lody context usage (counting only incremental context added on continued rounds), duration, and estimated API cost, grouped by day, model, and repository; CSV export; USD or CNY.
- **English & Simplified Chinese UI**: follows macOS system language (falling back to English) or can be switched in Settings → Workspace.
- **Also**: native notifications, launch at login, pause, team config import/export (JSON).

## How it works

```text
GitHub notifications / review requests
  → trigger rules + SQLite de-duplication
  → menu bar inbox
  → you pick a Lody agent, model, and directory and confirm
  → refresh local refs / prepare isolated worktree → dispatch background Lody session
  → track live status & context usage → open in Lody Desktop to read and continue
```

Aside from the optional 👀 reaction when a review starts (on by default, toggleable), CollabDock keeps GitHub access read-only and never posts reviews, comments, or approvals itself; the review and any follow-ups live inside your Lody session.

## Security model

PR titles, comments, and commit messages are attacker-controllable input. CollabDock applies several layers:

1. **Human gate (default)**: nothing runs automatically out of the box — a Lody session starts only after you click confirm. When you opt into auto-start, it is restricted to selected trigger kinds and repository allowlists, and can be paused or stopped/reconfigured anytime.
2. **No permission escalation**: Lody follows the agent's own default mode unless you explicitly pick one; Aries omits `modeId` so each provider uses its default permission policy (never requesting bypass / full-access) and cards display "Needs Permission" whenever approval is required.
3. **Preview the full prompt** before dispatch. The message includes your rendered template and optional note. When resuming an Aries session, it also includes the previous and target commit SHAs and asks the agent to check `HEAD` first and review the target commit directly. Templates substitute only `{{pr_url}}`, `{{repo}}`, `{{number}}`, `{{head_sha}}`, and `{{previous_sha}}`. CollabDock never appends PR titles, descriptions, comments, or branch names.
4. **Credential & host-session isolation**: the GitHub token comes from `gh auth token` and is only sent inside the app process to the configured GitHub API host; Aries local credentials are only used over loopback `127.0.0.1` and never logged. `GITHUB_TOKEN`, `GH_TOKEN`, `GH_ENTERPRISE_TOKEN`, `ELECTRON_RUN_AS_NODE`, `LODY_*`, and `ARIES_*` variables are stripped before spawning subprocesses, and CLI commands start in a neutral temporary directory.
5. **Single minimal GitHub write**: the only write CollabDock can issue to GitHub is the 👀 reaction when a review starts (turn off the switch for zero writes). Trigger comment URLs must pass strict same-origin and path validation before receiving the reaction; otherwise it falls back to the PR on the API host so the token never leaves it. CollabDock never posts comments, pending reviews, or approvals.

Limits: the agent inside your Lody session still runs as your macOS user, with permissions and network access governed by that agent's configuration. CollabDock has no server and no telemetry; it only talks to the GitHub API and the local Lody CLI.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Requirements

- macOS 14 (Sonoma) or later
- To build from source: Xcode 16 or later (Swift 6 toolchain)
- [GitHub CLI](https://cli.github.com), logged in: `gh auth login`
  - Recommended: add the `notifications` scope with `gh auth refresh -s notifications` (without it, CollabDock falls back to the Search API with a 180 s interval)
- [Lody](https://lody.ai) CLI logged in (global `lody` or working `npx`; run `npx -y lody@latest login`), or local Aries desktop running with at least one ready provider
- `git`

## Install

Download the latest `CollabDock-<version>.dmg` from [GitHub Releases](https://github.com/boris-w/collabdock/releases) (Apple silicon and Intel), open it and drag CollabDock to Applications.

Or build from source:

```bash
git clone https://github.com/boris-w/collabdock.git
cd collabdock
make app        # builds build/CollabDock.app (ad-hoc signed)
make run        # build and launch
```

Drag `build/CollabDock.app` to `/Applications`. `make dmg` additionally produces `build/CollabDock-<version>.dmg` and prints its SHA256.

**Gatekeeper**: the app is not notarized. An app you built yourself usually opens directly. If you got a DMG or zip from somewhere else, macOS will block the first launch. Either:

- right-click the app in Finder → Open (on macOS 15 and later, go to System Settings → Privacy & Security and click "Open Anyway"), or
- run `xattr -dr com.apple.quarantine /Applications/CollabDock.app`

`packaging/homebrew/Casks/collabdock.rb` is a Homebrew cask template only; it is not published to any tap yet.

## Quick start

1. After launch, the CollabDock icon appears in the menu bar. Open Settings:
   - **Sources**: check that `gh` is logged in with the right account
   - **Lody**: choose your workspace, default Lody agent (e.g. Claude Code, Codex, Antigravity), model, and reasoning effort
   - **Workspace**: set interface language and directories to search for local clones (default `~/work`, `~/projects`), or bind `owner/repo` to a directory manually
   - **Rules**: adjust keywords and repository scope
2. When someone `@mentions` you in a PR comment (with a keyword) or requests your review, the PR shows up in the inbox with a notification. You can also import a PR with `+`.
3. Open the item, choose the Lody agent, model, effort, and directory (an isolated worktree is the default), and confirm.
4. Once dispatched, CollabDock tracks the session's live status and context usage; click "Open Lody" anytime to view the review and continue in Lody Desktop.

## Development

```bash
make build      # swift build (debug)
make test       # all tests
make test-unit  # unit tests only
make test-e2e   # end-to-end pipeline tests: fake GitHub HTTP + fake lody CLI + real temp git repo; no network or AI needed
make coverage   # all tests + CollabDockCore line-coverage gate (used by CI)
make run        # package the .app and relaunch
```

Debug builds include two developer entry points (not compiled into release builds):

```bash
# Render offscreen light/dark snapshots of the UI in both Chinese and English
swift run CollabDock --snapshot-dir /tmp/collabdock-snapshots

# Run the full Lody dispatch pipeline against a real PR (really calls the local Lody CLI)
swift run CollabDock --e2e-pr owner/repo#123 --agent claude --model opus
```

See [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## Project layout

```text
Sources/CollabDockCore/   Pure Swift library, no SwiftUI: read-only GitHub connector, rule engine,
                          Lody command building and output parsing, worktrees, SQLite storage, usage stats
Sources/CollabDockApp/    SwiftUI menu bar app: views, design system, system integration, DEBUG tools
Tests/CollabDockCoreTests/ Core unit tests
Tests/CollabDockAppTests/  App coordinator tests
Tests/CollabDockE2ETests/  End-to-end pipeline tests (fake GitHub HTTP + fake lody CLI + temp git repo)
scripts/                  Build .app / .dmg, generate the icon
packaging/homebrew/       Homebrew cask template
pm/                       Design docs (Chinese): PRD, architecture, ADRs, iteration log, changelog
```

Requirements (`REQ-xxx`), architecture decisions (`ADR-001` to `ADR-007`) and per-iteration notes live in [`pm/`](pm/README.md).

## Roadmap

- A second connector (e.g. GitLab merge requests, Feishu chats/docs). The core already abstracts `CollaborationSource`, with GitHub implemented first.
- Additional execution backends and CLI plugins under a redesigned architecture.
- Signed and notarized releases, a Homebrew tap, and auto-update.

## Notes

- The interface supports both English and Simplified Chinese (with English as the fallback language).
- This project is not affiliated with, endorsed by, or sponsored by Anthropic, OpenAI, Google, or Lody. Product names and trademarks belong to their respective owners.
- Costs and data handling of Lody and each AI agent are governed by that provider's terms.

## License

[MIT](LICENSE)
