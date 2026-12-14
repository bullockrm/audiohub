import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

/// One application that has an audio connection, with all of its helper processes folded in.
struct AudioApp: Identifiable, Hashable {
    /// Stable key used for persisted settings: the app's bundle ID, else a path/process-based key.
    let id: String
    let name: String
    let appPath: String?
    /// Core Audio process objects belonging to this app (main process plus helpers).
    var processObjects: [AudioObjectID]
    var isPlaying: Bool
    var kind: Kind

    enum Kind: Int, Hashable {
        /// A normal app with a Dock icon.
        case app
        /// Inside an app bundle but not a Dock app (menu bar helpers, notification centers, agents).
        case background
        /// Not part of any app bundle (system daemons, command-line tools).
        case process
    }
}

// MARK: - Mapping processes to apps

private struct AppIdentity {
    let key: String
    let name: String
    let path: String?
}

/// Chrome, Electron apps, Slack, Zoom etc. play audio from helper processes buried inside the app
/// bundle, and WebKit plays Safari's audio from an XPC service. This maps any process back to the
/// app the user would recognise.
private enum AppIdentityResolver {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t

    /// `responsibility_get_pid_responsible_for_pid` is a private libSystem function that returns the
    /// app that launched a process (e.g. Safari for its WebKit GPU process). Looked up at runtime,
    /// so nothing breaks if a future macOS removes it.
    private static let responsibleFn: ResponsibleFn? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFn.self)
    }()

    private static var cache: [pid_t: AppIdentity] = [:]
    private static var bundleCache: [String: AppIdentity] = [:]

    static func resolve(pid: pid_t, bundleHint: String?) -> (key: String, name: String, path: String?) {
        let identity: AppIdentity
        if let cached = cache[pid] {
            identity = cached
        } else {
            identity = compute(pid: pid, bundleHint: bundleHint)
            cache[pid] = identity
        }
        return (identity.key, identity.name, identity.path)
    }

    private static func compute(pid: pid_t, bundleHint: String?) -> AppIdentity {
        if let path = executablePath(pid), let app = outermostApp(in: path) {
            return identity(forAppAt: app)
        }
        if let responsible = responsibleFn?(pid), responsible != pid, responsible > 0,
           let path = executablePath(responsible), let app = outermostApp(in: path) {
            return identity(forAppAt: app)
        }
        let exe = executablePath(pid).map { URL(fileURLWithPath: $0).lastPathComponent }
        let name = exe ?? bundleHint?.components(separatedBy: ".").last ?? "Process \(pid)"
        return AppIdentity(key: "proc:" + (bundleHint ?? name), name: name, path: nil)
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        let size = 4 * Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: size)
        let length = proc_pidpath(pid, &buffer, UInt32(size))
        return length > 0 ? String(cString: buffer) : nil
    }

    /// `/Applications/Google Chrome.app/Contents/Frameworks/.../Helper.app/Contents/MacOS/Helper`
    /// -> `/Applications/Google Chrome.app`
    private static func outermostApp(in path: String) -> String? {
        var built = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            built += "/" + component
            if component.hasSuffix(".app") { return built }
        }
        return nil
    }

    private static func identity(forAppAt path: String) -> AppIdentity {
        if let cached = bundleCache[path] { return cached }
        let bundle = Bundle(path: path)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let result = AppIdentity(key: bundle?.bundleIdentifier ?? "path:" + path, name: name, path: path)
        bundleCache[path] = result
        return result
    }
}

// MARK: - Catalog

/// Lists the apps that currently have a Core Audio connection (playing or not).
@MainActor
final class AudioProcessCatalog: ObservableObject {
    @Published private(set) var apps: [AudioApp] = []

    /// Called when the app list changed.
    var onChange: (() -> Void)?

    private var listener: PropertyListener?
    private var timer: Timer?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    init() {
        listener = PropertyListener(
            object: CA.system,
            address: CA.address(kAudioHardwarePropertyProcessObjectList)
        ) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        // "Is playing" is not observable per process without one listener each; poll gently.
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    /// This app's own Core Audio process object. Needed to keep the global tap from
    /// capturing our own output (which would feed back).
    func ownProcessObject() -> AudioObjectID? {
        CA.processObject(forPID: ownPID)
    }

    func refresh() {
        var groups: [String: AudioApp] = [:]

        // Which running apps are regular (Dock) apps, by bundle path.
        var regularPaths = Set<String>()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let path = app.bundleURL?.path { regularPaths.insert(path) }
        }

        for object in CA.array(CA.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
            guard let pid = CA.scalar(object, kAudioProcessPropertyPID, default: Int32(-1)),
                  pid > 0, pid != ownPID
            else { continue }

            let playing = (CA.scalar(object, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) ?? 0) != 0
            let bundleHint = CA.string(object, kAudioProcessPropertyBundleID)
            let identity = AppIdentityResolver.resolve(pid: pid, bundleHint: bundleHint)

            if var existing = groups[identity.key] {
                existing.processObjects.append(object)
                existing.isPlaying = existing.isPlaying || playing
                groups[identity.key] = existing
            } else {
                let kind: AudioApp.Kind
                if let path = identity.path {
                    kind = regularPaths.contains(path) ? .app : .background
                } else {
                    kind = .process
                }
                groups[identity.key] = AudioApp(
                    id: identity.key, name: identity.name, appPath: identity.path,
                    processObjects: [object], isPlaying: playing, kind: kind)
            }
        }

        var list = Array(groups.values)
        for i in list.indices { list[i].processObjects.sort() }
        list.sort {
            if $0.isPlaying != $1.isPlaying { return $0.isPlaying }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

        if list != apps {
            apps = list
            onChange?()
        }
    }
}
