import Foundation
import OSLog

private let permissionLog = Logger(subsystem: "dev.raidr.audiorouter", category: "Permission")

/// Reads and requests the "System Audio Recording" permission.
///
/// Apple has no public API to ask for it or read its state, so this uses the private calls
/// macOS itself uses (`TCCAccessPreflight` / `TCCAccessRequest`). If Apple removes them, the
/// status becomes `.unavailable`: AudioRouter then creates routes anyway and macOS decides.
enum AudioCapturePermission {
    enum Status {
        case authorized
        case denied
        case notDetermined
        /// The private API is gone, so there's no way to know.
        case unavailable
    }

    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @Sendable (Bool) -> Void) -> Void

    nonisolated(unsafe) private static let tccHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    }()

    private static let preflight: PreflightFn? = {
        guard let tccHandle, let sym = dlsym(tccHandle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: PreflightFn.self)
    }()

    private static let request: RequestFn? = {
        guard let tccHandle, let sym = dlsym(tccHandle, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(sym, to: RequestFn.self)
    }()

    static func currentStatus() -> Status {
        // Knowing that nobody has answered yet is no use without a way to ask.
        guard let preflight, request != nil else { return .unavailable }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .notDetermined
        }
    }

    /// Shows the system dialog. macOS only shows it once; after that the answer lives in
    /// System Settings.
    static func request(completion: @escaping @Sendable () -> Void) {
        guard let request else {
            permissionLog.error("TCCAccessRequest unavailable, cannot prompt")
            return
        }
        request("kTCCServiceAudioCapture" as CFString, nil) { granted in
            permissionLog.notice("audio capture permission request result: \(granted, privacy: .public)")
            completion()
        }
    }
}

@MainActor
protocol PermissionProviding: AnyObject {
    var status: AudioCapturePermission.Status { get }
    func request(completion: @escaping @MainActor () -> Void)
}

@MainActor
final class SystemAudioCapturePermission: PermissionProviding {
    var status: AudioCapturePermission.Status { AudioCapturePermission.currentStatus() }

    func request(completion: @escaping @MainActor () -> Void) {
        AudioCapturePermission.request { Task { @MainActor in completion() } }
    }
}
