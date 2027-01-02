# Canopy User Guide

## The problem

You're using Claude Code to build a feature. Halfway through, a critical bug comes in. You need to context-switch, but Claude is mid-conversation on your feature branch. You can't just `git checkout` -- Claude's changes are uncommitted, and even if they weren't, you'd lose the conversation context.

The manual workaround is:

```bash
# Create a separate checkout for the bug fix
git worktree add ../hotfix-auth -b fix/auth-crash main
cd ../hotfix-auth
cp ../myproject/.env .
ln -s ../myproject/node_modules .
npm install  # maybe
claude --resume <some-session-id>
```

Then do it again for the next task. And remember to clean up afterwards. And remember which Claude session was in which directory.

Canopy does all of this in two clicks.

## Core concepts

### Git worktrees

A [git worktree](https://git-scm.com/docs/git-worktree) is a linked checkout of your repository at a different path. It has its own working directory and its own branch, but shares the same `.git` object store as your main checkout. This means:

- Creating a worktree is fast (no clone, no copy of history)
- Each worktree has its own branch -- changes don't interfere
- Commits, branches, and stashes are shared across all worktrees
- You can have as many as you want

This is the foundation of parallel development. Instead of juggling stashes or having multiple clones, you just have multiple directories, each on a different branch. See [the Git docs on worktrees](https://git-scm.com/docs/git-worktree#_description) for more.

### Projects

A project in Canopy is a pointer to a git repository plus configuration for how to set up worktrees:

- **Files to copy**: Configuration files (`.env`, `.env.local`) that aren't tracked by git but are needed to run your project. Canopy copies them from the main repo into each new worktree.
- **Symlink paths**: Heavy directories (`node_modules`, `.venv`, `vendor`) that you don't want duplicated. Canopy symlinks them from the main repo.
- **Setup commands**: Shell commands to run after creating a worktree (`npm install`, `bundle install`, `make setup`).

### Sessions

A session is a terminal running in a directory. There are two kinds:

- **Worktree sessions**: Tied to a project and a git worktree. Canopy manages their lifecycle.
- **Plain sessions**: A terminal in any directory. Use these for one-off tasks.

### Agents

A session runs Claude Code, Codex, Vibe, Pi or OpenCode. When Canopy creates or opens a session, it can start the agent for you with your preferred flags (e.g., `--permission-mode auto` for Claude). Choose the agent in **Settings → Agents**, per project, or per session.

Canopy ties each tab to one conversation. It **assigns** the ID rather than guessing it: Claude launches with `--session-id <uuid>`, and every launch after that uses `--resume <id>` for that exact conversation. Vibe, Pi and OpenCode work the same way with flags of their own. Codex picks its own ID, and Canopy reads which conversation it has open.

This matters because a tab is bound to its own conversation: running the agent yourself in another terminal can't hijack it. When you start a new conversation in the tab, with `/clear` or `/new`, the tab follows. Canopy searches for a conversation in one case only: opening a worktree where Claude already has history goes on with the most recent one.

Codex and Vibe can share one background server between all their windows. Canopy starts them without it (`--no-daemon` for Codex, `VIBE_EXPERIMENTAL_SHARED_APP_SERVER=0` for Vibe), so it knows which conversation is in which tab, and closing a tab ends its work. Codex needs a version from September 2026 or later for this. If your Codex flags contain `--remote`, Canopy leaves that choice alone and cannot tell which conversation the tab is on.

### Sandbox modes

Canopy can run an agent inside a sandbox. There are four, and they **protect meaningfully different amounts**. The picker describes each one, and so do the sections below.

**Canopy sandbox** is a macOS sandbox around the whole agent. It works with all five agents, and it is on for Codex, Vibe, Pi and OpenCode unless you turn it off. Claude keeps the setting you had. The other three are for Claude only.

The two VM backends (Docker Sandbox and Apple container) give hard process isolation: your working directory is bind-mounted in, so file edits work normally, while everything not explicitly mounted — SSH keys, the Keychain, other repos, the rest of your home directory — is out of reach.

**Claude sandbox (Bash only)** is not a VM and does not mount anything. It is Claude Code's own macOS Seatbelt sandbox: cheapest to use, weakest boundary.

**If you want the strongest isolation, use Apple container.** It confines the whole Claude process at hardware-virtualisation level, with nothing reachable but the paths Canopy explicitly mounts. Canopy sandbox is the next best: it is around the whole agent too, but the agent can still read most of your files.

The backend can be set at three levels -- resolution order is **session → project → global**:

| Level | Where | Notes |
|---|---|---|
| Global | Settings (`Cmd+,`) → Claude Code → Sandbox picker | Default for everything |
| Per project | Edit Project → Override global Claude settings → Sandbox picker | Overrides global |
| Per session | New Worktree Session sheet (`Cmd+Shift+T`) → Sandbox picker | Overrides both, for that session only; "Use project default" inherits |

Canopy validates the required tools before enabling a backend and shows a specific fix (install command, `container system start`, kernel install) when something is missing. The same check also runs when a session launches, so if the backend stopped being ready in the meantime — for example the container runtime wasn't restarted after a reboot — the session prints the fix in its terminal instead of a cryptic runtime error.

#### Prerequisites

**Docker Sandbox (sbx)**
- macOS with [Docker Desktop](https://www.docker.com/products/docker-desktop/) installed and running
- `sbx` CLI: `brew install docker/tap/sbx`

**Apple container**
- **macOS 26+ on Apple silicon only**
- `container` CLI: `brew install container` (or the `.pkg` from [github.com/apple/container](https://github.com/apple/container/releases))
- Start the runtime once per boot: `container system start` (or `brew services start container` to keep it running)
- First run only: install the Linux kernel with `container system kernel set --recommended` (~16 MB download)
- Build the sandbox image once: **Settings → Build Image** (a few minutes; creates the default `canopy-claude` image). Later, **Update** rebuilds it to pull a newer Claude Code
- First sandboxed session only: run `/login` inside it (see below)

#### Canopy sandbox

The agent and every command it starts run under `sandbox-exec`, with a list of rules that Canopy writes for each session. **Nothing to install**, it starts in a few milliseconds, and session resume works. Canopy tries the sandbox out before the first agent starts, and if it can't be set up, the agent doesn't start.

| | |
|---|---|
| **It can change** | its folder, the repository's commits and branches, its own files, the caches of package managers, temporary files |
| **It can read** | everything else on your Mac, except what is in the next row |
| **It can't read** | SSH keys, cloud sign-ins, `gh` and git sign-ins, what you type in other tabs, `.netrc`, `.npmrc`, browser data, mail and messages, shell history, the Keychain, other agents' sign-ins, the addresses and passwords of servers that agents left running, and Canopy's own files |
| **It can't change** | git hooks and git settings, the agent's own settings, plugins, skills and hooks, Claude's notes and conversations of other projects, the `.git` file of any worktree, and what is checked out or staged in the repository's other worktrees, if they were there when the session started |
| **It can't do** | open or control other apps, see the clipboard, signal or inspect other programs, type into another tab, talk to Docker, Apple's containers, the iOS Simulator, tmux or your SSH agent, turn a folder without a repository into one, leave a job behind for macOS to start |

In **Settings → Agents**, or for one project, you can add folders that agents may change, and files and folders they can't read. The git repositories in an added folder stay as they are, if they were there when the session started. In a folder with more than 100,000 files, agents can't move or delete folders.

- **Signing in**: Claude's usual sign-in is in the Keychain, which the sandbox closes. So Claude asks once for a token, and Canopy keeps it in the Keychain. Not needed with an API key. Sign in to Vibe, Pi and OpenCode first in a session with the sandbox off
- **Pushing**: off, because an agent that can use your SSH agent or GitHub sign-in can use them everywhere, also to sign in to this Mac if Remote Login is on. You can allow it in the project's settings
- **Agent flags**: Codex has a sandbox of its own, which can't run inside this one, so Canopy turns it off there. That also means Codex doesn't ask before each command

**What an agent can still do in it:**

- Read your other files and send them anywhere, because the internet is open. Hide what matters
- Read keys in the variables of your shell and of other running programs
- Use services on this Mac, such as a local database
- Move every branch of the repository, including `main`
- Change what is checked out in a worktree that was made after the session started, and in submodules of the main folder
- Put something on your clipboard. Look at what you paste into a shell
- Change package caches and temporary files that other programs use later
- Make other repositories inside its folder, or move some into a folder you added. Git obeys their settings when you use it there, or in the folder around them
- Change project files that run commands, such as a `Makefile`, `.githooks` or `.mcp.json`. Look at the diff before you run them
- Change its own files. A tool server added to `~/.claude.json` also starts in a Claude without a sandbox. The same goes for the sign-in file of Pi and OpenCode, if it is a sign-in that has to be renewed
- Leave behind a copy of a Vibe plugin that you don't have yet, if it knows exactly what will be in it. Vibe doesn't look into copies that are there

**What doesn't work in it:**

- Signed commits. With an SSH key they work if pushing is allowed
- Your SSH agent, if its socket is in a temporary folder where agents could replace it. The usual places are fine
- Setting up a submodule for the first time. Commits don't work if the session's folder is itself a submodule
- Removing a worktree with git. The folder goes, and `git worktree prune` in your own terminal does the rest
- Sandboxes inside the sandbox. Use `swift build --disable-sandbox`
- `git init` in a folder without a repository. Do it yourself before the session starts
- Apps with windows, the iOS Simulator, containers, Spotlight (`mdfind`), `ps`, `sudo`, disk images, Shortcuts, and pasting images with `Ctrl+V`. Xcode builds, Gradle and browsers without a window work
- Claude's notes for every project (`agent-memory`), and Codex's memories
- Claude's background jobs, and a Claude that signs in with AWS keys
- Undoing file changes in OpenCode
- Connecting Claude to your editor with `/ide`
- Vibe plugins that save data of their own, after the first time
- An agent that is only an alias or a function in your shell

Apple calls `sandbox-exec` deprecated, but still ships it, and Claude Code and Codex use it too.

**Canopy's own git** also runs in a small sandbox, for example when it makes a worktree or merges, because an agent can write what git runs. So the repository's hooks don't run then: use a setup command for what a new worktree needs. A large file (Git LFS) that needs a sign-in to download stays a pointer until you run `git lfs pull` in the worktree.

#### Claude sandbox (Bash only)

Claude Code's own sandbox, built on macOS Seatbelt. **Nothing to install** — no image, no daemon, no Docker. Session resume works, because Claude runs as an ordinary host process and its transcripts land in the usual place.

The command becomes `claude --settings '{"sandbox":{"enabled":true,"failIfUnavailable":true,"allowUnsandboxedCommands":false,"filesystem":{"denyRead":["~/.config/canopy"]}},"permissions":{"deny":["Read(~/.config/canopy/**)"]}}' [claude-flags]`.

- `allowUnsandboxedCommands: false` is set explicitly because the CLI **defaults it to true**. Without it, a command the sandbox denies is simply retried outside the sandbox — and Canopy's default `--permission-mode auto` approves that retry automatically, which would make the sandbox advisory
- `--settings` *merges* with your own settings, so your `allowedDomains`, `excludedCommands` and filesystem allowlist still apply. Widen the allowlist in-session with `/sandbox`
- `failIfUnavailable: true` makes Claude stop when it can't set up its sandbox. Without it, Claude shows a warning and goes on without one
- Only the last `--settings` counts, so a session whose Claude flags have one too doesn't start. Put those settings in `.claude/settings.local.json` in the folder
- Nothing is written to disk; the settings are passed inline

**Why "Bash only".** Claude Code wraps each shell command it runs in `sandbox-exec` — roughly `/usr/bin/sandbox-exec -p <profile> <shell> -c <command>` — so the Seatbelt profile applies to that child process and nothing else. Read, Edit and Write are ordinary in-process file operations in Claude itself, which nothing wraps; they are governed by the permission system instead. This is a design choice, not a Seatbelt limitation: Seatbelt can confine an entire process, but doing so would also confine Claude's own work (writing transcripts to `~/.claude`, reading config, reaching the API), which would need a profile permissive enough to weaken it for everything.

The practical consequence: **anything Claude does without shelling out is not in the sandbox at all.**

**Know what else this does not do.** Writes are confined to an allowlist, but **reads are governed by a deny-list**, so `~/.ssh` and `~/.aws/credentials` remain readable (verified against the shipping CLI). It shares the kernel, your user session and the TCC context. Upstream is explicit that it "reduces risk but is not a complete isolation boundary".

#### Docker Sandbox (sbx) — legacy

Runs Claude inside a [Docker Sandbox](https://docs.docker.com/ai/sandboxes/) microVM. The command becomes:

```
sbx create --name <name> [sbx-flags] claude . ['<main-repo>']     # first launch in this folder
sbx run --name <name> claude -- [claude-flags]                    # every launch
```

Each folder gets one sandbox, called `canopy-<folder>-<code>`. Closing the tab or quitting Canopy stops it, and the next launch starts it again with everything installed in it. `sbx ls` lists them, and `sbx rm <name>` deletes one, along with its conversations. The sandbox flags apply when a sandbox is made, so delete it after changing them.

- **There are no permission prompts.** `sbx` starts Claude with `--dangerously-skip-permissions`, whatever your Claude flags say
- **Canopy does not resume the conversation.** It stays inside the microVM, so a relaunched session starts empty. Type `/resume` to pick it up. This is the only backend without automatic resume, which is why the picker labels it legacy
- Worktree sessions pass the project's main repository as an extra sbx workspace. Without it the worktree's `.git` file points at a path that doesn't exist inside the sandbox and **every** git command fails
- **It can change the repository's git settings and hooks.** Git runs those on your Mac the next time you use it there. An Apple container can't

#### Apple container

Runs Claude inside a lightweight VM using Apple's open-source [container](https://github.com/apple/container) runtime -- no Docker Desktop needed.

Unlike sbx, `container` is a generic runtime, so an image is needed. The image name defaults to `canopy-claude`; click **Build Image** in Settings to create it (one-time) from Canopy's built-in recipe:

```dockerfile
FROM node:22-slim
RUN apt-get update && apt-get install -y git ripgrep curl ca-certificates && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://claude.ai/install.sh | bash
ENV PATH="/root/.local/bin:$PATH" LANG=C.UTF-8 LC_ALL=C.UTF-8 DISABLE_AUTOUPDATER=1
```

Claude Code is installed with the native installer (not npm) on purpose: the container starts with a copy of your `~/.claude.json`, which declares a native install, so `/doctor` inside the sandbox expects a binary at `/root/.local/bin/claude`. You can also point the image field at any custom image that has claude, node, and git installed.

To pull a newer Claude Code into the image later, click **Update** (next to Build Image). Claude Code is baked into an image layer with its auto-updater disabled, so the version is frozen until you rebuild — and **Update** rebuilds with `--no-cache` so the install layer actually re-fetches the latest version (a plain **Build Image** reuses the cached layer and reinstalls the same version). When the image is more than 30 days old, Settings shows a reminder next to the image status ("Image built N days ago — Update to pull the latest Claude Code").

What the VM gets from your Mac:

| | It can |
|---|---|
| Your worktree, and the project's main repository (worktree sessions only, because a worktree's commits go there) | read and change, at the same paths as on your Mac |
| In `~/.claude`: conversations, their plans, tasks and file history | read and change, which is why **session resume, Show Transcript, and `--resume` all work** (unlike sbx) |
| In `~/.claude`: settings, `CLAUDE.md`, hooks, plugins, commands, agents, skills, and programs that the settings name | read |
| `~/.gitconfig`, so that commits have your name | read |
| The repository's git settings and hooks, and the files that say where a worktree belongs | read |

Everything else that Claude writes in `~/.claude` or `~/.claude.json` in the VM goes to a folder of Canopy's that all containers share, `~/.config/canopy/v2/container`. Your own `~/.claude.json` is copied there once.

Things to know:

- **One-time login**: macOS stores Claude OAuth credentials in the Keychain, which the Linux VM can't read. Run `/login` inside the first sandboxed session; Canopy keeps the credentials for all later sessions, in `~/.config/canopy/v2/container` and not in your own `~/.claude`. If you signed in there with an earlier version, that sign-in is taken over
- **Resources**: the VM defaults to 1 GB RAM / 4 CPUs, which is tight for real builds. Put `--memory 8g --cpus 8` in the "Container flags" setting
- **MCP servers**: because the VM starts with a copy of your config, MCP servers launched via `npx` work (the image includes node), but servers pointing at macOS binaries or apps won't resolve inside the Linux VM
- **Home-directory sessions are blocked**: a sandboxed session can't run in `~` (or above it) -- that would hand over everything the sandbox is there to keep back. Use a project directory, or turn the sandbox off for that session
- **Git in a worktree session**: commits, branches, merges, rebases and stashes work. Deleting a branch, `git gc` and `git config` don't, because the rest of the repository's `.git` folder is read-only
- **Worktrees inside the folder**: if the repository's folder holds other worktrees, they are read-only in the VM
- **Links in `.git`**: if the repository's `config` or `hooks` is a link, the session doesn't start. The VM could point it somewhere else
- **Terminal rendering**: Canopy passes `TERM`, `COLORTERM`, and a UTF-8 locale into the VM and waits for the VM's terminal to pick up the real window size before starting claude -- without this, output renders garbled

#### What sandboxing does — and doesn't — protect against

Sandboxing limits what an autonomous agent can reach if it misbehaves (a bad command, a prompt injection from something it read, an over-eager cleanup). Be precise about the boundary:

**This section describes the two VM backends** (Docker Sandbox and Apple container). Canopy sandbox and Claude sandbox (Bash only) have their own sections above, and the second is weaker on every line below.

**Protected.** Everything that isn't mounted: your home directory and documents (apart from the few mounted paths listed below), `~/.ssh` keys, browser data, the macOS Keychain, other repositories, host processes, and system settings. Both VM backends isolate at the hardware-virtualization level — there is no shared kernel with the host. `~/.gitconfig` is mounted read-only (a writable copy would let an agent plant a git alias or hook path that executes on the host the next time *you* run git).

**Deliberately not protected — know what you're trusting:**

- **The worktree itself** is writable by design. Code the agent writes there runs with full host privileges the moment *you* build or execute it. Sandboxing buys you a review checkpoint, not a guarantee about the code's contents.
- **The project's main repository** is mounted writable in worktree sessions (git requires it: a worktree's commits write into the main repo's `.git`). The agent can therefore touch its other files and branches. In a Docker Sandbox it can also change `.git/config` and `.git/hooks`, which execute on the host when you run git there.
- **A repository's main folder is less protected than a worktree.** Git needs to write in `.git` itself there. An Apple container can't change the git settings and hooks that are there, but it can add files next to them that change how git works. For work you don't trust, use a worktree session.
- **Submodules, and repositories that the agent makes inside its folder, or out of it if it has none**, have their own git settings, which the agent can change. Git on your Mac obeys them when you use it there, or in the folder around them.
- **Claude's conversations** of all projects are readable and writable in an Apple container — that's what makes session resume work. That includes the notes Claude keeps for itself about each project.
- **Outbound network is unrestricted** (Claude needs its API). Anything the agent can read — your repo's code and any secrets in it or in copied `.env` files — it can also transmit. Sandboxing is not an exfiltration barrier.
- **Claude sandbox (Bash only) protects far less than the above.** It confines Bash and nothing else, confines writes to an allowlist but filters reads only through a deny-list (so credentials are readable), and shares the kernel and your user session. Treat it as a guardrail against an over-eager command, not as an isolation boundary.
- **Worktree sessions can read the main repository** on every backend. Canopy passes `--add-dir <main repo>` so Claude's own tool boundary matches what is mounted; Docker Sandbox doesn't need it, because Claude runs without permission checks there. Session Info shows the exact flags a session launched with.

In short: sandboxing protects *your machine* from the agent. It does not protect *the project it's working on*, and it doesn't replace reviewing what the agent did.

#### In any sandbox mode

- **A shield icon** appears next to the session name in the sidebar (hover to see which backend)
- **The split terminal** still opens a host shell (not sandboxed), which is useful for inspecting the real filesystem

## Workflows

### Starting a new feature

1. Add your project if you haven't already: **File > Add Project** (`Cmd+Shift+P`)
   - Browse to your git repository
   - Configure files to copy, symlinks, and setup commands
   - These settings apply to every worktree you create from this project

2. Create a worktree session: **File > New Worktree Session** (`Cmd+Shift+T`)
   - Pick your project
   - Select a base branch (Canopy auto-detects `main`, `master`, `develop`, or `dev`)
   - Name your feature branch (e.g., `feat/user-auth`)
   - Optionally pick an agent, its flags **and a sandbox** just for this session (defaults to the project/global setting -- see [Sandbox modes](#sandbox-modes))

3. Canopy will:
   - Run `git worktree add` with your branch
   - Copy config files from the main repo
   - Create symlinks for heavy directories
   - Run your setup commands
   - Open a terminal in the worktree
   - Start the agent, unless you turned that off

4. Work normally. Your main repo is untouched.

### Working on multiple tasks

Repeat the above for each task. Each gets its own branch and worktree. Switch between them using the tab bar or sidebar. Activity dots show session state: green = working, **amber with a raised hand = blocked waiting on you**, red = the last turn failed, blue check = just finished, grey = idle. Hover a dot to see what the session is waiting for.

This is the core value proposition: **true parallel development** where each Claude instance is isolated and focused on one task.

### Resuming work on an existing worktree

Click your project in the sidebar to see the project detail view. It lists all worktrees with their branches and status:

- **Green dot + "Running"**: A session already exists for this worktree
- **"Open" button**: Creates a new session in the worktree and resumes the last Claude conversation

You can also click **"Open All"** to resume all inactive worktrees at once.

### Merging and cleaning up

When your feature is done:

1. **Close the session first.** The Merge button only appears on worktree rows that don't have a running session. This is intentional -- it prevents merging while Claude might still have uncommitted work in the worktree.

2. Right-click the session in the sidebar > **Merge & Finish**
   (or close the session, then click the **Merge** button on the worktree row in the project detail view)

3. **Phase 1**: Confirm the target branch and review the commit count. Click **Merge & Finish**.
   - Canopy checks for uncommitted changes in the worktree **and in the main repository** (the merge switches the main repo's checked-out branch, so its changes would otherwise be dragged along), and whether the branch is already fully merged
   - **Cross-worktree pre-flight**: when the project has other worktrees, Phase 1 lists how this branch collides with their branches before you merge — **will conflict** (a real textual conflict, computed with `git merge-tree` without touching your tree) and **shared surface** (both branches touch a package manifest, lockfile, migration, or generated type that may merge cleanly yet still break, e.g. two `0007_*.sql` migrations with different names). This is advisory and never blocks the merge.
   - If there are merge conflicts when you proceed, Canopy aborts and lists the conflicting files

4. **Phase 2**: After a successful merge, choose what to clean up:
   - Delete the worktree directory
   - Delete the feature branch

This replaces the manual `git checkout main && git merge feat/... && git worktree remove ... && git branch -d feat/...` dance.

### Deleting a worktree without merging

In the project detail view, click the trash icon on a worktree row. Canopy warns you about:

- Uncommitted changes that would be lost
- Commits not merged into the main branch

### Plain sessions

For tasks that don't need a worktree (quick shell commands, working in a non-git directory), use **File > New Session** (`Cmd+T`). This opens a directory picker and creates a plain terminal session.

## UI reference

### Sidebar

The sidebar shows:

- **Sessions section**: Plain sessions (not tied to a project)
- **Project sections**: Collapsible, showing worktree sessions under each project

Right-click context menus are available on both session rows and project headers.

**Session context menu:**
- Rename
- **Show Transcript…** — open a scrollable view of the conversation
- Copy Working Directory / Branch Name
- Open in IDE / Terminal / Finder
- **Send Prompt** — fire a saved prompt at this session (see [Prompt Library](#prompt-library))
- **Open / Close Split Terminal** — toggle a second terminal pane alongside the session (also `Cmd+Shift+D`)
- Merge & Finish (worktree sessions)
- Session Info
- Close

**Project context menu:**
- New Worktree Session
- Edit Project
- Open in Terminal / Finder
- Copy Repository Path
- Close Project

### Tab bar

Horizontal tabs at the top. Drag to reorder (auto-switches to Manual sort mode). The sort button lets you switch between Manual, Name, Project, Creation Date, and Directory ordering.

### Project detail view

Shown when you click a project header in the sidebar. Displays:

- Repository info (current branch, branch count)
- All worktrees with status, base branch, and action buttons (Open, Merge, Delete)
- A collision badge (⚠) on a worktree row when it overlaps another worktree — red for a textual conflict, orange for a shared-surface overlap; hover for the colliding branches and files
- "Open All" to resume all inactive worktrees
- Worktree configuration summary
- Open pull requests for the repository, pulled via `gh pr list`

### Status bar and git awareness

A thin status bar runs along the bottom of the window. For the active session it shows the session name and working directory, plus three git pills driven by a 10-second poller:

- **Changes** — modified-file count with `+insertions` / `−deletions`, hover for the full file list
- **Commits ahead** — how many commits your branch has that the upstream doesn't
- **Pull requests** — open PR count (with draft count in parentheses), hover for titles and numbers

Next to the git pills sits the active session's Claude state: `opus-5 · xhigh · 402.3K` — the model that produced its most recent turn, the reasoning effort, and the size of the context that turn had to read (fresh input plus both cache tiers). Hover it for the exact figure and the full model ID. The segment disappears for a session that has never run Claude.

Two things are worth knowing about what it reports. The count is absolute, not a percentage of the context window: `claude-opus-5` and `claude-opus-5[1m]` look identical in the transcript, so a share-of-window reading would be five times wrong for a long-context session. And the model and effort follow the last *completed* turn — Claude Code writes no transcript record for `/model` or `/effort`, so the bar reports what actually produced a turn rather than what a setting says will happen next. After `/clear` the segment resets within a couple of seconds, because Canopy follows the new conversation the running process switches to. It cannot do that inside an Apple container: there, the segment stays on the old conversation, and so does the next launch.

The right side of the status bar shows an activity strip: one dot per session — green working, amber blocked on you, red failed, grey idle — with a summary that leads on what needs you ("1 needs input, 2 working").

Claude Code reports this itself through the terminal, so Canopy can tell a permission prompt apart from a finished turn, and hovering a session's dot shows what it is waiting for. This works with **Off** and **Claude sandbox**, inside a Docker Sandbox or an Apple container too. Inside `tmux`, the status is an estimate. It needs Claude Code 2.1.295 or later. With an older version Canopy falls back to watching for output, marks the status "estimated", and never turns amber.

The sidebar mirrors the same data per session in compact form: a `+N / −N` diffstat, an up-arrow count for commits-ahead, and a pull-request pill if any. This lets you scan the state of every worktree without switching tabs.

Pull request data comes from `gh pr list`. If `gh` is not installed, the PR pills simply don't appear — everything else keeps working. Install with `brew install gh` and authenticate with `gh auth login`.

### Prompt Library

The Prompt Library lets you save prompts you use repeatedly and fire them at any session from the right-click context menu.

**Sending a prompt:**

Right-click a session → **Send Prompt**. The submenu shows your starred prompts at the top for quick access. **Browse All…** opens a searchable picker over the full library — type a few letters to filter by title or content, click to send. A prompt is sent only when an agent is in front and reports its status (Claude Code 2.1.295 or later, and not inside `tmux`): a shell would run it as commands.

**Managing prompts** (`Cmd+,` → **Prompt Library** tab):

- **Add**: Click `+` at the bottom of the list.
- **Edit**: Select a row — a title field and body editor appear below the list.
- **Star**: Click the star icon on a row. Starred prompts appear in the right-click submenu without opening the picker.
- **Reorder**: Drag rows to rearrange.
- **Delete**: Hover a row and click the trash icon, or swipe left.

All changes save immediately.

**Template variables** are substituted at send time:

| Variable | Resolves to |
|---|---|
| `{{branch}}` | Current git branch of the session |
| `{{project}}` | Project name |
| `{{dir}}` | Working directory name (last path component) |

Example: a prompt saved as `"Review {{branch}} — check for edge cases and write tests"` becomes `"Review feat/login — check for edge cases and write tests"` when sent to that session.

Prompts are stored globally in `~/.config/canopy/v2/prompts.json` and shared across all projects and sessions.

---

### Settings

**Canopy > Settings** (`Cmd+,`):

| Setting | Default | Purpose |
|---------|---------|---------|
| Default agent | Claude | The agent for new sessions. Overridable per project and per session |
| Start the agent automatically in new sessions | On | Off gives you only a shell |
| Host CLI version | *(read-only)* | The `claude --version` of the host CLI, shown in the Agents section — useful when diagnosing version-keyed behavior changes or drift against the sandbox image |
| Flags | `--permission-mode auto` for Claude | Flags for each agent's command, kept apart. Overridable per project and per session |
| Sandbox | Canopy sandbox, Off for Claude | One choice for Claude and one for the other agents, which run in Canopy sandbox or without one. For Claude also Claude sandbox (Bash only, nothing to install), Docker Sandbox (`sbx`, legacy, requires Docker Desktop), or Apple container (requires macOS 26+, Apple silicon) |
| Sandbox flags | *(empty)* | Additional flags passed to `sbx run` (e.g., `--memory 8g`) |
| Container image | `canopy-claude` | OCI image used by the Apple container backend; **Build Image** creates it from the built-in recipe (see [Sandbox modes](#sandbox-modes)) |
| Container flags | *(empty)* | Additional flags passed to `container run` (e.g., `--memory 8g --cpus 8`) |
| Confirm before closing | On | Ask before closing a session |
| Show terminal scroll bar | On | Keeps Claude Code out of the alternate screen buffer (sets `CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1`) so output flows into the terminal scrollback. Applies to new sessions. |
| IDE path | `/Applications/Cursor.app` | App used for "Open in IDE" |
| Terminal path | `/System/Applications/Utilities/Terminal.app` | App used for "Open in Terminal" in session context menus |
| Notify when sessions finish | On | Show a macOS notification when a background session finishes a turn, or a turn ends in an error |
| Notify when sessions need input | On | Notify when an agent blocks on a permission prompt or a question, and say which. Also fires while Canopy is in front — unless you're already on that exact tab — since the blocked session usually isn't the one on screen. For Claude, needs Claude Code 2.1.295 or later |
| Check for updates on launch | On | Check GitHub once a day for a newer release (the Updates section also has a "Check for Updates Now" button) |
| `gh` CLI path | *auto-detected* | Used for open PR data. Leave blank to use `PATH` lookup; override if Homebrew is in a non-standard location. |
| `sbx` CLI path | *auto-detected* | Used when the Docker Sandbox backend is enabled. Same auto-detect/override behavior as `gh`. |
| `container` CLI path | *auto-detected* | Used when the Apple container backend is enabled. Same auto-detect/override behavior as `gh`. |

Per-project overrides for the agent, its automatic start, its flags, and sandbox mode are available in the project edit sheet. The agent, flags and sandbox mode go one level further: the New Worktree Session sheet overrides them for a single session, so you can run one branch on a different model without touching its siblings. An empty flags field inherits; it is not the same as "no flags".

## Keyboard shortcuts

| Shortcut | Action |
|----------|--------|
| `Cmd+T` | New plain session (directory picker) |
| `Cmd+Shift+T` | New worktree session |
| `Cmd+Shift+P` | Add project |
| `Cmd+K` | Command palette (fuzzy-match sessions, projects, branches, actions) |
| `Cmd+F` | Find in terminal output |
| `Cmd+Shift+D` | Toggle split terminal |
| `Cmd+Shift+C` | Copy transcript (in the Show Transcript sheet) |
| `Cmd+Shift+A` | Usage |
| `Cmd+Shift+S` | Cycle tab sort mode |
| `Cmd+1`–`Cmd+9` | Jump to tab N |
| `Cmd+,` | Settings |
| `Cmd+?` | Help |

The same list is available at any time via **Help > Keyboard Shortcuts**.

## Configuration files

All configuration lives in `~/.config/canopy/v2/`. Canopy 1.x kept its files one folder up; 2.0 starts from them and never changes them.

| File | Contents |
|------|----------|
| `settings.json` | Global preferences |
| `projects.json` | Project list and per-project config |
| `sessions.json` | Persisted sessions, restored on app restart |
| `prompts.json` | Saved prompt library |
| `*.backup.json` | The version before the last change, one for each file above |
| `*.damaged-<date>.json` | A file Canopy could not read completely, kept so nothing is lost |
| `usage-cache.json` | The token counts behind the Usage view |

## Tips

- **Text selection in the terminal**: With **Show terminal scroll bar** on (the default), plain click-drag selects text — mouse reporting is off. With it off (fullscreen mode), mouse reporting is on so Claude Code's clickable menus and Cmd+click links work; hold `Option` while dragging to select text.
- **Per-turn attribution**: each Claude turn in the transcript is labelled with the model and reasoning effort that produced it (e.g. `opus-5 · xhigh`). Older transcripts, and models with no effort setting, simply show less. **Copy** includes it, so a transcript pasted into an issue says which model wrote which turn.
- **Show Transcript**: Right-click a session > Show Transcript… for a clean scrollable view of the conversation. Canopy reads the conversation from the agent's own files and renders user/assistant turns with markdown formatting. The Copy button (⌘⇧C) puts the formatted markdown on the clipboard -- handy for pasting into PR descriptions or notes.
- **Scrolling and the alternate screen buffer**: Claude Code ≥ 2.1.206 renders in the alternate screen buffer (DECSET 1049) by default, which has no scrollback by terminal protocol design -- the scroll bar disappears and the viewport can't scroll back. Canopy opts out by default via the **Show terminal scroll bar** setting (`CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1`). Turn it off if you prefer Claude Code's alt-screen rendering; use Show Transcript to read history, or `Cmd+F` to search.
- **Session resume**: Canopy assigns each session its own conversation ID at launch and resumes that exact one afterwards, so you continue where you left off. Opening a worktree where Claude already has history goes on with the most recent conversation. Docker Sandbox (sbx) is the exception: its conversations stay inside the microVM, where `/resume` finds them. Every other backend resumes normally.
- **Worktree base directory**: By default, worktrees are created at `../canopy-worktrees/<project>/` (as siblings of your repo). Override this per-project if you prefer a different location.
- **Quick rebuild**: Run `bash scripts/bundle.sh` then `open /Applications/Canopy.app`.

## Further reading

- [Git Worktrees documentation](https://git-scm.com/docs/git-worktree) -- the Git feature Canopy builds on
- [Parallel development with worktrees](https://git-scm.com/docs/git-worktree#_description) -- why worktrees beat multiple clones
- [Git branching workflows](https://git-scm.com/book/en/v2/Git-Branching-Branching-Workflows) -- strategies for using branches effectively
- [Claude Code documentation](https://docs.anthropic.com/en/docs/claude-code) -- the AI coding assistant Canopy manages
- [Claude Code session management](https://docs.anthropic.com/en/docs/claude-code) -- how `--resume` works
