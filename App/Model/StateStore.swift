import Foundation

/// Reads and writes `~/Library/Application Support/AudioHub/state.json`.
/// Saves are debounced so dragging a slider does not hammer the disk.
final class StateStore {
    static let shared = StateStore()

    private let url: URL
    private let queue = DispatchQueue(label: "local.audiohub.state", qos: .utility)
    private var pending: DispatchWorkItem?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AudioHub", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("state.json")
    }

    func load() -> AppState {
        guard let data = try? Data(contentsOf: url) else { return AppState() }
        do {
            return try JSONDecoder().decode(AppState.self, from: data)
        } catch {
            // Keep the unreadable file around instead of silently overwriting it.
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = url.deletingLastPathComponent().appendingPathComponent("state.unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: url, to: backup)
            return AppState()
        }
    }

    func scheduleSave(_ state: AppState) {
        pending?.cancel()
        let url = self.url
        let item = DispatchWorkItem {
            StateStore.write(state, to: url)
        }
        pending = item
        queue.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    func saveNow(_ state: AppState) {
        pending?.cancel()
        StateStore.write(state, to: url)
    }

    private static func write(_ state: AppState, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
