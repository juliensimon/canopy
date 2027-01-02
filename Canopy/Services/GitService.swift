import Foundation

/// Wraps the git CLI for worktree, branch, and status operations.
///
/// We shell out to `git` rather than using a Swift git library because:
/// - No mature Swift git library handles worktrees well
/// - The git CLI is always available on macOS developer machines
/// - Output parsing is straightforward for the commands we need
///
/// All methods are async and throw on non-zero exit codes.
///
/// Git runs programs that a repository's settings and files name, and an agent
/// can have written those. So every call runs in a sandbox of its own, and not
/// at all without one.
struct GitService {
    var home = NSHomeDirectory()
    /// What the person closed to agents, besides the usual places.
    var hidden: [String] = []
    var sandbox = "/usr/bin/sandbox-exec"

    // MARK: - Worktree Operations

    /// Creates a new git worktree with an optional new branch.
    /// - Parameters:
    ///   - repoPath: The main repository path
    ///   - worktreePath: Where to create the worktree on disk
    ///   - branch: Branch name to check out (or create)
    ///   - baseBranch: Base branch to create from (e.g. "main"). If nil, uses current HEAD.
    ///   - createBranch: Whether to create a new branch (true) or check out existing (false)
    func createWorktree(
        repoPath: String,
        worktreePath: String,
        branch: String,
        baseBranch: String? = nil,
        createBranch: Bool = true
    ) async throws {
        // Trim whitespace from UI input: git rejects a refname with surrounding
        // spaces, so an untrimmed branch from a text field would fail here.
        let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktreePath = try place(of: worktreePath, in: repoPath, making: true)
        var args = ["worktree", "add", "--no-checkout"]
        if createBranch {
            args += ["-b", branch, worktreePath]
            if let base = baseBranch {
                args.append(base)
            }
        } else {
            args += [worktreePath, branch]
        }
        try await run(args, in: repoPath, .worktree(worktreePath))
        do {
            // Apart, because this runs programs that the repository names. Git's
            // settings are closed then, and the step before has to change them.
            try await run(["checkout", "--force"], in: worktreePath, .newFiles(worktreePath))
        } catch {
            _ = try? await run(["worktree", "remove", "--force", worktreePath], in: repoPath, .worktree(worktreePath))
            throw error
        }
    }

    private static func elsewhere(_ path: String) -> GitError {
        .commandFailed("The worktree's folder leads somewhere else: \(path)")
    }

    /// Where a worktree really is. An agent in the repository could put a link
    /// there to anywhere. From here on, only this path counts.
    private func place(of worktreePath: String, in repoPath: String, making: Bool = false) throws -> String {
        let repository = (repoPath as NSString).standardizingPath + "/", asked = (worktreePath as NSString).standardizingPath
        func found() throws -> String {
            let places = SandboxProfile.places(asked), inside = SandboxBackend.realResolvedPath(repoPath) + "/"
            if places.count > 1 || asked.hasPrefix(repository) && !places[0].hasPrefix(inside) {
                throw Self.elsewhere(worktreePath)
            }
            return places[0]
        }
        let place = try found()
        guard making else { return place }
        // Git may make the worktree itself, and nothing around it.
        try FileManager.default.createDirectory(
            atPath: (place as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        return try found()
    }

    /// Removes a worktree and its directory.
    func removeWorktree(repoPath: String, worktreePath: String) async throws {
        let worktreePath = try place(of: worktreePath, in: repoPath)
        try await run(["worktree", "remove", "--force", worktreePath], in: repoPath, .worktree(worktreePath))
    }

    /// Lists all worktrees for a repository.
    func listWorktrees(repoPath: String) async throws -> [WorktreeInfo] {
        let output = try await run(["worktree", "list", "--porcelain"], in: repoPath, .read)
        return parseWorktreeList(output)
    }

    // MARK: - Branch Operations

    /// Checks if a worktree has uncommitted changes. No answer counts as yes:
    /// the warning before a worktree is deleted depends on it.
    func worktreeHasChanges(worktreePath: String) async -> Bool {
        // One that is gone has nothing to lose.
        guard FileManager.default.fileExists(atPath: worktreePath) else { return false }
        let hasUncommitted = (try? await run(["status", "--porcelain"], in: worktreePath, .read))
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
        return hasUncommitted
    }

    /// Checks if a branch has commits not merged into the base branch.
    /// With no explicit base, detects it (main/master/develop/dev) -- the old
    /// hardcoded "main" default made the check silently pass (rev-list fails,
    /// count 0) on master-default repos, so users deleted unmerged work with
    /// no warning. Failures count as "has unmerged commits": warn-side.
    func branchHasUnmergedCommits(repoPath: String, branch: String, baseBranch explicitBase: String? = nil) async -> Bool {
        var resolvedBase = explicitBase
        if resolvedBase == nil {
            resolvedBase = await baseBranch(for: branch, repoPath: repoPath)
        }
        guard let base = resolvedBase else {
            return true
        }
        guard let count = (try? await run(["rev-list", "--count", "\(base)..\(branch)"], in: repoPath, .read))
            .flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
            return true
        }
        return count > 0
    }

    /// Deletes a local branch.
    func deleteBranch(repoPath: String, branch: String) async throws {
        try await run(["branch", "-D", branch], in: repoPath, .change)
    }

    /// Lists local branches, returning them sorted with current branch first.
    func listBranches(repoPath: String) async throws -> [BranchInfo] {
        let output = try await run(
            ["branch", "--format=%(refname:short)\t%(HEAD)\t%(upstream:short)"],
            in: repoPath, .read
        )
        return output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return nil }
            return BranchInfo(
                name: String(parts[0]),
                isCurrent: parts[1] == "*",
                upstream: parts.count > 2 && !parts[2].isEmpty ? String(parts[2]) : nil
            )
        }.sorted { $0.isCurrent && !$1.isCurrent }
    }

    /// Returns the current branch name.
    func currentBranch(repoPath: String) async throws -> String {
        let output = try await run(["rev-parse", "--abbrev-ref", "HEAD"], in: repoPath, .read)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Finds the most likely base branch for a given branch.
    /// Uses merge-base to find the nearest ancestor among well-known base branches.
    func baseBranch(for branch: String, repoPath: String) async -> String? {
        let candidates = ["main", "master", "develop", "dev"]
        var bestBranch: String?
        var bestDistance = Int.max

        for candidate in candidates {
            // Check if candidate exists
            guard let _ = try? await run(["rev-parse", "--verify", candidate], in: repoPath, .read) else {
                continue
            }
            // Count commits between merge-base and branch tip
            if let output = try? await run(
                ["rev-list", "--count", "\(candidate)..\(branch)"],
                in: repoPath, .read
            ) {
                let distance = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? Int.max
                if distance < bestDistance {
                    bestDistance = distance
                    bestBranch = candidate
                }
            }
        }
        return bestBranch
    }

    // MARK: - Merge Operations

    /// Returns true if the working tree has uncommitted changes (staged or unstaged).
    func hasUncommittedChanges(repoPath: String) async throws -> Bool {
        let output = try await run(["status", "--porcelain"], in: repoPath, .read)
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Returns the number of commits in `from` that are not in `to`.
    func commitCount(from source: String, to target: String, repoPath: String) async throws -> Int {
        let output = try await run(["rev-list", "--count", "\(target)..\(source)"], in: repoPath, .read)
        return Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Files that would textually conflict if `branchA` and `branchB` were
    /// merged — computed WITHOUT touching the working tree, via
    /// `git merge-tree --write-tree` (a 3-way merge against their merge-base).
    ///
    /// Returns `[]` for a clean merge, the conflicting paths on conflict, or
    /// `nil` if the command is unavailable/errored (git < 2.38, bad ref, …) so
    /// callers can fall back to the heuristic layer and flag textual-check as
    /// unavailable. Note: only catches *textual* conflicts — see SharedSurface.
    func mergeTreeConflicts(branchA: String, branchB: String, repoPath: String) async -> [String]? {
        guard let result = try? await runAllowingFailure(
            ["merge-tree", "--write-tree", "--name-only", "--no-messages", branchA, branchB],
            in: repoPath, .readObjects
        ) else {
            return nil
        }
        switch result.status {
        case 0:
            return []
        case 1:
            // On a real conflict, stdout is "<tree-oid>\n" then one conflicting
            // path per line. Git also exits 1 for a *bad ref*, but with empty
            // stdout (the error goes to stderr) — treat that as unavailable.
            let lines = result.stdout
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { return nil }
            return Array(lines.dropFirst())
        default:
            return nil
        }
    }

    /// Files that `branch` changed relative to `base` (three-dot diff: changes
    /// introduced on the branch since their merge-base). Non-throwing; `[]` on
    /// error. Used by the heuristic (watch) layer to find shared-surface overlap.
    func changedFiles(base: String, branch: String, repoPath: String) async -> [String] {
        // Use runAllowingFailure (drains pipes before waiting) rather than run():
        // a large `diff --name-only` in a monorepo can exceed the pipe buffer and
        // deadlock run()'s read-after-wait ordering.
        guard let result = try? await runAllowingFailure(
            ["diff", "--name-only", "\(base)...\(branch)"], in: repoPath, .read
        ), result.status == 0 else { return [] }
        return result.stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Cross-worktree conflict pre-flight: how `branch` collides with each of
    /// its `siblings`, combining the textual (hard) and shared-surface (watch)
    /// layers. `base` is the common branch both diverged from (e.g. the merge
    /// target). Computed without touching the working tree.
    func collisionReport(
        for branch: String, against siblings: [String], base: String, repoPath: String
    ) async -> WorktreeCollisionReport {
        // Group this branch's surface-touching files by surface key once.
        let branchFiles = await changedFiles(base: base, branch: branch, repoPath: repoPath)
        var branchSurfaces: [String: [String]] = [:]
        for file in branchFiles {
            if let key = SharedSurface.surfaceKey(for: file) {
                branchSurfaces[key, default: []].append(file)
            }
        }

        var collisions: [BranchCollision] = []
        var textualAvailable = true

        for sibling in siblings {
            // Layer 1 — textual.
            let hardOpt = await mergeTreeConflicts(branchA: branch, branchB: sibling, repoPath: repoPath)
            if hardOpt == nil { textualAvailable = false }
            let hard = hardOpt ?? []

            // Layer 2 — shared-surface overlap by surface key, minus the hard set.
            let siblingFiles = await changedFiles(base: base, branch: sibling, repoPath: repoPath)
            let siblingKeys = Set(siblingFiles.compactMap { SharedSurface.surfaceKey(for: $0) })
            let watch = branchSurfaces
                .filter { siblingKeys.contains($0.key) }
                .flatMap { $0.value }
                .filter { !hard.contains($0) }
                .sorted()

            if !hard.isEmpty || !watch.isEmpty {
                collisions.append(BranchCollision(
                    branch: sibling, conflictingFiles: hard, sharedSurfaceFiles: watch
                ))
            }
        }

        return WorktreeCollisionReport(
            branch: branch, collisions: collisions, textualCheckAvailable: textualAvailable
        )
    }

    /// Collision report for each branch against all the others — for the
    /// ambient worktree-list badges. Branches with no siblings are omitted.
    func collisionReports(
        branches: [String], base: String, repoPath: String
    ) async -> [String: WorktreeCollisionReport] {
        // Fan out per-branch reports concurrently — each is independent and
        // read-only against the repo, so a project with several worktrees
        // doesn't pay an O(N²) sequential cost before its badges appear.
        await withTaskGroup(of: (String, WorktreeCollisionReport).self) { group in
            for branch in branches {
                let siblings = branches.filter { $0 != branch }
                guard !siblings.isEmpty else { continue }
                group.addTask {
                    (branch, await collisionReport(
                        for: branch, against: siblings, base: base, repoPath: repoPath
                    ))
                }
            }
            var result: [String: WorktreeCollisionReport] = [:]
            for await (branch, report) in group {
                result[branch] = report
            }
            return result
        }
    }

    /// Merges source branch into target branch.
    /// Checks out target in `repoPath`, attempts merge. On conflict, aborts and returns conflicting files.
    /// Note: this performs a `git checkout` on `repoPath` — callers must ensure no active work exists there.
    func mergeInto(target: String, source: String, repoPath: String) async throws -> MergeResult {
        // Record merge-base before merging (deterministic, unlike reflog)
        let baseOutput = try await run(["merge-base", target, source], in: repoPath, .read)
        let mergeBase = baseOutput.trimmingCharacters(in: .whitespacesAndNewlines)

        // The merge requires checking out target in the user's main repo;
        // put their original branch back afterwards instead of silently
        // leaving the checkout switched.
        let originalBranch = (try? await currentBranch(repoPath: repoPath)) ?? ""
        func restoreOriginalBranch() async {
            if !originalBranch.isEmpty, originalBranch != "HEAD", originalBranch != target {
                _ = try? await run(["checkout", originalBranch], in: repoPath, .checkout)
            }
        }

        // Checkout target branch
        try await run(["checkout", target], in: repoPath, .checkout)

        func commit(_ name: String) async throws -> String {
            try await run(["rev-parse", "\(name)^{commit}"], in: repoPath, .read).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Attempt merge
        let before: String, theirs: String
        do {
            before = try await commit("HEAD")
            theirs = try await commit(source)
            try await run(["merge", "--no-gpg-sign", source], in: repoPath, .checkout)
        } catch {
            // Check if it's a conflict
            let conflictOutput = try await run(["diff", "--name-only", "--diff-filter=U"], in: repoPath, .read)
            let files = conflictOutput
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            if !files.isEmpty {
                _ = try? await run(["merge", "--abort"], in: repoPath, .checkout)
                await restoreOriginalBranch()
                return .conflict(files: files)
            }
            // Not a conflict — re-throw
            _ = try? await run(["merge", "--abort"], in: repoPath, .checkout)
            await restoreOriginalBranch()
            throw error
        }
        // Only a commit that this merge made, and no older one. By its id from
        // here on: an agent can add another at any moment.
        let merged = try await commit("HEAD")
        let now = try await commit(source)
        if let made = try? await [commit("\(merged)^1"), commit("\(merged)^2")], made[0] == before, [theirs, now].contains(made[1]) {
            do {
                try await sign(merged, parents: made, repoPath: repoPath)
            } catch {
                if try await commit("HEAD") == merged {
                    _ = try? await run(["reset", "--keep", before], in: repoPath, .checkout)
                }
                await restoreOriginalBranch()
                throw error
            }
        }

        // Count commits that were merged using merge-base
        let countOutput = try await run(["rev-list", "--count", "\(mergeBase)..\(target)"], in: repoPath, .read)
        let count = Int(countOutput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        await restoreOriginalBranch()
        return .success(commitCount: count)
    }

    /// Signs the merge commit just made, if the person signs theirs. Apart,
    /// because the sandbox closes their keys: git makes the commit again in an
    /// empty repository of Canopy's, where no one has planted anything.
    private func sign(_ merge: String, parents: [String], repoPath: String) async throws {
        func answer(_ args: [String]) async throws -> String {
            try await run(args, in: repoPath, .read).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard (try? await answer(["config", "--type=bool", "commit.gpgsign"])) == "true" else { return }
        let tree = try await answer(["rev-parse", "\(merge)^{tree}"]), message = try await answer(["log", "-1", "--format=%B", merge])
        let objects = try await gitCommonDir(path: repoPath) + "/objects"
        // What to sign with is the person's choice for this repository. What
        // runs to do it is not.
        var settings: [String] = []
        for key in ["user.name", "user.email", "user.signingkey", "gpg.format"] {
            if let value = try? await answer(["config", key]), !value.isEmpty { settings += ["-c", "\(key)=\(value)"] }
        }

        let own = SandboxRules.ownTemporary("sign-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: own) }
        let format = try await answer(["rev-parse", "--show-object-format"])
        try start(Self.git, ["init", "-q", "--bare", "--template=", "--object-format=\(format)", own], in: "/")
        var arguments = settings + ["commit-tree", "-S", tree]
        for parent in parents { arguments += ["-p", parent] }
        let signed = try start(
            Self.git, arguments + ["-m", message], in: "/", variables: ["GIT_DIR": own, "GIT_OBJECT_DIRECTORY": objects, "PATH": searchPath])
        guard signed.status == 0 else {
            throw GitError.commandFailed("The merge could not be signed, so it was undone. \(signed.stderr)")
        }
        // Only if the branch is still where the merge left it.
        try await run(
            ["update-ref", "-m", "merge: signed", "HEAD", signed.stdout.trimmingCharacters(in: .whitespacesAndNewlines), merge],
            in: repoPath, .change)
    }

    /// Deletes a local branch. Uses -d (safe delete) — only works if branch is fully merged.
    func deleteBranch(name: String, repoPath: String) async throws {
        try await run(["branch", "-d", name], in: repoPath, .change)
    }

    // MARK: - Status

    /// Returns true if the path is inside a git repository.
    func isGitRepo(path: String) async -> Bool {
        do {
            try await run(["rev-parse", "--is-inside-work-tree"], in: path, .read)
            return true
        } catch {
            return false
        }
    }

    /// Returns the root directory of the git repository.
    func repoRoot(path: String) async throws -> String {
        let output = try await run(["rev-parse", "--show-toplevel"], in: path, .read)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the common git directory (stable across worktrees of the same repo).
    func gitCommonDir(path: String) async throws -> String {
        let output = try await run(["rev-parse", "--git-common-dir"], in: path, .read)
        let raw = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // --git-common-dir may return a relative path; resolve it
        if raw.hasPrefix("/") { return raw }
        return (path as NSString).appendingPathComponent(raw)
    }

    /// True if two filesystem paths refer to the same location. Resolves with
    /// realpath(3) via `SandboxBackend.realResolvedPath` — the same helper the
    /// rest of the codebase uses to match how git records paths (/tmp →
    /// /private/tmp). `git worktree list` reports the resolved form while a
    /// stored repo path may keep the unresolved one, so a raw string compare
    /// wrongly treats them as different. (Foundation's resolvingSymlinksInPath
    /// is unsuitable here — it strips /private instead of adding it.)
    static func samePath(_ a: String, _ b: String) -> Bool {
        SandboxBackend.realResolvedPath(a) == SandboxBackend.realResolvedPath(b)
    }

    // MARK: - Diff & Push Status

    /// Returns a summary of uncommitted changes (staged + unstaged) vs HEAD.
    /// Returns nil if the directory is not a git repo or has no commits yet.
    func diffStat(repoPath: String) async -> GitDiffStat? {
        guard let shortstat = try? await run(["diff", "--shortstat", "HEAD"], in: repoPath, .read) else {
            return nil
        }
        let nameOnly = (try? await run(["diff", "--name-only", "HEAD"], in: repoPath, .read)) ?? ""
        let files = nameOnly
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let trimmed = shortstat.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return GitDiffStat(filesChanged: 0, insertions: 0, deletions: 0, changedFiles: [])
        }

        return GitDiffStat.parse(shortstat: trimmed, changedFiles: files)
    }

    /// Returns open PRs for the repo.
    /// By default, scopes to the current branch (`branch = "HEAD"`).
    /// Pass `nil` to return open PRs across the entire repository, or pass a branch name
    /// to scope to that branch only.
    /// Returns empty array on any error (gh not installed, not a GitHub repo, no auth).
    func openPRs(repoPath: String, branch: String? = "HEAD") async -> [GitPRInfo] {
        var args = ["pr", "list", "--json", "number,title,url,isDraft,headRefName", "--state", "open", "--limit", "10"]
        if let branch = branch {
            if branch == "HEAD" {
                guard let current = try? await currentBranch(repoPath: repoPath) else { return [] }
                // Detached HEAD returns literal "HEAD" — skip filtering
                if current != "HEAD" {
                    args += ["--head", current]
                }
            } else {
                args += ["--head", branch]
            }
        }
        guard let output = try? await runGH(args, in: repoPath) else { return [] }
        return GitPRInfo.parseGHJSON(output)
    }

    /// Returns how many commits HEAD is ahead of its upstream or base branch.
    /// Tries upstream first (pushed branches). Falls back to base branch detection
    /// (main/master/develop) for unpushed feature branches and worktrees.
    func commitsAhead(repoPath: String) async -> Int? {
        if let output = try? await run(
            ["rev-list", "--count", "@{upstream}..HEAD"], in: repoPath, .read
        ), let count = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return count
        }
        guard let branch = try? await currentBranch(repoPath: repoPath) else { return nil }
        guard let base = await baseBranch(for: branch, repoPath: repoPath) else { return nil }
        if branch == base { return nil }
        return try? await commitCount(from: branch, to: base, repoPath: repoPath)
    }

    // MARK: - File Operations for Worktree Setup

    /// Copies files from the main repo to a worktree.
    /// Direct file paths only -- Claude Code's `.worktreeinclude` (gitignore
    /// syntax, a strict superset of this) is the native answer for anything
    /// more, so glob support is deliberately never coming.
    static func copyFiles(from repoPath: String, to worktreePath: String, paths: [String]) throws {
        let fm = FileManager.default
        for relativePath in paths {
            let source = (repoPath as NSString).appendingPathComponent(relativePath)
            let dest = (worktreePath as NSString).appendingPathComponent(relativePath)

            guard fm.fileExists(atPath: source) else { continue }

            // Create parent directory if needed
            let destDir = (dest as NSString).deletingLastPathComponent
            if !fm.fileExists(atPath: destDir) {
                try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
            }

            // Remove existing file at destination (worktree might have a placeholder)
            if fm.fileExists(atPath: dest) {
                try fm.removeItem(atPath: dest)
            }

            try fm.copyItem(atPath: source, toPath: dest)
        }
    }

    /// Creates symlinks in the worktree pointing to directories in the main repo.
    /// Used for heavy directories like node_modules that shouldn't be duplicated.
    static func createSymlinks(from repoPath: String, to worktreePath: String, paths: [String]) throws {
        let fm = FileManager.default
        for relativePath in paths {
            let source = (repoPath as NSString).appendingPathComponent(relativePath)
            let dest = (worktreePath as NSString).appendingPathComponent(relativePath)

            guard fm.fileExists(atPath: source) else { continue }

            // Remove existing item at destination
            if fm.fileExists(atPath: dest) || (try? fm.destinationOfSymbolicLink(atPath: dest)) != nil {
                try fm.removeItem(atPath: dest)
            }

            try fm.createSymbolicLink(atPath: dest, withDestinationPath: source)
        }
    }

    /// Runs a shell command in the worktree directory.
    static func runSetupCommand(_ command: String, in directory: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", "-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: directory)

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let result = try runProcess(process, stdout: stdout, stderr: stderr)
        if result.status != 0 {
            let out = String(data: result.stdout, encoding: .utf8) ?? ""
            let err = String(data: result.stderr, encoding: .utf8) ?? ""
            throw GitError.commandFailed("Setup command failed: \(command)\n\(out)\(err)")
        }
    }

    // MARK: - Private

    /// Box for handing `Data` read on another thread back to the caller.
    /// Safe because `runProcess` only reads `.data` after a `DispatchGroup`
    /// barrier, which establishes the necessary happens-before ordering.
    private final class OutputBox: @unchecked Sendable { var data = Data() }

    /// Spawns an already-configured `process` (executable, arguments, cwd and the
    /// given stdout/stderr pipes set) and returns its exit status with both
    /// streams fully captured.
    ///
    /// Reads stdout on the calling thread while another thread drains stderr,
    /// so both pipes empty *concurrently with* the running child. This is the
    /// only ordering that cannot deadlock: the previous "waitUntilExit() then
    /// read" pattern hung forever once a child wrote more than the OS pipe buffer
    /// (~16–64KB) — the child blocked on a full pipe while we blocked on the wait.
    private static func runProcess(
        _ process: Process, stdout: Pipe, stderr: Pipe
    ) throws -> (status: Int32, stdout: Data, stderr: Data) {
        try process.run()
        let errBox = OutputBox()
        let group = DispatchGroup()
        let errHandle = stderr.fileHandleForReading
        group.enter()
        // A thread of its own. A global queue gets none while every thread of
        // Swift concurrency is blocked here, and then nothing runs again.
        Thread.detachNewThread {
            errBox.data = errHandle.readDataToEndOfFile()
            group.leave()
        }
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, outData, errBox.data)
    }

    /// What a git call may change.
    private enum GitAccess {
        /// Nothing, and it has no network either.
        case read
        /// Adds objects to the repository, for `merge-tree`.
        case readObjects
        /// The repository itself. Only for what runs no program of its choice,
        /// because its settings and hooks are open.
        case change
        /// Also its files, and not what makes git run programs.
        case checkout
        /// The same in a new worktree, and in no other place.
        case newFiles(String)
        /// Like `change`, and a worktree that is made or deleted. The path is
        /// one from `place`.
        case worktree(String)
    }

    /// The git that `/usr/bin/git` stands for. That one wants to write down
    /// where it is, and says so when it can't.
    private static let git: String = {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "git"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "/usr/bin/git" }
        let found = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return FileManager.default.isExecutableFile(atPath: found) ? found : "/usr/bin/git"
    }()

    /// An app started from the Finder does not have Homebrew's programs, such
    /// as `git-lfs`.
    var searchPath = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin") + ":/opt/homebrew/bin:/usr/local/bin"

    @discardableResult
    private func start(
        _ program: String, _ arguments: [String], in directory: String, variables: [String: String] = [:]
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home]) { $1 }.merging(variables) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let result = try GitService.runProcess(process, stdout: stdout, stderr: stderr)
        return (
            result.status, String(data: result.stdout, encoding: .utf8) ?? "",
            String(data: result.stderr, encoding: .utf8) ?? "Unknown error")
    }

    /// Runs a git command and returns stdout.
    @discardableResult
    private func run(_ args: [String], in directory: String, _ access: GitAccess) async throws -> String {
        let result = try await confined(args, in: directory, access)
        if result.status != 0 {
            throw GitError.commandFailed("git \(args.joined(separator: " ")): \(result.stderr)")
        }
        return result.stdout
    }

    /// Like `run`, but returns the exit status and stdout instead of throwing on
    /// a non-zero exit. Needed for commands that signal a meaningful result via
    /// exit code — e.g. `git merge-tree` returns 1 with the conflict list on
    /// stdout, which `run` would discard while throwing.
    private func runAllowingFailure(_ args: [String], in directory: String, _ access: GitAccess) async throws -> (status: Int32, stdout: String) {
        let result = try await confined(args, in: directory, access)
        return (result.status, result.stdout)
    }

    private func confined(
        _ args: [String], in directory: String, _ access: GitAccess
    ) async throws -> (status: Int32, stdout: String, stderr: String) {
        let temporary = SandboxRules.ownTemporary("git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: temporary) }

        let place = SandboxRules.git(of: directory)
        var repository = [place.folder].compactMap { $0 }
        if case .read = access {} else if repository.isEmpty {
            // A bare one, a submodule, or one whose folder is elsewhere.
            repository = [try await gitCommonDir(path: directory)]
        }
        /// Not if it is a link, which an agent can have made.
        func inside(_ names: String...) -> [String] {
            repository.flatMap { folder in names.map { SandboxBackend.realResolvedPath(folder) + "/" + $0 } }
                .filter { SandboxBackend.realResolvedPath($0) == $0 }
        }
        var profile = SandboxProfile(temporary: [temporary], network: .none)
        switch access {
        // Git LFS keeps files there, also when it only compares them.
        case .read: profile.writable = inside("lfs")
        case .readObjects: profile.writable = inside("lfs", "objects")
        case .change: profile.writable = repository
        case .checkout, .newFiles:
            let root = ((place.pointer ?? place.folder) as NSString?)?.deletingLastPathComponent ?? directory
            if case .newFiles(let path) = access, root != path { throw Self.elsewhere(path) }
            profile.writable = repository + [root]
            profile.gitFolder = repository.first
            profile.ownGitFolder = place.own ?? repository.first
            // For large files that are not here yet.
            profile.network = .internet
        case .worktree(let path):
            profile.writable = repository
            profile.temporary.append(path)
        }
        profile.hidden = SandboxRules.hiddenFromGit(
            home: home, added: hidden, needed: [directory] + repository + profile.writable + profile.temporary)

        var variables = [
            "TMPDIR": temporary, "PATH": searchPath, "GIT_TERMINAL_PROMPT": "0",
            // A private one that can't be fetched stays a pointer.
            "GIT_LFS_SKIP_DOWNLOAD_ERRORS": "1",
        ]
        if case .read = access { variables["GIT_OPTIONAL_LOCKS"] = "0" }
        let text = profile.text
        // It names what is there now. Another place than the one asked for
        // means that someone has just put a link there.
        switch access {
        case .worktree(let path), .newFiles(let path):
            guard text.contains(SandboxProfile.subpath(path)) else { throw Self.elsewhere(path) }
        default: break
        }
        var arguments = SandboxProfile.arguments(text: text) + ["/usr/bin/env"]
        for name in SandboxRules.dropped { arguments += ["-u", name] }
        arguments += [Self.git, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]
        return try start(sandbox, arguments + args, in: directory, variables: variables)
    }

    /// Resolves the `gh` CLI path, checking common Homebrew and system locations.
    private static let ghPath: String? = {
        let candidates = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Runs a `gh` CLI command and returns stdout. Throws on non-zero exit.
    @discardableResult
    private func runGH(_ args: [String], in directory: String) async throws -> String {
        guard let ghPath = GitService.ghPath else {
            throw GitError.commandFailed("gh CLI not found")
        }
        // It asks git about the repository.
        let count = ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"].flatMap(Int.init) ?? 0
        let result = try start(ghPath, args, in: directory, variables: [
            "GIT_CONFIG_COUNT": "\(count + 2)",
            "GIT_CONFIG_KEY_\(count)": "core.hooksPath", "GIT_CONFIG_VALUE_\(count)": "/dev/null",
            "GIT_CONFIG_KEY_\(count + 1)": "core.fsmonitor", "GIT_CONFIG_VALUE_\(count + 1)": "false",
        ])
        if result.status != 0 {
            throw GitError.commandFailed("gh \(args.joined(separator: " ")): \(result.stderr)")
        }
        return result.stdout
    }

    /// Parses `git worktree list --porcelain` output into structured data.
    private func parseWorktreeList(_ output: String) -> [WorktreeInfo] {
        var worktrees: [WorktreeInfo] = []
        var currentPath: String?
        var currentBranch: String?
        var isBare = false

        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let str = String(line)
            if str.hasPrefix("worktree ") {
                // Save previous worktree if any
                if let path = currentPath {
                    worktrees.append(WorktreeInfo(path: path, branch: currentBranch, isBare: isBare))
                }
                let rawPath = String(str.dropFirst("worktree ".count))
                currentPath = (rawPath as NSString).expandingTildeInPath
                currentBranch = nil
                isBare = false
            } else if str.hasPrefix("branch ") {
                let ref = String(str.dropFirst("branch ".count))
                // Strip refs/heads/ prefix
                currentBranch = ref.hasPrefix("refs/heads/")
                    ? String(ref.dropFirst("refs/heads/".count))
                    : ref
            } else if str == "bare" {
                isBare = true
            }
        }

        // Don't forget the last entry
        if let path = currentPath {
            worktrees.append(WorktreeInfo(path: path, branch: currentBranch, isBare: isBare))
        }

        return worktrees
    }
}

// MARK: - Types

struct WorktreeInfo: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let branch: String?
    let isBare: Bool
    var baseBranch: String?
}

struct BranchInfo: Identifiable {
    var id: String { name }
    let name: String
    let isCurrent: Bool
    let upstream: String?
}

enum MergeResult {
    case success(commitCount: Int)
    case conflict(files: [String])
}

/// Classifies "high-stakes shared surfaces" — files that commonly cause
/// *semantic* collisions across parallel worktrees even when they merge
/// textually clean (package manifests, lockfiles, migrations, generated types,
/// env examples). Drives the heuristic "watch" layer of the cross-worktree
/// conflict pre-flight, which catches what `merge-tree` structurally cannot.
enum SharedSurface {
    /// Directory surfaces, matched by whole path *component* — so `migrations`
    /// matches `db/migrations/x.sql` but not `src/notmigrations/x` (a glob with
    /// `*` spanning `/` would wrongly match the substring).
    private static let directoryMarkers = ["migrations", "migrate", "generated"]

    /// File surfaces, matched against the *basename* only (which contains no
    /// `/`), so a glob `*` can't accidentally cross directory boundaries.
    private static let filePatterns = [
        // package manifests
        "package.json", "Cargo.toml", "go.mod", "go.sum", "pyproject.toml",
        "requirements.txt", "Pipfile", "composer.json", "Gemfile", "Podfile",
        "Package.swift", "pom.xml", "build.gradle", "build.gradle.kts", "*.csproj",
        // lockfiles
        "*.lock", "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb",
        "Gemfile.lock", "Cargo.lock", "poetry.lock", "Package.resolved",
        // generated types
        "*.generated.*", "schema.d.ts",
        // env examples
        ".env.example", ".env.*.example",
    ]

    static func matches(_ path: String) -> Bool { surfaceKey(for: path) != nil }

    /// A grouping key so two branches that touch the *same surface* collide even
    /// when they touch *different files* in it. Directory surfaces group by the
    /// directory marker; file surfaces group by basename. Returns nil for
    /// non-surface paths.
    static func surfaceKey(for path: String) -> String? {
        let lower = path.lowercased()
        for marker in directoryMarkers {
            if lower.hasPrefix("\(marker)/") || lower.contains("/\(marker)/") {
                return marker
            }
        }
        // Case-insensitive: macOS's default filesystem is case-insensitive, so a
        // `Package.json` / `GEMFILE` must match too (and group by a normalized
        // key). fnmatch is case-sensitive, so fold both sides to lowercase.
        let name = (path as NSString).lastPathComponent.lowercased()
        if filePatterns.contains(where: { fnmatch($0.lowercased(), name, 0) == 0 }) {
            return name
        }
        return nil
    }
}

/// How one sibling branch collides with the branch being evaluated.
struct BranchCollision: Identifiable, Hashable, Sendable {
    var id: String { branch }
    let branch: String
    /// Files that textually conflict (merge-tree) — a *hard* collision.
    let conflictingFiles: [String]
    /// Files on a shared high-stakes surface that merge textually clean — a
    /// *watch* (advisory) collision the textual layer can't see.
    let sharedSurfaceFiles: [String]
}

/// Cross-worktree pre-flight result for one branch vs its sibling worktrees.
struct WorktreeCollisionReport: Sendable {
    let branch: String
    let collisions: [BranchCollision]
    /// False if the textual (merge-tree) check couldn't run (e.g. old git);
    /// the heuristic layer still populates and the UI says so.
    let textualCheckAvailable: Bool

    var isEmpty: Bool { collisions.isEmpty }
    var hardCount: Int { collisions.filter { !$0.conflictingFiles.isEmpty }.count }
    var watchCount: Int {
        collisions.filter { $0.conflictingFiles.isEmpty && !$0.sharedSurfaceFiles.isEmpty }.count
    }
}

struct GitStatusInfo {
    let diffStat: GitDiffStat?
    let commitsAhead: Int?
    let openPRs: [GitPRInfo]
    let changedFiles: [String]
}

struct GitPRInfo: Identifiable {
    let number: Int
    let title: String
    let url: String
    let isDraft: Bool
    let headBranch: String
    var id: Int { number }

    /// Parses JSON output from `gh pr list --json number,title,url,isDraft,headRefName`.
    static func parseGHJSON(_ json: String) -> [GitPRInfo] {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return array.compactMap { dict in
            guard let number = dict["number"] as? Int,
                  let title = dict["title"] as? String,
                  let url = dict["url"] as? String else {
                return nil
            }
            return GitPRInfo(
                number: number, title: title, url: url,
                isDraft: dict["isDraft"] as? Bool ?? false,
                headBranch: dict["headRefName"] as? String ?? ""
            )
        }
    }
}

struct GitDiffStat {
    let filesChanged: Int
    let insertions: Int
    let deletions: Int
    let changedFiles: [String]
    var isClean: Bool { filesChanged == 0 && insertions == 0 && deletions == 0 }

    /// Parses `git diff --shortstat` output.
    static func parse(shortstat: String, changedFiles: [String]) -> GitDiffStat {
        var files = 0, ins = 0, del = 0
        let components = shortstat.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        for component in components {
            if component.contains("file") {
                files = Int(component.split(separator: " ").first ?? "") ?? 0
            } else if component.contains("insertion") {
                ins = Int(component.split(separator: " ").first ?? "") ?? 0
            } else if component.contains("deletion") {
                del = Int(component.split(separator: " ").first ?? "") ?? 0
            }
        }
        return GitDiffStat(filesChanged: files, insertions: ins, deletions: del, changedFiles: changedFiles)
    }
}

enum GitError: LocalizedError {
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let msg): return msg
        }
    }
}
