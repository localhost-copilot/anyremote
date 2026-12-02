import AnyRemoteWire
import SwiftUI

/// How much video a paired Mac may send: as much as the network carries, or
/// up to a cap the user picks, and how many frames a second. The host still
/// lowers the rate on loss either way. A section of `MacControlsView`.
struct VideoQualitySection: View {
    let target: HostTarget
    let model: ViewerModel
    @State private var automatic = true
    @State private var megabits: Double = 40
    @State private var frameRate = FrameRate.standard

    /// The host's floor (`HostSession.minimumBitRate`) to its full-desktop ceiling.
    static let range: ClosedRange<Double> = 6...120

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Quality").fixedSize()
                    Picker("Video Quality", selection: $automatic) {
                        Text("Automatic").tag(true)
                        Text("Limited").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                if !automatic {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        HStack(spacing: 8) {
                            // No `step`: on macOS it draws a tick for every value.
                            Slider(value: $megabits, in: Self.range) {
                                Text("Maximum")
                            } onEditingChanged: { editing in
                                if !editing { save() }
                            }
                            .labelsHidden()
                            Text("\(megabitsShown) Mbps")
                                .monospacedDigit()
                                .frame(width: 64, alignment: .trailing)
                        }
                    }
                }
                GridRow {
                    Text("Frame Rate").fixedSize()
                    Picker("Frame Rate", selection: $frameRate) {
                        ForEach(FrameRate.manualChoices, id: \.self) { rate in
                            Text("\(rate) Hz").tag(rate)
                        }
                    }
                    // A pop-up: four segments made the panel too wide to fit beside a window at the screen's edge.
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            // Automatic and 60 Hz need no words; a cap or a faster rate has a cost to explain.
            if !automatic { Text(hint).explanation() }
            if let frameRateHint { Text(frameRateHint).explanation() }
        }
        .onAppear(perform: load)
        // Also changed from the Remote menu while shown.
        .onChange(of: model.saved) { load() }
        .onChange(of: automatic) { save() }
        .onChange(of: frameRate) { model.setFrameRate(target, frameRate) }
        // Keyboard changes don't end an edit; keep them too.
        .onDisappear(perform: save)
    }

    private func load() {
        let bitRate = model.maximumBitRate(target)
        automatic = bitRate == nil
        if let bitRate { megabits = min(max(Double(bitRate) / 1_000_000, Self.range.lowerBound), Self.range.upperBound) }
        frameRate = model.frameRate(target) ?? FrameRate.standard
    }

    private var megabitsShown: Int { Int(megabits.rounded()) }

    private var hint: String {
        let use = switch megabits {
        case ..<15: String(localized: "Suits slow Wi-Fi and connections over the internet; small text blurs while things move.")
        case ..<40: String(localized: "Suits most Wi-Fi networks.")
        default: String(localized: "Suits wired and fast Wi-Fi networks.")
        }
        return String(localized: "\(use) Each window and the full desktop use up to this much.")
    }

    /// What a rate above 60 needs, and what this Mac's screens can show.
    private var frameRateHint: String? {
        let fastest = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        if frameRate > fastest {
            return String(localized: "This Mac's screens show at most \(fastest) frames a second, so the extra frames would be wasted.")
        }
        if frameRate > FrameRate.standard {
            return String(localized: "Smoother motion, at the cost of more work for the other Mac and more network. Large windows may not reach it.")
        }
        return nil
    }

    private func save() {
        let bitRate = automatic ? nil : megabitsShown * 1_000_000
        // Unchanged: leave a cap set elsewhere meanwhile alone.
        guard bitRate != model.maximumBitRate(target) else { return }
        model.setMaximumBitRate(target, bitRate)
    }
}

extension Text {
    func explanation() -> some View {
        font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
