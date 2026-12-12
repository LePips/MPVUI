import AVFoundation
import AVKit
import SwiftUI

struct TestRoutePicker: View {

    private struct PickerButton: UIViewRepresentable {

        let video: Bool

        func makeUIView(context: Context) -> AVRoutePickerView {
            let picker = AVRoutePickerView()
            picker.prioritizesVideoDevices = video
            picker.accessibilityIdentifier = "chooseOutput"
            return picker
        }

        func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
    }

    private let video = ProcessInfo.processInfo.environment["MPVUI_RUN_AIRPLAY_VIDEO_TESTS"] == "1"

    @State
    private var route = ""
    @State
    private var isAirPlay = false

    var body: some View {
        VStack {
            PickerButton(video: video).frame(width: 88, height: 88)
            Text(route)
                .accessibilityIdentifier("currentOutput")
                .accessibilityValue(isAirPlay ? "airplay" : "other")
        }
        .task {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: video ? .moviePlayback : .default, policy: video ? .longFormVideo : .longFormAudio)
                try session.setActive(true)
                refresh()
                for await _ in NotificationCenter.default.notifications(named: AVAudioSession.routeChangeNotification) {
                    refresh()
                }
            } catch {
                route = error.localizedDescription
            }
        }
    }

    private func refresh() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        route = outputs.map(\.portName).joined(separator: ", ")
        isAirPlay = outputs.contains { $0.portType == .airPlay }
    }
}
