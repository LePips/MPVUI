#if os(iOS)
import MPVUI
import SwiftUI

/// Selects an AirPlay destination from the custom controls and prepares media after selection.
@MainActor
struct AppleAirPlayButton {

    private struct Notice {

        let message: String
        let request: MPVExternalPlaybackController.UnencryptedStreamingRequest?
    }

    let model: PlayerModel
}

extension AppleAirPlayButton: View {

    var body: some View {
        let playback = model.player.externalPlayback
        let notice = playback.lastError.map { Notice(message: $0.message, request: playback.unencryptedStreamingRequest) }

        MPVRoutePicker(player: model.player)
            .frame(width: 46, height: 48)
            .disabled(!model.hasMedia)
            .accessibilityLabel("AirPlay")
            .accessibilityIdentifier("airPlayButton")
            .overlay(alignment: .topTrailing) {
                if playback.isPreparing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                        .allowsHitTesting(false)
                }
            }
            .alert("AirPlay", isPresented: Binding(
                get: { playback.lastError != nil },
                set: { presented in
                    // The approval task consumes its request after SwiftUI dismisses the alert.
                    if !presented, playback.unencryptedStreamingRequest == nil {
                        playback.clearLastError()
                    }
                }
            ), presenting: notice) { notice in
                if let request = notice.request {
                    Button("Stream Unencrypted for This Session") {
                        Task { try? await playback.startUnencrypted(for: request) }
                    }
                    Button("Cancel", role: .cancel) {
                        guard playback.unencryptedStreamingRequest == request else { return }

                        playback.clearLastError()
                        model.player.pause()
                    }
                } else {
                    Button("OK") {}
                }
            } message: { notice in
                Text(notice.message)
            }
    }
}

@MainActor
struct AppleAirPlaySurface {

    let model: PlayerModel
}

extension AppleAirPlaySurface: View {

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 20) {
                symbol(size: 64)
                message
            }

            HStack(spacing: 20) {
                symbol(size: 40)
                message
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("airPlaySurface")
    }

    private var message: some View {
        let playback = model.player.externalPlayback

        return VStack(spacing: 8) {
            Text(playback.isPreparing ? "Preparing AirPlay…" : "AirPlay")
                .font(.title2.weight(.semibold))

            Text(playback.isPreparing ? "Preparing media for your selected device." :
                model.player.isPaused ? "Playback is paused." : "Use the controls below to manage playback.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if playback.isPreparing {
                Button("Cancel") { playback.stop() }
                    .buttonStyle(.bordered)
                    .padding(.top, 8)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func symbol(size: CGFloat) -> some View {
        Image(systemName: model.player.externalPlayback.isAudioOnly ? "airplay.audio" : "airplay.video")
            .font(.system(size: size, weight: .light))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}
#endif
