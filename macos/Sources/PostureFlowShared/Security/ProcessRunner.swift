import Foundation

/// Deadlock-free subprocess runner for macOS (`PostureFlowShared` & `PostureFlowHelper`).
/// Always drains stdout/stderr pipes concurrently BEFORE `waitUntilExit()` to prevent
/// 64 KB pipe-buffer deadlocks, and never calls `waitUntilExit()` if `run()` throws.
public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdoutData: Data
    public let stderrData: Data

    public var success: Bool { exitCode == 0 }
    public var stdout: String { String(data: stdoutData, encoding: .utf8) ?? "" }
    public var stderr: String { String(data: stderrData, encoding: .utf8) ?? "" }
}

public enum ProcessRunner {
    /// Runs `executablePath` with `arguments`, capturing stdout (and optionally stderr).
    /// Unused streams are routed to `/dev/null` so child output can never fill an unread pipe.
    public static func run(
        _ executablePath: String,
        arguments: [String] = [],
        captureStdout: Bool = true,
        captureStderr: Bool = false
    ) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let outPipe: Pipe? = captureStdout ? Pipe() : nil
        let errPipe: Pipe? = captureStderr ? Pipe() : nil

        process.standardOutput = outPipe ?? FileHandle.nullDevice
        process.standardError = errPipe ?? FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            let errBytes = Data(error.localizedDescription.utf8)
            return ProcessResult(exitCode: -1, stdoutData: Data(), stderrData: errBytes)
        }

        var outData = Data()
        var errData = Data()

        if let outPipe, let errPipe {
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
        } else if let outPipe {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        } else if let errPipe {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        }

        process.waitUntilExit()
        return ProcessResult(
            exitCode: process.terminationStatus,
            stdoutData: outData,
            stderrData: errData
        )
    }
}
