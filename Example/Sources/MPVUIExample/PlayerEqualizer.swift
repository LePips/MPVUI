import Foundation
import SwiftUI
#if os(Android)
import MPVCore
#else
import MPVUI
#endif

@MainActor
struct PlayerEqualizer: View {

    let player: MPVPlayer

    private var curve: MPVAudioEqualizer {
        player.audioEqualizer
    }

    private var status: String {
        switch player.audioEqualizerStatus {
        case .disabled: "Off"
        case .flat: "Flat · Original audio"
        case .pending: "Waiting for audio"
        case .active: "Equalizing decoded audio"
        case .limitedBySampleRate: "Some bands exceed the audio sample rate limit."
        case .unavailable: "Equalization is unavailable for this track or output."
        case .external: "Equalizing before AAC encoding for AirPlay"
        case .externalUnavailable: "This AirPlay item cannot apply the requested changes."
        }
    }

    var body: some View {
        Section("Equalizer") {
            Toggle(isOn: binding(\.isEnabled)) {
                HStack {
                    Text("Enable equalizer")
                    if player.audioEqualizerStatus == .active {
                        PlaybackWaveform(player: player)
                    }
                }
            }
            .accessibilityIdentifier("equalizerEnabled")

            if curve.isEnabled || player.audioEqualizerStatus == .externalUnavailable {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            InspectorDisclosureGroup("Adjust sound") {
                Menu("Presets") {
                    ForEach(MPVAudioEqualizer.Preset.allCases, id: \.rawValue) { preset in
                        Button(name(preset)) {
                            change { $0.apply(preset) }
                        }
                    }
                }
                Toggle("Automatic headroom", isOn: binding(\.automaticHeadroom))
                    .accessibilityIdentifier("equalizerHeadroom")
                gain("Preamp", value: binding(\.preamp))
                ForEach(curve.bands.indices, id: \.equalizerRowID) { index in
                    let band = curve.bands[index]
                    gain(frequency(band.frequency), value: Binding(
                        get: { curve.bands.indices.contains(index) ? curve.bands[index].gain : 0 },
                        set: { value in
                            change {
                                if $0.bands.indices.contains(index) {
                                    $0.bands[index].gain = value
                                }
                            }
                        }
                    ))
                }
                Button("Reset gains") { change { $0.reset() } }
            }
        }
    }

    private func gain(_ title: String, value: Binding<Double>) -> some View {
        let level = String(format: "%+.1f dB", value.wrappedValue)
        let range = curve.gainRange
        return HStack {
            Text(title)
                .frame(minWidth: 74, alignment: .leading)
            #if os(tvOS)
            Button {
                value.wrappedValue = max(range.lowerBound, value.wrappedValue - 0.5)
            } label: {
                Image(systemName: "minus")
            }
            .accessibilityLabel("Decrease \(title)")
            GeometryReader { proxy in
                let fraction = (value.wrappedValue - range.lowerBound) / (range.upperBound - range.lowerBound)
                Capsule()
                    .fill(.secondary.opacity(0.25))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.tint).frame(width: proxy.size.width * fraction)
                    }
            }
            .frame(height: 10)
            Button {
                value.wrappedValue = min(range.upperBound, value.wrappedValue + 0.5)
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("Increase \(title)")
            #else
            Slider(value: value, in: range, step: 0.5)
                .accessibilityLabel(Text(title))
                .accessibilityValue(level)
            #endif
            Text(level)
                .monospaced()
                .frame(minWidth: 74, alignment: .trailing)
        }
    }

    private func name(_ preset: MPVAudioEqualizer.Preset) -> String {
        switch preset {
        case .flat: "Flat"
        case .bassBoost: "Bass boost"
        case .trebleBoost: "Treble boost"
        case .vocal: "Vocal"
        }
    }

    private func frequency(_ hz: Double) -> String {
        hz >= 1000 ? String(format: "%g kHz", hz / 1000) : String(format: "%g Hz", hz)
    }

    private func binding<T>(_ path: WritableKeyPath<MPVAudioEqualizer, T>) -> Binding<T> {
        Binding(get: { curve[keyPath: path] }, set: { value in change { $0[keyPath: path] = value } })
    }

    private func change(_ edit: (inout MPVAudioEqualizer) -> Void) {
        var value = curve
        edit(&value)
        player.setAudioEqualizer(value)
    }
}

private extension Int {

    // Skip flattens Form rows, so band indices must be distinct from chapter IDs.
    var equalizerRowID: String {
        "equalizer-band-\(self)"
    }
}
