import Foundation

/// The places on a Mac that every sandboxed session is told about.
enum SandboxRules {
    /// What package managers and compilers keep between builds. Folders that
    /// also hold scripts or programs (`.gradle`, `Library/pnpm`) are not here.
    static func caches(home: String) -> [String] {
        [
            ".npm", ".bun/install/cache", "Library/Caches/Yarn", "Library/pnpm/store",
            ".cache/uv", ".cache/pip", "Library/Caches/pip",
            ".cache/clang", "Library/Caches/org.swift.swiftpm", "Library/org.swift.swiftpm",
            "Library/Developer/Xcode/DerivedData", "Library/Caches/CocoaPods",
            "go/pkg", "Library/Caches/go-build", ".cargo/registry", ".cargo/git",
            ".gradle/caches", ".m2/repository",
        ].map { home + "/" + $0 }
    }

    /// Keys, sign-ins, and what tells about the person. A missing one counts
    /// too: it can be made later.
    static func secrets(home: String) -> [String] {
        let files = [
            ".ssh", ".aws", ".azure", ".config/gcloud", ".kube", ".docker/config.json", ".gnupg", ".netrc",
            ".git-credentials", ".config/git/credentials", ".config/gh", ".config/op",
            ".npmrc", ".pypirc", ".cargo/credentials", ".cargo/credentials.toml", ".gem/credentials",
            ".terraform.d/credentials.tfrc.json", ".cache/huggingface/token", ".config/canopy",
            ".zsh_history", ".zsh_sessions", ".bash_history", ".bash_sessions", ".python_history", ".node_repl_history",
            ".psql_history", ".mysql_history", ".sqlite_history", ".local/share/fish/fish_history",
            "Library/Keychains", "Library/Cookies", "Library/Safari", "Library/Messages", "Library/Mail",
            "Library/Containers/com.apple.Safari",
        ]
        let browsers = [
            "Google/Chrome", "Chromium", "Firefox", "BraveSoftware", "Microsoft Edge", "Arc", "Vivaldi",
        ].map { "Library/Application Support/" + $0 }
        return (files + browsers).map { home + "/" + $0 }
    }

    /// Apple's library and `mktemp` ignore `TMPDIR`, so the shared folders stay
    /// writable. Except what programs outside run or trust from there:
    /// `xcrun_db` decides which compiler and git the whole Mac uses.
    static func temporary() -> (writable: [String], exceptPrefixes: [String]) {
        var writable = ["/private/tmp", "/private/var/tmp"]
        var except = ["/private/tmp/claude-", "/private/tmp/tmux-", "/private/tmp/com.apple.launchd."]
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0,
           let resolved = realpath(buffer, nil) {
            defer { free(resolved) }
            let folder = String(cString: resolved)
            writable.append(folder)
            except.append(folder + "/xcrun_db")
        }
        return (writable, except)
    }
}
