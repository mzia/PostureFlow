import Foundation
import Darwin
import Security

/// Exposure classification for a listening local network socket.
public enum SocketExposureLevel: String, Codable, Sendable, Equatable {
    case loopbackOnly = "loopback"
    case exposedAllInterfaces = "exposed"
    case specificInterface = "interface"
}

/// Code signing posture of a process owning a network socket or persistence item.
public struct CodeSignatureInfo: Codable, Sendable, Equatable {
    public let isSigned: Bool
    public let isValid: Bool
    public let isAppleSigned: Bool
    public let signingIdentifier: String?
    public let teamIdentifier: String?

    public init(
        isSigned: Bool = false,
        isValid: Bool = false,
        isAppleSigned: Bool = false,
        signingIdentifier: String? = nil,
        teamIdentifier: String? = nil
    ) {
        self.isSigned = isSigned
        self.isValid = isValid
        self.isAppleSigned = isAppleSigned
        self.signingIdentifier = signingIdentifier
        self.teamIdentifier = teamIdentifier
    }

    public var summary: String {
        if isAppleSigned && isValid {
            return "Apple Signed (\(signingIdentifier ?? "platform"))"
        } else if isSigned && isValid {
            let team = teamIdentifier.map { " [\($0)]" } ?? ""
            return "Signed: \(signingIdentifier ?? "unknown")\(team)"
        } else if isSigned {
            return "Invalid Signature (\(signingIdentifier ?? "unknown"))"
        }
        return "Unsigned"
    }
}

/// Metadata for a listening TCP/UDP socket discovered via Darwin `libproc` or `lsof`.
public struct ListeningSocketInfo: Codable, Sendable, Equatable {
    public let pid: Int32
    public let processName: String
    public let executablePath: String?
    public let proto: String
    public let bindAddress: String
    public let port: Int
    public let exposure: SocketExposureLevel
    public let isAIServicePort: Bool
    public let aiServiceLabel: String?
    public let signature: CodeSignatureInfo

    public init(
        pid: Int32,
        processName: String,
        executablePath: String? = nil,
        proto: String,
        bindAddress: String,
        port: Int,
        exposure: SocketExposureLevel,
        isAIServicePort: Bool,
        aiServiceLabel: String? = nil,
        signature: CodeSignatureInfo = CodeSignatureInfo()
    ) {
        self.pid = pid
        self.processName = processName
        self.executablePath = executablePath
        self.proto = proto
        self.bindAddress = bindAddress
        self.port = port
        self.exposure = exposure
        self.isAIServicePort = isAIServicePort
        self.aiServiceLabel = aiServiceLabel
        self.signature = signature
    }
}

/// Audit summary returned by `AIPortGuard.scanListeningSockets()`.
public struct AIPortAuditReport: Codable, Sendable, Equatable {
    public let sockets: [ListeningSocketInfo]
    public let exposedAIServices: [ListeningSocketInfo]
    public let exposedNonLoopbackCount: Int
    public let unsignedListenerCount: Int

    public init(sockets: [ListeningSocketInfo]) {
        self.sockets = sockets
        self.exposedAIServices = sockets.filter { $0.isAIServicePort && $0.exposure == .exposedAllInterfaces }
        self.exposedNonLoopbackCount = sockets.filter { $0.exposure == .exposedAllInterfaces }.count
        self.unsignedListenerCount = sockets.filter { !$0.signature.isSigned || !$0.signature.isValid }.count
    }
}

/// Native macOS Local AI & MCP Port Exposure Guard using Darwin `libproc` and `Security.framework`.
public struct AIPortGuard: Sendable {
    /// Well-known local AI inference, notebook, and MCP HTTP/SSE ports.
    public static let knownAIPorts: [Int: String] = [
        11434: "Ollama Local LLM",
        1234: "LM Studio Server",
        8888: "JupyterLab / Notebook",
        8000: "vLLM / FastAPI AI Server",
        7860: "Gradio / WebUI",
        3000: "Open WebUI / Local Dev",
        3001: "MCP SSE / WebUI",
        5000: "LocalAI / Flask",
        5001: "KoboldCPP / AI API",
        6333: "Qdrant Vector DB"
    ]

    public init() {}

    /// Classifies a bind address string (`127.0.0.1`, `::1`, `0.0.0.0`, `*`, `::`, etc.).
    public static func classifyBindAddress(_ address: String) -> SocketExposureLevel {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "127.0.0.1" || trimmed == "::1" || trimmed == "[::1]" || trimmed == "localhost" {
            return .loopbackOnly
        }
        if trimmed.isEmpty || trimmed == "*" || trimmed == "0.0.0.0" || trimmed == "::" || trimmed == "[::]" {
            return .exposedAllInterfaces
        }
        return .specificInterface
    }

    /// Inspects the code signature of an executable path via `Security.framework`.
    public static func inspectStaticCodeSignature(atPath path: String) -> CodeSignatureInfo {
        let url = URL(fileURLWithPath: path)
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return CodeSignatureInfo()
        }

        let isValid = (SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess)

        var infoDict: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoDict) == errSecSuccess,
              let info = infoDict as? [String: Any] else {
            return CodeSignatureInfo(isSigned: false, isValid: false)
        }

        let signingID = info[kSecCodeInfoIdentifier as String] as? String
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isSigned = signingID != nil
        let isAdHoc = (flags & 0x0002) != 0 // kSecCodeSignatureAdhoc

        // Check Apple platform anchor requirement
        var appleReq: SecRequirement?
        var isApple = false
        if SecRequirementCreateWithString("anchor apple" as CFString, [], &appleReq) == errSecSuccess,
           let req = appleReq {
            isApple = (SecStaticCodeCheckValidity(code, [], req) == errSecSuccess)
        }

        return CodeSignatureInfo(
            isSigned: isSigned && !isAdHoc,
            isValid: isValid && !isAdHoc,
            isAppleSigned: isApple,
            signingIdentifier: signingID,
            teamIdentifier: teamID
        )
    }

    /// Inspects the code signature of a live process PID via `SecCodeCopyGuestWithAttributes`.
    public static func inspectProcessSignature(pid: Int32) -> CodeSignatureInfo {
        var guest: SecCode?
        let attrs: [CFString: Any] = [kSecGuestAttributePid: pid]
        if SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guest) == errSecSuccess,
           let code = guest {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
               let sCode = staticCode {
                var infoDict: CFDictionary?
                if SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoDict) == errSecSuccess,
                   let info = infoDict as? [String: Any] {
                    let signingID = info[kSecCodeInfoIdentifier as String] as? String
                    let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
                    let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
                    let isAdHoc = (flags & 0x0002) != 0
                    let isValid = (SecCodeCheckValidity(code, [], nil) == errSecSuccess)

                    var appleReq: SecRequirement?
                    var isApple = false
                    if SecRequirementCreateWithString("anchor apple" as CFString, [], &appleReq) == errSecSuccess,
                       let req = appleReq {
                        isApple = (SecCodeCheckValidity(code, [], req) == errSecSuccess)
                    }

                    return CodeSignatureInfo(
                        isSigned: signingID != nil && !isAdHoc,
                        isValid: isValid && !isAdHoc,
                        isAppleSigned: isApple,
                        signingIdentifier: signingID,
                        teamIdentifier: teamID
                    )
                }
            }
        }
        return CodeSignatureInfo()
    }

    /// Resolves executable path for a PID using Darwin `proc_pidpath`.
    public static func resolveExecutablePath(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    /// Scans active TCP listening sockets using Darwin `libproc` (zero subprocess overhead for current user / root).
    public static func scanListeningSockets() -> AIPortAuditReport {
        var results: [ListeningSocketInfo] = []
        var seenKeys = Set<String>()

        // 1. Direct Darwin libproc scan
        let estimatedCount = proc_listallpids(nil, 0)
        if estimatedCount > 0 {
            let capacity = Int(estimatedCount) + 64
            var pids = [pid_t](repeating: 0, count: capacity)
            let bytesReturned = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
            let actualCount = Int(bytesReturned) / MemoryLayout<pid_t>.stride

            for idx in 0..<actualCount {
                let pid = pids[idx]
                guard pid > 0 else { continue }

                let fdBufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
                guard fdBufSize > 0 else { continue }

                let fdCount = Int(fdBufSize) / MemoryLayout<proc_fdinfo>.stride
                var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCount)
                let actualFdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, fdBufSize)
                let validFdCount = Int(actualFdBytes) / MemoryLayout<proc_fdinfo>.stride

                var cachedPath: String?
                var cachedSig: CodeSignatureInfo?

                for fIdx in 0..<validFdCount {
                    let fd = fds[fIdx]
                    guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { continue }

                    var sockInfo = socket_fdinfo()
                    let sockLen = proc_pidfdinfo(
                        pid,
                        fd.proc_fd,
                        PROC_PIDFDSOCKETINFO,
                        &sockInfo,
                        Int32(MemoryLayout<socket_fdinfo>.stride)
                    )
                    guard sockLen == MemoryLayout<socket_fdinfo>.stride else { continue }

                    let family = sockInfo.psi.soi_family
                    let kind = sockInfo.psi.soi_kind
                    guard (family == AF_INET || family == AF_INET6), kind == SOCKINFO_TCP else { continue }

                    let tcpState = sockInfo.psi.soi_proto.pri_tcp.tcpsi_state
                    guard tcpState == TSI_S_LISTEN else { continue }

                    let ini = sockInfo.psi.soi_proto.pri_tcp.tcpsi_ini
                    let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
                    guard port > 0 else { continue }

                    let bindAddr: String
                    if family == AF_INET {
                        var addr4 = ini.insi_laddr.ina_46.i46a_addr4
                        var strBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        inet_ntop(AF_INET, &addr4, &strBuf, socklen_t(INET_ADDRSTRLEN))
                        bindAddr = String(cString: strBuf)
                    } else {
                        var addr6 = ini.insi_laddr.ina_6
                        var strBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                        inet_ntop(AF_INET6, &addr6, &strBuf, socklen_t(INET6_ADDRSTRLEN))
                        bindAddr = String(cString: strBuf)
                    }

                    let dedupKey = "\(pid):tcp:\(bindAddr):\(port)"
                    guard !seenKeys.contains(dedupKey) else { continue }
                    seenKeys.insert(dedupKey)

                    if cachedPath == nil {
                        cachedPath = resolveExecutablePath(pid: pid)
                    }
                    if cachedSig == nil {
                        cachedSig = inspectProcessSignature(pid: pid)
                    }

                    let procName = cachedPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "pid-\(pid)"
                    let exposure = classifyBindAddress(bindAddr)
                    let aiLabel = knownAIPorts[port]

                    results.append(ListeningSocketInfo(
                        pid: pid,
                        processName: procName,
                        executablePath: cachedPath,
                        proto: "tcp",
                        bindAddress: bindAddr,
                        port: port,
                        exposure: exposure,
                        isAIServicePort: aiLabel != nil,
                        aiServiceLabel: aiLabel,
                        signature: cachedSig ?? CodeSignatureInfo()
                    ))
                }
            }
        }

        results.sort { lhs, rhs in
            if lhs.isAIServicePort != rhs.isAIServicePort { return lhs.isAIServicePort }
            if lhs.exposure != rhs.exposure { return lhs.exposure == .exposedAllInterfaces }
            return lhs.port < rhs.port
        }

        return AIPortAuditReport(sockets: results)
    }

    /// Parses `lsof -iTCP -sTCP:LISTEN -P -n` output lines (useful for unit tests and cross-user fallback).
    public static func parseLsofOutput(_ output: String) -> [ListeningSocketInfo] {
        var sockets: [ListeningSocketInfo] = []
        var seen = Set<String>()

        for line in output.components(separatedBy: "\n").dropFirst() {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard cols.count >= 9 else { continue }
            let procName = String(cols[0])
            guard let pid = Int32(cols[1]) else { continue }

            // Find the address:port token before "(LISTEN)"
            guard let nameToken = cols.first(where: { $0.contains(":") && !$0.hasPrefix("0x") }) else { continue }
            let nameStr = String(nameToken)
            guard let lastColon = nameStr.lastIndex(of: ":") else { continue }
            let bindAddr = String(nameStr[..<lastColon])
            let portStr = String(nameStr[nameStr.index(after: lastColon)...])
            guard let port = Int(portStr), port > 0 else { continue }

            let key = "\(pid):tcp:\(bindAddr):\(port)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let aiLabel = knownAIPorts[port]
            sockets.append(ListeningSocketInfo(
                pid: pid,
                processName: procName,
                executablePath: nil,
                proto: "tcp",
                bindAddress: bindAddr,
                port: port,
                exposure: classifyBindAddress(bindAddr),
                isAIServicePort: aiLabel != nil,
                aiServiceLabel: aiLabel
            ))
        }

        return sockets
    }
}
