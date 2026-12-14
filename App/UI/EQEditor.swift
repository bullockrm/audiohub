import SwiftUI

// MARK: - Graph

/// Frequency-response graph with draggable band handles. Drag a dot to change frequency and gain,
/// drag the triangles along the top to move the high-pass / low-pass corners, and double-click empty
/// space to add a band.
struct EQGraph: View {
    @Binding var eq: EQSettings
    @Binding var selected: UUID?
    var sampleRate: Double = 48000

    private enum Handle: Equatable {
        case band(UUID)
        case hpf
        case lpf
    }

    @ViewState private var active: Handle?

    private let minFreq = 20.0
    private let maxFreq = 20000.0
    private let range = 18.0 // dB shown above and below zero

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            Canvas { context, size in
                draw(context: &context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if active == nil { active = nearestHandle(to: drag.startLocation, size: size) }
                        if let active { move(active, to: drag.location, size: size) }
                    }
                    .onEnded { _ in active = nil }
            )
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { tap in
                    guard nearestHandle(to: tap.location, size: size) == nil,
                          eq.bands.count < EQSettings.maxBands else { return }
                    let band = EQBand(type: .peak, freq: Float(freq(atX: tap.location.x, width: size.width)),
                                      gain: Float(db(atY: tap.location.y, height: size.height)), q: 1.0)
                    eq.bands.append(band)
                    selected = band.id
                }
            )
        }
        .frame(height: 200)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.18)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .opacity(eq.enabled ? 1 : 0.45)
        .accessibilityLabel("Equalizer response graph")
    }

    // MARK: Coordinates

    private func x(forFreq f: Double, width: CGFloat) -> CGFloat {
        let t = (log10(max(f, minFreq)) - log10(minFreq)) / (log10(maxFreq) - log10(minFreq))
        return CGFloat(min(max(t, 0), 1)) * width
    }

    private func freq(atX x: CGFloat, width: CGFloat) -> Double {
        let t = Double(min(max(x / max(width, 1), 0), 1))
        return pow(10, log10(minFreq) + t * (log10(maxFreq) - log10(minFreq)))
    }

    private func y(forDB d: Double, height: CGFloat) -> CGFloat {
        height / 2 - CGFloat(d / range) * height / 2
    }

    private func db(atY y: CGFloat, height: CGFloat) -> Double {
        let d = Double((height / 2 - y) / (height / 2)) * range
        return min(max((d * 2).rounded() / 2, -range), range)
    }

    // MARK: Drawing

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let w = size.width, h = size.height

        // grid
        var grid = Path()
        for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
            let gx = x(forFreq: f, width: w)
            grid.move(to: CGPoint(x: gx, y: 0))
            grid.addLine(to: CGPoint(x: gx, y: h))
            let label = f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
            context.draw(Text(label).font(.system(size: 9)).foregroundColor(.secondary),
                         at: CGPoint(x: gx + 2, y: h - 7), anchor: .leading)
        }
        for d in stride(from: -12.0, through: 12.0, by: 6.0) {
            let gy = y(forDB: d, height: h)
            grid.move(to: CGPoint(x: 0, y: gy))
            grid.addLine(to: CGPoint(x: w, y: gy))
            if d != 0 {
                context.draw(Text("\(Int(d)) dB").font(.system(size: 9)).foregroundColor(.secondary),
                             at: CGPoint(x: 3, y: gy - 6), anchor: .leading)
            }
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)
        var zero = Path()
        zero.move(to: CGPoint(x: 0, y: h / 2))
        zero.addLine(to: CGPoint(x: w, y: h / 2))
        context.stroke(zero, with: .color(.secondary.opacity(0.6)), lineWidth: 0.8)

        // response curve
        let steps = max(Int(w / 2), 50)
        let freqs = (0...steps).map { freq(atX: CGFloat($0) / CGFloat(steps) * w, width: w) }
        let response = eq.responseCurve(at: freqs, sampleRate: sampleRate)
        var curve = Path()
        for (i, r) in response.enumerated() {
            let p = CGPoint(x: CGFloat(i) / CGFloat(steps) * w, y: y(forDB: min(max(r, -range), range), height: h))
            if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
        }
        var fill = curve
        fill.addLine(to: CGPoint(x: w, y: h / 2))
        fill.addLine(to: CGPoint(x: 0, y: h / 2))
        fill.closeSubpath()
        context.fill(fill, with: .color(.accentColor.opacity(0.18)))
        context.stroke(curve, with: .color(.accentColor), lineWidth: 2)

        // band handles
        for band in eq.bands {
            let p = position(of: band, size: size)
            let isSelected = selected == band.id
            let r: CGFloat = isSelected ? 7 : 5.5
            let circle = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            context.fill(circle, with: .color(band.enabled ? .accentColor : .gray))
            context.stroke(circle, with: .color(isSelected ? .white : .black.opacity(0.5)), lineWidth: isSelected ? 2 : 1)
        }

        // high-pass / low-pass markers along the top
        for (filter, isHigh) in [(eq.hpf, true), (eq.lpf, false)] where filter.enabled {
            let fx = x(forFreq: Double(filter.freq), width: w)
            var tri = Path()
            tri.move(to: CGPoint(x: fx, y: 16))
            tri.addLine(to: CGPoint(x: fx - 6, y: 4))
            tri.addLine(to: CGPoint(x: fx + 6, y: 4))
            tri.closeSubpath()
            context.fill(tri, with: .color(.orange))
            var line = Path()
            line.move(to: CGPoint(x: fx, y: 16))
            line.addLine(to: CGPoint(x: fx, y: h))
            context.stroke(line, with: .color(.orange.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            context.draw(Text(isHigh ? "HPF" : "LPF").font(.system(size: 9, weight: .bold)).foregroundColor(.orange),
                         at: CGPoint(x: fx + (isHigh ? 9 : -9), y: 9), anchor: isHigh ? .leading : .trailing)
        }
    }

    private func position(of band: EQBand, size: CGSize) -> CGPoint {
        CGPoint(
            x: x(forFreq: Double(band.freq), width: size.width),
            y: y(forDB: band.type.hasGain ? Double(band.gain) : 0, height: size.height))
    }

    // MARK: Interaction

    private func nearestHandle(to point: CGPoint, size: CGSize) -> Handle? {
        var best: (Handle, CGFloat)?
        func consider(_ handle: Handle, _ p: CGPoint) {
            let d = hypot(p.x - point.x, p.y - point.y)
            if d <= 16, d < (best?.1 ?? .infinity) { best = (handle, d) }
        }
        for band in eq.bands { consider(.band(band.id), position(of: band, size: size)) }
        if eq.hpf.enabled { consider(.hpf, CGPoint(x: x(forFreq: Double(eq.hpf.freq), width: size.width), y: 10)) }
        if eq.lpf.enabled { consider(.lpf, CGPoint(x: x(forFreq: Double(eq.lpf.freq), width: size.width), y: 10)) }
        return best?.0
    }

    private func move(_ handle: Handle, to point: CGPoint, size: CGSize) {
        let f = Float(freq(atX: point.x, width: size.width))
        switch handle {
        case .band(let id):
            guard let i = eq.bands.firstIndex(where: { $0.id == id }) else { return }
            eq.bands[i].freq = f
            if eq.bands[i].type.hasGain { eq.bands[i].gain = Float(db(atY: point.y, height: size.height)) }
            selected = id
        case .hpf:
            eq.hpf.freq = min(f, 2000)
        case .lpf:
            eq.lpf.freq = max(f, 1000)
        }
    }
}

// MARK: - Band list and filters

struct EQBandTable: View {
    @Binding var eq: EQSettings
    @Binding var selected: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle("Bands (\(eq.bands.count) of \(EQSettings.maxBands))")
                Spacer()
                Button {
                    eq.addBand()
                    selected = eq.bands.last?.id
                } label: {
                    Label("Add band", systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(eq.bands.count >= EQSettings.maxBands)
            }

            if eq.bands.isEmpty {
                Text("No bands. Add one, or double-click the graph.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    Spacer().frame(width: 20)
                    Text("Type").frame(width: 92, alignment: .leading)
                    Text("Freq (Hz)").frame(width: 76, alignment: .leading)
                    Text("Gain (dB)").frame(width: 66, alignment: .leading)
                    Text("Q").frame(width: 50, alignment: .leading)
                    Spacer()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            ForEach($eq.bands) { $band in
                HStack(spacing: 6) {
                    Toggle("", isOn: $band.enabled).labelsHidden().toggleStyle(.checkbox).frame(width: 20)
                    Picker("", selection: $band.type) {
                        ForEach(BandType.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 92)
                    NumberField(value: clamped($band.freq, 10...22000), digits: 0...1, width: 76)
                    NumberField(value: clamped($band.gain, -18...18), digits: 0...1, width: 66)
                        .disabled(!band.type.hasGain)
                        .opacity(band.type.hasGain ? 1 : 0.35)
                    NumberField(value: clamped($band.q, 0.1...18), digits: 0...2, width: 50)
                    Spacer()
                    Button {
                        let id = band.id
                        if selected == id { selected = nil }
                        eq.bands.removeAll { $0.id == id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this band")
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(selected == band.id ? Color.accentColor.opacity(0.18) : .clear))
                .contentShape(Rectangle())
                .onTapGesture { selected = band.id }
            }
        }
    }

    private func clamped(_ binding: Binding<Float>, _ range: ClosedRange<Float>) -> Binding<Float> {
        Binding(
            get: { binding.wrappedValue },
            set: { binding.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
    }
}

struct EQFilterRow: View {
    let title: String
    @Binding var filter: CutFilter
    let range: ClosedRange<Float>

    var body: some View {
        HStack(spacing: 8) {
            Toggle(title, isOn: $filter.enabled).toggleStyle(.checkbox).frame(width: 96, alignment: .leading)
            NumberField(
                value: Binding(
                    get: { filter.freq },
                    set: { filter.freq = min(max($0, range.lowerBound), range.upperBound) }),
                digits: 0...0, width: 70)
            Text("Hz").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $filter.sections) {
                ForEach(1...4, id: \.self) { Text("\($0 * 12) dB/oct").tag($0) }
            }
            .labelsHidden()
            .frame(width: 110)
            Spacer()
        }
        .opacity(filter.enabled ? 1 : 0.6)
    }
}

/// A numeric text field that commits when you press return or leave it.
struct NumberField: View {
    @Binding var value: Float
    var digits: ClosedRange<Int> = 0...2
    var width: CGFloat = 60

    var body: some View {
        TextField("", value: $value, format: .number.precision(.fractionLength(digits)))
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: width)
    }
}
