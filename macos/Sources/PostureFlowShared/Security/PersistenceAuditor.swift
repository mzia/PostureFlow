import Foundation

/// Category of macOS persistence mechanism audited by `PersistenceAuditor`.
public enum PersistenceCategory: String, Codable, Sendable, Equatable {
    case userLaunchAgent = "User LaunchAgent"
    case globalLaunchAgent = "Global LaunchAgent"
    case globalLaunchDaemon = "Global LaunchDaemon"
    case shellProfile = "Shell Profile"
    case hostsFile = "Hosts File"
}

/// Snapshot entry representing a single persistence item on macOS.
public struct PersistenceEntry: Codable, Sendable, Equatable, Hashable {
    public let category: PersistenceCategory
    public let path: String
    public let label: String
    public let targetBinary: String?
    public let isSigned: Bool
    public let isAppleSigned: Bool
    public let signingIdentifier: String?
    public let fileSizeBytes: Int64
    public let modifiedAt: Date?

    public init(
        category: PersistenceCategory,
        path: String,
        label: String,
        targetBinary: String? = nil,
        isSigned: Bool = false,
        isAppleSigned: Bool = false,
        signingIdentifier: String? = nil,
        fileSizeBytes: Int64 = 0,
        modifiedAt: Date? = nil
    ) {
        self.category = category
        self.path = path
        self.label = label
        self.targetBinary = targetBinary
        self.isSigned = isSigned
        self.isAppleSigned = isAppleSigned
        self.signingIdentifier = signingIdentifier
        self.fileSizeBytes = fileSizeBytes
        self.modifiedAt = modifiedAt
    }

    /// True if this LaunchAgent/Daemon points to an unsigned or missing binary.
    public var isSuspicious: Bool {
        switch category {
        case .userLaunchAgent, .globalLaunchAgent, .globalLaunchDaemon:
            return !isSigned
        case .shellProfile, .hostsFile:
            return false
        }
    }
}

/// Diff between two persistence snapshots to detect unauthorized additions or modifications.
public struct PersistenceDiff: Codable, Sendable, Equatable {
    public let added: [PersistenceEntry]
    public let removed: [PersistenceEntry]
    public let modified: [PersistenceEntry]

    public var hasChanges: Bool {
        !added.isEmpty || !removed.isEmpty || !modified.isEmpty
    }

    public init(added: [PersistenceEntry] = [], removed: [PersistenceEntry] = [], modified: [PersistenceEntry] = []) {
        self.added = added
        self.removed = removed
        self.modified = modified
    }
}

/// Native macOS Persistence & Autorun Auditor (LaunchAgents, LaunchDaemons, shell RC, `/etc/hosts`)
/// with `Security.framework` code-signature verification and snapshot diffing.
public struct PersistenceAuditor: Sendable {
    public init() {}

    /// Default baseline snapshot file location (`~/.config/postureflow/persistence-baseline.json`).
    public static var baselineURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("postureflow", isDirectory: true)
            .appendingPathComponent("persistence-baseline.json")
    }

    /// Performs a full audit of macOS persistence directories and shell startup files.
    public static func scanAll(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [PersistenceEntry] {
        var entries: [PersistenceEntry] = []

        let plistLocations: [(PersistenceCategory, URL)] = [
            (.userLaunchAgent, homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)),
            (.globalLaunchAgent, URL(fileURLWithPath: "/Library/LaunchAgents", isDirectory: true)),
            (.globalLaunchDaemon, URL(fileURLWithPath: "/Library/LaunchDaemons", isDirectory: true))
        ]

        for (category, dirURL) in plistLocations {
            entries.append(contentsOf: scanLaunchDirectory(dirURL, category: category))
        }

        let watchedFiles: [(PersistenceCategory, URL, String)] = [
            (.shellProfile, homeDirectory.appendingPathComponent(".zshrc"), ".zshrc"),
            (.shellProfile, homeDirectory.appendingPathComponent(".zprofile"), ".zprofile"),
            (.shellProfile, homeDirectory.appendingPathComponent(".bashrc"), ".bashrc"),
            (.hostsFile, URL(fileURLWithPath: "/etc/hosts"), "/etc/hosts")
        ]

        for (category, fileURL, label) in watchedFiles where FileManager.default.fileExists(atPath: fileURL.path) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let modDate = attrs?[.modificationDate] as? Date
            entries.append(PersistenceEntry(
                category: category,
                path: fileURL.path,
                label: label,
                targetBinary: nil,
                isSigned: true,
                isAppleSigned: false,
                signingIdentifier: nil,
                fileSizeBytes: size,
                modifiedAt: modDate
            ))
        }

        return entries.sorted { $0.path < $1.path }
    }

    /// Scans a LaunchAgents or LaunchDaemons directory, parsing each `.plist` and verifying its binary signature.
    public static func scanLaunchDirectory(_ dirURL: URL, category: PersistenceCategory) -> [PersistenceEntry] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return []
        }

        var entries: [PersistenceEntry] = []
        for url in items where url.pathExtension.lowercased() == "plist" {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let modDate = attrs?[.modificationDate] as? Date

            var label = url.deletingPathExtension().lastPathComponent
            var targetBinary: String?

            if let data = try? Data(contentsOf: url),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                if let plistLabel = plist["Label"] as? String, !plistLabel.isEmpty {
                    label = plistLabel
                }
                if let prog = plist["Program"] as? String, !prog.isEmpty {
                    targetBinary = prog
                } else if let args = plist["ProgramArguments"] as? [String], let first = args.first, !first.isEmpty {
                    targetBinary = first
                }
            }

            let sigInfo: CodeSignatureInfo
            if let bin = targetBinary, fm.fileExists(atPath: bin) {
                sigInfo = AIPortGuard.inspectStaticCodeSignature(atPath: bin)
            } else {
                sigInfo = CodeSignatureInfo()
            }

            entries.append(PersistenceEntry(
                category: category,
                path: url.path,
                label: label,
                targetBinary: targetBinary,
                isSigned: sigInfo.isSigned && sigInfo.isValid,
                isAppleSigned: sigInfo.isAppleSigned,
                signingIdentifier: sigInfo.signingIdentifier,
                fileSizeBytes: size,
                modifiedAt: modDate
            ))
        }

        return entries
    }

    /// Computes added, removed, and modified persistence entries between a baseline and current scan.
    public static func computeDiff(baseline: [PersistenceEntry], current: [PersistenceEntry]) -> PersistenceDiff {
        let baseByPath = Dictionary(uniqueKeysWithValues: baseline.map { ($0.path, $0) })
        let currByPath = Dictionary(uniqueKeysWithValues: current.map { ($0.path, $0) })

        var added: [PersistenceEntry] = []
        var removed: [PersistenceEntry] = []
        var modified: [PersistenceEntry] = []

        for (path, entry) in currByPath {
            guard let prev = baseByPath[path] else {
                added.append(entry)
                continue
            }
            if prev.targetBinary != entry.targetBinary
                || prev.fileSizeBytes != entry.fileSizeBytes
                || prev.signingIdentifier != entry.signingIdentifier
                || prev.isSigned != entry.isSigned {
                modified.append(entry)
            }
        }

        for (path, entry) in baseByPath where currByPath[path] == nil {
            removed.append(entry)
        }

        return PersistenceDiff(
            added: added.sorted { $0.path < $1.path },
            removed: removed.sorted { $0.path < $1.path },
            modified: modified.sorted { $0.path < $1.path }
        )
    }

    /// Saves a persistence baseline snapshot to disk.
    public static func saveBaseline(_ entries: [PersistenceEntry], to url: URL = baselineURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: url, options: .atomic)
    }

    /// Loads a previously saved baseline snapshot if present.
    public static func loadBaseline(from url: URL = baselineURL) -> [PersistenceEntry]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([PersistenceEntry].self, from: data)
    }
}
