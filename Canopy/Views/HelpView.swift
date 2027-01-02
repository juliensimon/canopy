import SwiftUI

/// Inline help showing rationale, keyboard shortcuts, and typical workflows.
struct HelpView: View {
    @Environment(\.dismiss) var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Header
                HStack(spacing: 12) {
                    Text("🌳")
                        .font(.system(size: 36))
                    VStack(alignment: .leading) {
                        Text("Canopy")
                            .font(.title)
                            .fontWeight(.bold)
                        Text("Coding agents in parallel, each in its own git worktree")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                // Why Canopy
                section("Why Canopy?") {
                    Text("""
                    When working with coding agents, you often want to run multiple tasks in parallel — a feature branch, a bug fix, and a refactor, all at the same time. But each session needs its own working directory to avoid conflicts.

                    Canopy manages this with **git worktrees**: lightweight checkouts of the same repo at different paths, each with its own branch. An agent runs in each worktree independently, and Canopy keeps them organized.
                    """)
                }

                // Typical workflows
                section("Typical Workflows") {
                    workflow(
                        "Start a new feature",
                        steps: [
                            "Add your project (⌘⇧P) — point to a git repo",
                            "Create a worktree session (⌘⇧T) — pick a base branch, name your feature branch",
                            "Canopy creates the worktree, copies .env files, and launches the agent",
                        ]
                    )
                    workflow(
                        "Resume work on an existing branch",
                        steps: [
                            "Click your project in the sidebar to see the project overview",
                            "Find the worktree and click \"Open\"",
                            "With Claude, Canopy goes on with that worktree's latest conversation. Other agents start a new one",
                        ]
                    )
                    workflow(
                        "Run parallel tasks",
                        steps: [
                            "Create multiple worktree sessions from the same project",
                            "Each session gets its own branch and agent",
                            "Switch between them using the tab bar or sidebar",
                            "Activity dots show which sessions are working, and which are blocked waiting on you",
                        ]
                    )
                    workflow(
                        "Clean up when done",
                        steps: [
                            "Go to the project overview and delete worktrees you no longer need",
                            "This removes the worktree directory and its branch",
                            "Canopy warns you about uncommitted or unmerged changes",
                        ]
                    )
                }

                // Tips
                section("Tips") {
                    concept("Command palette (⌘K)",
                            "Search sessions by name, branch, project, or anything that appeared in the terminal. Selecting a match that came from terminal content jumps to the session and highlights the results inline.")
                    concept("Text selection",
                            "Hold ⌥ Option while dragging to select text when Claude Code is running. Claude uses mouse reporting which hijacks normal selection — Option bypasses it.")
                    concept("Show transcript",
                            "Right-click a session → Show Transcript… for a scrollable read-only view of the conversation. Canopy reads what the agent saved and renders user/assistant turns with markdown formatting — much cleaner than the raw terminal output. Without a saved conversation it shows the last 500 KB of the terminal. The footer's Copy button (⌘⇧C) puts the formatted markdown on your clipboard.")
                    concept("Why the live terminal doesn't scroll with NO_FLICKER",
                            "CLAUDE_CODE_NO_FLICKER=1 switches Claude Code into the alternate screen buffer (DECSET 1049), which has no scrollback by terminal protocol design. The live viewport intentionally can't scroll back through past conversation in that mode — use Show Transcript to read history, or Cmd+F to search.")
                }

                // Concepts
                section("Key Concepts") {
                    concept("Project",
                            "A git repository you work with. Stores config for worktree setup: which .env files to copy, what to symlink, setup commands to run.")
                    concept("Worktree Session",
                            "A terminal running a coding agent in a git worktree — an isolated checkout with its own branch. Changes in one worktree don't affect others.")
                    concept("Plain Session",
                            "A terminal in any directory, not tied to a project or worktree. Good for one-off tasks.")
                    concept("Activity Dot",
                            "Green pulsing = working. Amber with a raised hand = blocked waiting on you, usually a permission prompt. Blue check = just finished. Gray = idle. This comes from the agent itself, through the terminal. For a program that reports nothing, the dot goes by output and silence.")
                    concept("Agents",
                            "A session runs Claude, Codex, Vibe, Pi or OpenCode. Choose the default in Settings → Agents, another one per project, or per session in the New Worktree Session sheet. To open an existing worktree with another agent, use the arrow next to Open. Canopy does not install agents: one that is missing is shown with the command that installs it.")
                    concept("Starting the Agent",
                            "New sessions start their agent with its configured flags. Turn this off in Settings → Agents, or per project, to get only a shell.")
                    concept("Session Resume",
                            "A tab stays on its own conversation. Canopy gives a new one its ID where the agent allows that, follows it when you start another with /clear or /new, and resumes that exact one afterwards. Opening a worktree that already has history goes on with Claude's most recent conversation there. Codex runs without its shared background server, so closing a tab really ends its work.")
                    concept("Per-Session Flags",
                            "The New Worktree Session sheet has a flags field for the chosen agent. Any flag of its command works, such as --model, --effort or --permission-mode for Claude. It overrides the project and global flags for that session only, so you can run one branch on a different model without touching its siblings. Leave it empty to inherit.")
                    concept("Session Info",
                            "Right-click a session for Session Info: working directory, branch, token counts, and — so you can check rather than assume — which agent and sandbox it runs in, and the exact flags it launched with.")
                    concept("Status Bar Session State",
                            "The status bar names the active session's Claude run: the model that produced its last turn, the reasoning effort, and how much context that turn had to read (for example opus-5 · xhigh · 402.3K). Hover for the exact token count and the full model ID. It is an absolute count rather than a percentage, because a 200k and a 1M context session look the same in the transcript and a percentage would be wrong for one of them. Model and effort follow the last completed turn, so /model and /effort show up on the next turn rather than immediately. After /clear the segment resets on its own.")
                    concept("Transcript Attribution",
                            "Show Transcript labels each Claude turn with the model and reasoning effort that produced it (for example opus-5 · xhigh). Older transcripts and models without an effort setting simply show less. Copy includes it, so a transcript pasted into an issue says which model wrote it.")
                    concept("Sandbox Backends",
                            "Isolation for sessions, set globally (Settings), per project, or per session (New Worktree Session sheet). Canopy sandbox works with every agent and is described below. The others are for Claude, and protect different amounts. Claude sandbox uses Claude Code's own macOS Seatbelt sandbox: nothing to install, resume works, but it confines Bash only, and restricts writes while leaving reads on a deny-list, so credentials stay readable. Docker Sandbox (legacy) runs Claude in an sbx microVM (requires Docker Desktop; always without permission prompts; type /resume to pick a conversation up again). Apple container runs it in a lightweight VM via Apple's container runtime (macOS 26+, Apple silicon; resume works) and is the strongest, because Claude sees only what is mounted. Sandboxed sessions show a shield icon in the sidebar — hover it to see which backend. For the VM backends, everything not explicitly mounted (SSH keys, Keychain, other repos, the rest of your home dir) stays out of reach — but not the mounted project and its main repo, or Claude's conversations, and outbound network stays open. An Apple container can't change your Claude settings and plugins, or the repository's git settings and hooks. In a repository's main folder it can still add files that change how git works there, so use a worktree for work you don't trust. Docker Sandbox can change the repository's git settings and hooks. See the User Guide for the full boundary. If a backend isn't ready when a session starts — for example the container runtime was stopped — Canopy prints the fix in the terminal instead of a cryptic error.")
                    concept("Canopy Sandbox",
                            "Runs the whole agent in a macOS sandbox. Nothing to install, and conversations resume. The agent can change its folder, the repository's commits and branches, its own files, package caches and temporary files. It can't read SSH keys, cloud sign-ins, browser data, shell history, the Keychain, or what you type in other tabs. It can't control other apps, change git hooks and git settings, or change what is checked out in worktrees that were there when it started. It is on for every agent except Claude, which keeps the setting you had. In Settings or for one project you can add folders that agents may change, and files they can't read. If the sandbox can't be set up, the agent doesn't start.")
                    concept("Signing In (Canopy sandbox)",
                            "Claude asks once for a token, because its usual sign-in is in the Keychain. Vibe, Pi and OpenCode have to be signed in first, in a session with the sandbox off.")
                    concept("What an Agent Can Still Do (Canopy sandbox)", """
                            • Read your other files and send them anywhere, because the internet is open. Hide what matters in Settings.
                            • Read keys in the variables of your shell and of other running programs.
                            • Use services on this Mac, such as a local database.
                            • Move every branch of the repository, including main.
                            • Change package caches and temporary files that other programs use later.
                            • Make other repositories inside its folder, or move some into a folder you added. Git obeys their settings when you use it there, or in the folder around them. This goes for containers too.
                            • Put something on your clipboard. Look at what you paste into a shell.
                            • Change project files that run commands, such as a Makefile, .githooks or .mcp.json. Look at the diff before you run them.
                            • Change its own files. A tool server added to ~/.claude.json also starts in a Claude without a sandbox. The same goes for the sign-in file of Pi and OpenCode, if it is a sign-in that has to be renewed.
                            """)
                    concept("What Doesn't Work (Canopy sandbox)", """
                            • Pushing with an SSH key or gh, unless you allow it in the project's settings. An agent can then use your SSH agent and GitHub sign-in everywhere.
                            • Signed commits. With an SSH key they work if pushing is allowed.
                            • Your SSH agent, if its socket is in a temporary folder where agents could replace it. The usual places are fine.
                            • Setting up a submodule for the first time. Commits don't work if the session's folder is itself a submodule.
                            • Removing a worktree with git. The folder goes, and git worktree prune in your own terminal does the rest.
                            • Sandboxes inside the sandbox. Use swift build --disable-sandbox.
                            • git init in a folder without a repository. Do it yourself before the session starts.
                            • Apps with windows, the iOS Simulator, containers, Spotlight, ps, sudo, disk images, Shortcuts, and pasting images with Ctrl+V. Builds and browsers without a window work.
                            • Claude's notes about other projects, and Codex's memories.
                            • Claude's background jobs, and a Claude that signs in with AWS keys.
                            • Undoing file changes in OpenCode. Being asked by Codex before each command.
                            Apple calls the tool behind it deprecated, but still ships it. Canopy tests the sandbox before the first agent starts.
                            """)
                    concept("Canopy's Own Git",
                            "Canopy also runs git, for example to make a worktree or to merge. It does that in a small sandbox too, because an agent can write what git runs. So the repository's hooks don't run then. Use a setup command for what a new worktree needs. A large file (Git LFS) that needs a sign-in to download stays a pointer: run git lfs pull in the worktree.")
                    concept("Sandbox Login (Apple container)",
                            "macOS keeps Claude's credentials in the Keychain, which the Linux VM can't read. Run /login once inside your first sandboxed session. Canopy keeps that sign-in for later containers, in a folder that is apart from your own ~/.claude.")
                    concept("Sandbox Image (Apple container)",
                            "The Apple container backend runs Claude inside an image you build once from Settings → Build Image. Claude Code is baked into the image with its auto-updater disabled, so its version is frozen until you rebuild. To pull a newer Claude Code, click Update (next to Build Image) — it rebuilds from scratch so the latest version is fetched.")
                }

                // Config
                section("Configuration") {
                    Text("""
                    **Settings** are stored at `~/.config/canopy/v2/settings.json`
                    **Projects** are stored at `~/.config/canopy/v2/projects.json`

                    Per-project agent settings (which one, automatic start, flags) override the global defaults. Edit a project to configure these.

                    Worktrees are created at `../canopy-worktrees/<project>/` by default, as siblings of your repo directory.
                    """)
                }

                Spacer(minLength: 20)
            }
            .padding(24)
        }
        .frame(width: 560, height: 600)
        .overlay(alignment: .topTrailing) {
            Button(action: { dismiss() }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(12)
        }
    }

    // MARK: - Components

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
                .font(.system(size: 13))
        }
    }

    private func workflow(_ title: String, steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .top, spacing: 6) {
                    Text("\(i + 1).")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, alignment: .trailing)
                    Text(step)
                        .font(.system(size: 12))
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func concept(_ title: String, _ description: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text(description)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 4)
    }
}
