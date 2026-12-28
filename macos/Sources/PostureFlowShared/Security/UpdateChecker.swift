import Foundation

/// Report describing local repository and remote `origin` update status across machines.
public struct UpdateCheckReport: Codable, Equatable, Sendable {
    public var currentVersion: String
    public var repoPath: String?
    public var branch: String
    public var detachedHead: Bool
    public var localCommit: String?
    public var remoteCommit: String?
    public var commitsBehind: Int
    public var commitsAhead: Int
    public var dirtyFilesCount: Int
    public var incomingCommits: [String]
    public var updateAvailable: Bool
    public var fetchError: String?
    public var summary: String

    public init(
        currentVersion: String = "1.0.1",
        repoPath: String? = nil,
        branch: String = "main",
        detachedHead: Bool = false,
        localCommit: String? = nil,
        remoteCommit: String? = nil,
        commitsBehind: Int = 0,
        commitsAhead: Int = 0,
        dirtyFilesCount: Int = 0,
        incomingCommits: [String] = [],
        updateAvailable: Bool = false,
        fetchError: String? = nil,
        summary: String = ""
    ) {
        self.currentVersion = currentVersion
        self.repoPath = repoPath
        self.branch = branch
        self.detachedHead = detachedHead
        self.localCommit = localCommit
        self.remoteCommit = remoteCommit
        self.commitsBehind = commitsBehind
        self.commitsAhead = commitsAhead
        self.dirtyFilesCount = dirtyFilesCount
        self.incomingCommits = incomingCommits
        self.updateAvailable = updateAvailable
        self.fetchError = fetchError
        self.summary = summary
    }
}

/// Cross-machine git & GitHub update checker for PostureFlow on macOS.
public enum UpdateChecker {
    public static let appVersion = "1.0.1"
    public static let githubRepoURL = "https://github.com/mzia/PostureFlow"

    /// Validates a git branch name to prevent flag/ref injection.
    public static func isValidBranchName(_ branch: String) -> Bool {
        guard !branch.isEmpty, branch.count <= 128 else { return false }
        guard !branch.hasPrefix("-"), !branch.hasPrefix("/"), !branch.hasSuffix("/") else { return false }
        guard !branch.contains(".."), !branch.contains("//"), !branch.contains("@{") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-_."))
        return branch.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Confirms the candidate directory is a genuine, safely owned PostureFlow repository.
    private static func isTrustedPostureFlowRepo(at path: String) -> Bool {
        let fm = FileManager.default
        let resolved = (path as NSString).resolvingSymlinksInPath
        let gitDir = (resolved as NSString).appendingPathComponent(".git")
        let cargoFile = (resolved as NSString).appendingPathComponent("Cargo.toml")

        guard fm.fileExists(atPath: gitDir), fm.fileExists(atPath: cargoFile) else {
            return false
        }

        guard let cargoText = try? String(contentsOfFile: cargoFile, encoding: .utf8),
              cargoText.contains("name = \"postureflow\"") else {
            return false
        }

        let currentUID = geteuid()
        for checkPath in [resolved, gitDir] {
            guard let attrs = try? fm.attributesOfItem(atPath: checkPath),
                  let ownerID = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
                  let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
                return false
            }
            // Reject world-writable directories or directories owned by another non-root user
            if (perms & 0o002) != 0 {
                return false
            }
            if currentUID != 0 && ownerID != currentUID && ownerID != 0 {
                return false
            }
        }

        return true
    }

    /// Locates the PostureFlow git checkout on this Mac.
    public static func locateGitRepo() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let envRepo = ProcessInfo.processInfo.environment["POSTUREFLOW_REPO"],
           !envRepo.isEmpty,
           envRepo.hasPrefix("/") {
            candidates.append(envRepo)
        }

        let cwd = fm.currentDirectoryPath
        candidates.append(cwd)
        candidates.append((cwd as NSString).deletingLastPathComponent)

        if let exeURL = Bundle.main.executableURL {
            var dir = exeURL.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(dir.path)
                dir = dir.deletingLastPathComponent()
            }
        }

        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append("\(home)/workspace/PostureFlow")
        candidates.append("\(home)/PostureFlow")
        candidates.append("\(home)/Projects/PostureFlow")
        candidates.append("\(home)/Developer/PostureFlow")

        for path in candidates {
            if isTrustedPostureFlowRepo(at: path) {
                return (path as NSString).resolvingSymlinksInPath
            }
        }

        return nil
    }

    /// Runs git safely while draining stdout/stderr concurrently BEFORE waitUntilExit()
    /// to prevent the 64 KB pipe-buffer deadlock.
    @discardableResult
    private static func runGit(repo: String, args: [String]) -> (success: Bool, output: String, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo] + args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return (false, "", error.localizedDescription)
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus == 0, outStr, errStr)
    }

    /// Checks `origin/<branch>` for new cross-machine commits (e.g. pushed from Pop!_OS Framework).
    public static func checkForUpdates(fetchRemote: Bool = true) -> UpdateCheckReport {
        var report = UpdateCheckReport(currentVersion: appVersion, branch: "main")

        guard let repo = locateGitRepo() else {
            report.summary = "PostureFlow v\(appVersion) (No local git repository detected)"
            return report
        }

        report.repoPath = repo

        let branchRes = runGit(repo: repo, args: ["rev-parse", "--abbrev-ref", "HEAD"])
        if branchRes.success {
            if branchRes.output == "HEAD" {
                report.detachedHead = true
                report.branch = "HEAD"
            } else if isValidBranchName(branchRes.output) {
                report.branch = branchRes.output
            }
        }

        if fetchRemote {
            let fetchRes = runGit(repo: repo, args: ["fetch", "origin", "--prune", "--quiet"])
            if !fetchRes.success {
                report.fetchError = fetchRes.error.isEmpty ? "git fetch failed" : fetchRes.error
            }
        }

        let compareBranch = report.detachedHead ? "main" : report.branch
        let remoteRef = "origin/\(compareBranch)"

        let localRes = runGit(repo: repo, args: ["log", "-1", "--format=%h (%cr) %s", "HEAD"])
        if localRes.success && !localRes.output.isEmpty {
            report.localCommit = localRes.output
        }

        let remoteRes = runGit(repo: repo, args: ["log", "-1", "--format=%h (%cr) %s", remoteRef])
        if remoteRes.success && !remoteRes.output.isEmpty {
            report.remoteCommit = remoteRes.output
        }

        let behindRes = runGit(repo: repo, args: ["rev-list", "--count", "HEAD..\(remoteRef)"])
        if behindRes.success, let count = Int(behindRes.output) {
            report.commitsBehind = count
        }

        let aheadRes = runGit(repo: repo, args: ["rev-list", "--count", "\(remoteRef)..HEAD"])
        if aheadRes.success, let count = Int(aheadRes.output) {
            report.commitsAhead = count
        }

        let statusRes = runGit(repo: repo, args: ["status", "--porcelain"])
        if statusRes.success && !statusRes.output.isEmpty {
            report.dirtyFilesCount = statusRes.output
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .count
        }

        if report.commitsBehind > 0 {
            let logRes = runGit(repo: repo, args: ["log", "HEAD..\(remoteRef)", "--oneline", "-n", "10"])
            if logRes.success && !logRes.output.isEmpty {
                report.incomingCommits = logRes.output
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        }

        report.updateAvailable = report.commitsBehind > 0

        if let fetchErr = report.fetchError {
            report.summary = "Could not reach origin (\(fetchErr)); cached state shows \(report.commitsBehind) commit(s) behind \(remoteRef)"
        } else if report.detachedHead {
            report.summary = "Detached HEAD (\(report.commitsBehind) commit(s) behind \(remoteRef)); checkout a branch to update"
        } else if report.updateAvailable {
            let dirtySuffix = report.dirtyFilesCount > 0 ? " (\(report.dirtyFilesCount) local uncommitted)" : ""
            report.summary = "Update available: \(report.commitsBehind) new commit(s) on \(remoteRef)\(dirtySuffix)"
        } else if report.commitsAhead > 0 {
            let dirtySuffix = report.dirtyFilesCount > 0 ? ", \(report.dirtyFilesCount) uncommitted" : ""
            report.summary = "Up to date (\(report.commitsAhead) local commit(s) ahead\(dirtySuffix))"
        } else {
            let shaRes = runGit(repo: repo, args: ["rev-parse", "--short", "HEAD"])
            let shortSHA = shaRes.success && !shaRes.output.isEmpty ? shaRes.output : "HEAD"
            let dirtySuffix = report.dirtyFilesCount > 0 ? ", \(report.dirtyFilesCount) uncommitted" : ""
            report.summary = "Up to date (v\(appVersion), \(shortSHA) on \(report.branch)\(dirtySuffix))"
        }

        return report
    }

    /// Fast-forwards the local git checkout from `origin/<branch>`, safely stashing and restoring
    /// any uncommitted tracked modifications.
    public static func applyUpdate() -> (success: Bool, message: String) {
        guard let repo = locateGitRepo() else {
            return (false, "Could not locate local PostureFlow git repository.")
        }

        let report = checkForUpdates(fetchRemote: true)
        if let fetchErr = report.fetchError {
            return (false, "Failed to fetch from origin: \(fetchErr)")
        }
        if report.detachedHead || !isValidBranchName(report.branch) {
            return (false, "Refusing to auto-update on a detached HEAD or invalid branch. Checkout a branch (e.g. 'git checkout main') first.")
        }
        if !report.updateAvailable {
            return (true, "Already up to date: \(report.summary)")
        }

        let remoteRef = "origin/\(report.branch)"
        let stashBefore = runGit(repo: repo, args: ["rev-parse", "-q", "--verify", "refs/stash"])
        let trackedStatus = runGit(repo: repo, args: ["status", "--porcelain", "-uno"])
        let hasTrackedChanges = trackedStatus.success && !trackedStatus.output.isEmpty

        var createdStash = false
        if hasTrackedChanges {
            let stashRes = runGit(repo: repo, args: ["stash", "push", "-m", "postureflow-auto-update"])
            if !stashRes.success {
                return (false, "Failed to stash local changes: \(stashRes.error)")
            }
            let stashAfter = runGit(repo: repo, args: ["rev-parse", "-q", "--verify", "refs/stash"])
            createdStash = stashAfter.success && !stashAfter.output.isEmpty && stashAfter.output != stashBefore.output
        }

        let mergeRes = runGit(repo: repo, args: ["merge", "--ff-only", remoteRef])
        if !mergeRes.success {
            if createdStash {
                _ = runGit(repo: repo, args: ["stash", "pop"])
            }
            return (false, "Fast-forward merge from \(remoteRef) failed: \(mergeRes.error)")
        }

        if createdStash {
            let popRes = runGit(repo: repo, args: ["stash", "pop"])
            if !popRes.success {
                return (false, "Fast-forwarded to \(remoteRef), but 'git stash pop' had conflicts in \(repo).")
            }
        }

        let newHead = runGit(repo: repo, args: ["log", "-1", "--format=%h (%s)", "HEAD"]).output
        return (true, "Updated \(report.commitsBehind) commit(s) from \(remoteRef) -> \(newHead). Run ./install.sh to rebuild.")
    }
}
