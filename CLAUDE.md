# Canopy

macOS app for running parallel coding agents (Claude Code, Codex, Vibe, Pi, OpenCode) across git worktrees (version: see VERSION file).

## Build

- `swift build` — debug build. **Does NOT compile the test target**: a syntactically broken test file builds clean here and only fails under `swift test`.
- `swift test` — run test suite (1,051 tests, 79 suites; RealAgentTests and AgentMonkeyTests are skipped). Run this, not just `swift build`, before claiming anything works.
- `scripts/bundle.sh` — release build via Xcode; auto-generates BuildInfo.swift; installs to /Applications
- **Always run `scripts/bundle.sh` after code changes** — it archives via Xcode and installs to /Applications, which `swift build` does not do. It no longer dirties the tree: the committed `BuildInfo.swift` is restored on exit unless `--release` is passed. `--dry-run` stops before the archive.

## Architecture

```
Canopy/App/AppState.swift   — central @MainActor state (~1350 lines), all @Published UI state; +Launch, +Sandbox, +Conversations
Canopy/Models/              — Codable structs: Project, CanopySettings (+ SandboxBackend enum), AgentKind, Usage, PromptLibrary
Canopy/Services/Agents/     — AgentAdapter (all that differs between agents), five adapters, AgentEnvironment (asks the
                              login shell what is installed and where), Transcripts, TokenCounts
Canopy/Services/Sandbox/    — SandboxRules (what a session may touch), SandboxProfile (the same as Seatbelt rules),
                              SandboxFiles (a session's own folder), SandboxProof (tried before the first agent),
                              KeychainItem and SecretPipe (Claude's token), ContainerMounts (Apple container)
Canopy/Services/            — GitService, TerminalSession, TerminalSearch, AgentStatus (activity truth source: what
                              agents report through the terminal, OSC 7501), UsageService, StateFile (saved state),
                              NotificationService, SandboxChecker, ContainerImageBuilder, UpdateChecker. Claude only:
                              ClaudeAgentsService (which conversation a tab is on), SessionCostService (context size)
Canopy/Utilities/           — ClaudeSessionFinder (where Claude keeps a folder's conversations), ClaudeVersionChecker, ProjectColor
Canopy/Views/               — SwiftUI components. SandboxBackendUI (in EditProjectSheet.swift) is the
                              single source of sandbox picker labels and descriptions — do not re-type them
Tests/                      — Swift Testing suites (@Suite/@Test), NOT XCTest
```

## Testing

- Framework: Swift `Testing` (@Suite/@Test macros) — not XCTest
- Pattern: create temp repos via `NSTemporaryDirectory()` + `defer { cleanup }`
- `AppState(configDir:)` isolates sessions, projects **and** settings. Use it for anything
  settings-touching, or the test reads your real `~/.config/canopy/v2/settings.json` and passes
  locally while failing in CI (see `Tests/SettingsIsolationTests.swift`). A guard test bans a bare `AppState()`
- Integration tests shell out to real `git` CLI — no mocking
- `CANOPY_REAL_AGENTS=1 [CANOPY_SANDBOX=1] swift test --filter RealAgentTests` (or `=vibe,codex`) runs the installed
  agents against `Tests/FakeModelServer.swift`, also in Canopy's sandbox. Off by default: the normal suite does not run it. Use it after an agent's update
- `CANOPY_MONKEY=40 [CANOPY_SEED=33] [CANOPY_MONKEY_WINDOW=1] swift test --filter AgentMonkeyTests` does things at
  random to tabs with five stand-in agents. Off by default. Use it after changes to tabs, launching or conversations
- GitHub runs the suite with `--no-parallel` (three cores). To see here what a machine with few cores does:
  `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test`
- TDD: write tests first, run `swift test` at each step

## Key Patterns

- Git: shells out to `git` CLI (no Swift git library), always through `GitService`, which puts it in a sandbox:
  an agent can write the settings and hooks that git obeys
- Notifications: `UNUserNotificationCenter` — app is notarized; app icon shows automatically
- Persistence: JSON files at `~/.config/canopy/v2/{projects,settings,sessions,prompts}.json`; 1.x files one folder up are never written
- Usage: `UsageService` reads every agent's own files. Used = new input + cache writes + output; cache re-reads are apart
- Concurrency: strict Swift 6 @MainActor; use `Task { @MainActor in ... }` for background→main
- Three-tier resolution: both `sandboxChoice(for:)` and `agentFlags(for:)` resolve
  session → project → global. For flags, `nil` (inherit) and `""` (no flags) are different
- A session that can't run as chosen starts nothing (`launchPlan(for:)`): never another agent, never without its sandbox
- Conversation IDs are **assigned**, not discovered, except by Codex: for Claude `--session-id <uuid>` on first
  launch, `--resume` after. Check with the adapter's `isValidId` before shelling out, replace an established id
  only when this tab's own agent moved on, and persist an assigned id *before* the command is sent

## Secret Prevention

- Pre-commit hook runs `gitleaks` on staged files — requires `brew install gitleaks`
- Activate hooks once per clone: `git config core.hooksPath .githooks`
- CI also runs gitleaks on every push/PR (`.github/workflows/secret-scan.yml`)
- `.github/workflows/ci.yml` builds + tests + uploads coverage. Its `pull_request:` trigger has
  **no `branches:` filter on purpose** — with one, stacked PRs targeting a non-master branch got
  no CI at all and code reached master having only been built locally
- Common credential files (`.env.*`, `*.pem`, `*.p8`, `AuthKey_*.p8`, etc.) are gitignored

## Gotchas

- `BuildInfo.swift` is tracked and load-bearing (`release.yml` validates it against `VERSION`;
  AboutView and UpdateChecker read it). bundle.sh regenerates it transiently and restores the
  committed copy; only `bundle.sh --release` is meant to change it. Never edit it by hand
- SwiftTerm stderr redirected to /dev/null in CanopyApp.swift (suppress noise)
- SwiftTerm table rendering misaligns with cursor movements — known issue, deprioritized
- Sandbox disabled in entitlements (required for CLI access)
- Five sandbox choices: off, canopy (Seatbelt around the whole agent, all five agents), and for Claude only
  claudeNative (Seatbelt, Bash only), dockerSbx (legacy, no resume), appleContainer. Anything user-facing about
  them belongs in `SandboxBackendUI`
- What an agent obeys in its own folder (`ownFiles(in:)`) comes from the names in its *program*, not from what it
  writes while you watch. `RealAgentTests` reports new ones after an agent's update
- In a sandbox profile the last matching rule wins, and a rule names a path, not a file: also deny moving the
  folders around it. Resolve links (`realpath`) only in the part of a path that no agent can change: one session can
  leave a link that the next start would follow. Services of macOS are an allow list: whatever is not on it could act outside for an agent.
  Try each filter for real (a class ending in `-` matches everything). What a sandbox blocked: `log show --last 2m --predicate 'sender == "Sandbox"'`
- `VERSION` file is the single source of truth for version numbers
- `project.yml` is the XcodeGen config; run `xcodegen generate` to regenerate .xcodeproj
- `.claude/` is git-ignored (local Claude Code state not tracked)
