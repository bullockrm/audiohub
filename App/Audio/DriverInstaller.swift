import AppKit
import Foundation

/// Installs / removes the loopback driver. Audio Server Plug-ins must live in
/// /Library/Audio/Plug-Ins/HAL and be loaded by coreaudiod, so this needs admin rights
/// (macOS shows its normal password prompt) and restarts coreaudiod, which makes all audio
/// drop out for a second or two.
enum DriverInstaller {
    static let halDirectory = "/Library/Audio/Plug-Ins/HAL"
    static let installedPath = halDirectory + "/" + AudioHubIDs.driverBundleName

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedPath)
    }

    /// The driver copy embedded in this app's Resources by the build.
    static var bundledDriver: URL? {
        Bundle.main.url(forResource: "AudioHubLoopback", withExtension: "driver")
    }

    static func install() throws {
        guard let source = bundledDriver else {
            throw AudioError("This build does not contain the loopback driver. Build the AudioHubLoopback target first.")
        }
        let script = [
            "/bin/mkdir -p \(shellQuote(halDirectory))",
            "/bin/rm -rf \(shellQuote(installedPath))",
            "/bin/cp -R \(shellQuote(source.path)) \(shellQuote(halDirectory + "/"))",
            "/usr/sbin/chown -R root:wheel \(shellQuote(installedPath))",
            // The app (running as you) keeps the driver's device list here; the driver reads it at startup.
            "/bin/mkdir -p \(shellQuote(AudioHubIDs.configDirectory))",
            "/usr/sbin/chown \(shellQuote(NSUserName())):admin \(shellQuote(AudioHubIDs.configDirectory))",
            "/bin/chmod 775 \(shellQuote(AudioHubIDs.configDirectory))",
            "(/usr/bin/killall coreaudiod || true)",
        ].joined(separator: " && ")
        try runAsAdministrator(script)
    }

    static func uninstall() throws {
        let script = [
            "/bin/rm -rf \(shellQuote(installedPath))",
            "(/usr/bin/killall coreaudiod || true)",
        ].joined(separator: " && ")
        try runAsAdministrator(script)
    }

    // MARK: Helpers

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runAsAdministrator(_ shellCommand: String) throws {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"

        var errorInfo: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        if result == nil {
            let message = errorInfo?["NSAppleScriptErrorMessage"] as? String
            throw AudioError(message ?? "Administrator authorization was cancelled or failed.")
        }
    }
}
