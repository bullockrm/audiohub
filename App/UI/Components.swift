import AppKit
import SwiftUI

// MARK: - Formatting

func formatDB(_ value: Float, signed: Bool = true) -> String {
    if value <= -59.9 { return "-∞" }
    return signed ? String(format: "%+.1f", value) : String(format: "%.1f", value)
}

// MARK: - Vertical slider (EQ bands, preamp, output gain)

/// A compact vertical slider. Drag to set, double-click to reset, VoiceOver adjustable.
struct VerticalSlider: View {
    @Binding var value: Float
    var range: ClosedRange<Float> = -12...12
    var defaultValue: Float = 0
    var step: Float = 0.5
    var height: CGFloat = 130

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let midX = geo.size.width / 2
            let span = range.upperBound - range.lowerBound
            let frac = CGFloat((min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / span)
            let zeroFrac = CGFloat((defaultValue - range.lowerBound) / span)

            ZStack {
                Capsule()
                    .fill(Color.secondary.opacity(0.25))
                    .frame(width: 4, height: h)
                    .position(x: midX, y: h / 2)
                // fill between the default value and the thumb
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 4, height: max(abs(frac - zeroFrac) * h, 0.5))
                    .position(x: midX, y: h * (1 - (frac + zeroFrac) / 2))
                // default-value tick
                Rectangle()
                    .fill(Color.secondary.opacity(0.7))
                    .frame(width: 14, height: 1)
                    .position(x: midX, y: h * (1 - zeroFrac))
                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(Circle().stroke(Color.secondary.opacity(0.7), lineWidth: 1))
                    .frame(width: 14, height: 14)
                    .position(x: midX, y: h * (1 - frac))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    let f = 1 - min(max(drag.location.y / h, 0), 1)
                    var v = range.lowerBound + Float(f) * span
                    v = (v / step).rounded() * step
                    value = min(max(v, range.lowerBound), range.upperBound)
                }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = defaultValue })
        }
        .frame(width: 26, height: height)
        .accessibilityElement()
        .accessibilityValue(Text("\(formatDB(value)) decibels"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(value + step, range.upperBound)
            case .decrement: value = max(value - step, range.lowerBound)
            @unknown default: break
            }
        }
    }
}

// MARK: - Level meter

/// Peak meter with a quick fall-off. `peak` is polled ~24 times a second and should return the
/// peak since the last call (the router's meters read-and-reset).
struct LevelMeter: View {
    var peak: () -> Float
    var height: CGFloat = 4

    private final class Smoother {
        var level: Float = 0
        func next(_ p: Float) -> Float {
            level = max(p, level * 0.82)
            return level
        }
    }

    @ViewState private var smoother = Smoother()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 24.0)) { _ in
            let level = smoother.next(peak())
            let db = 20 * log10(max(level, 0.00001))
            let fraction = CGFloat(min(max((db + 60) / 60, 0), 1))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(db > -1 ? Color.red : (db > -9 ? Color.orange : Color.green))
                        .frame(width: max(geo.size.width * fraction, fraction > 0 ? 2 : 0))
                }
            }
            .frame(height: height)
        }
    }
}

// MARK: - Small helpers

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Pop-up menu

/// A menu shown at the mouse, built from closures. Used where a SwiftUI `Menu` cannot go, such as
/// on a patchbay port that also takes drags.
struct PopupMenuItem {
    var title: String
    var checked = false
    var enabled = true
    var children: [PopupMenuItem] = []
    var action: (() -> Void)?

    static let separator = PopupMenuItem(title: "-")
    static func header(_ title: String) -> PopupMenuItem { PopupMenuItem(title: title, enabled: false) }
}

@MainActor
enum PopupMenu {
    private final class Handler: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }

    static func show(_ items: [PopupMenuItem]) {
        guard !items.isEmpty else { return }
        make(items).popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private static func make(_ items: [PopupMenuItem]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.title == "-" {
                menu.addItem(.separator())
                continue
            }
            let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            entry.state = item.checked ? .on : .off
            entry.isEnabled = item.enabled
            if !item.children.isEmpty {
                entry.submenu = make(item.children)
            } else if let action = item.action {
                let handler = Handler(action)
                entry.target = handler
                entry.action = #selector(Handler.fire)
                entry.representedObject = handler // the target is weak
            }
            menu.addItem(entry)
        }
        return menu
    }
}

extension View {
    /// Double-click (or double-tap) to put a slider back to its neutral value.
    func doubleClickReset<T>(_ binding: Binding<T>, to value: T) -> some View {
        simultaneousGesture(TapGesture(count: 2).onEnded { binding.wrappedValue = value })
            .help("Double-click to reset")
    }
}
