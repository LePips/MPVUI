#!/usr/bin/env python3
"""Build and run an independent Apple consumer with the currently selected native artifact."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from validation import publish_evidence

ROOT = Path(__file__).resolve().parents[2]


def main():
    package = json.loads(subprocess.check_output(["swift", "package", "--package-path", ROOT, "dump-package"], text=True))
    binary = next(target for target in package["targets"] if target["name"] == "Libmpv-GPL")
    with tempfile.TemporaryDirectory(prefix="mpvui-apple-consumer-") as temporary:
        consumer = Path(temporary)
        library = consumer / "mpvui"
        shutil.copytree(ROOT / "Sources", library / "Sources")
        # Test target directories must exist during manifest validation, but no
        # test sources or repository build caches are dependencies of the app.
        for folder in ("Tests", "Tests/Core"):
            destination = library / folder
            destination.mkdir(parents=True, exist_ok=True)
            (destination / "Placeholder.swift").write_text("import Foundation\n")
        manifest = (ROOT / "Package.swift").read_text()
        if binary.get("path"):
            artifact = (ROOT / binary["path"]).resolve()
            shutil.copytree(artifact, library / "Native/Libmpv.xcframework", symlinks=True)
            manifest = re.sub(
                r"// MPVBUILD_BINARY_TARGETS_BEGIN.*?// MPVBUILD_BINARY_TARGETS_END",
                'private let binaryTargets: [Target] = [.binaryTarget(name: "Libmpv-GPL", path: "Native/Libmpv.xcframework")]',
                manifest,
                flags=re.S,
            )
        (library / "Package.swift").write_text(manifest)
        (consumer / "Package.swift").write_text("""// swift-tools-version: 6.3
import PackageDescription
let package = Package(name: "Consumer", platforms: [.macOS(.v15)],
    dependencies: [.package(path: "mpvui")],
    targets: [.executableTarget(name: "Consumer", dependencies: [.product(name: "MPVUI", package: "mpvui")])])
""")
        source = consumer / "Sources/Consumer"
        source.mkdir(parents=True)
        (source / "Consumer.swift").write_text("""import Foundation
import MPVUI
import SwiftUI
@main struct Consumer {
    @MainActor static func checkSessionCallbacks(_ controller: MPVSessionController) {
        let _: (Duration) -> Void = controller.seek(to:)
        let _: (Duration) -> Void = controller.seek(by:)
        let _: (Duration, Duration) async throws -> MPVSeekResult = controller.session.seekAndWait(to:timeout:)
        let _: (MPVSessionCommand, String?) throws -> MPVSessionOperation = controller.session.send
    }

    @MainActor static func main() async {
        let configuration = MPVPlayerConfiguration(
            automaticallyPlays: false,
            initialBufferDuration: .seconds(2),
            isLoopingEnabled: true,
            networkCacheDuration: .seconds(8),
            renderingQuality: .init(isDebandingEnabled: true)
        )
        let player = MPVPlayer(configuration: configuration)
        let music = MPVAudioConfiguration(gaplessPlayback: .enabled, prefetchesNextPlaylistEntry: true, replayGain: .album)
        let queue = MPVAudioQueue(configuration: .init(audio: music), crossfadeDuration: .seconds(4))
        let _: ([URL], Bool?) -> Void = queue.load
        let _: (MPVMediaSource) -> Void = queue.enqueue
        precondition(queue.snapshot.state == .idle && queue.crossfadeDuration == .seconds(4))
        // These method references and command payloads are used by existing Swift clients.
        let _: (Duration) -> Void = player.seek(to:)
        let _: (Duration) -> Void = player.seek(by:)
        let _: (Duration, Duration) async throws -> MPVSeekResult = player.seekAndWait(to:timeout:)
        let _: (Duration, Duration) async throws -> MPVSeekResult = player.seekAndWait(by:timeout:)
        func seekTime(_ command: MPVSessionCommand) -> Duration? {
            switch command {
            case let .seek(to: time), let .seekByOffset(time): time
            default: nil
            }
        }
        precondition(seekTime(.seek(to: .seconds(2))) == .seconds(2))
        precondition(seekTime(.seekByOffset(.seconds(-1))) == .seconds(-1))
        precondition(!player.isPlaybackReady && player.generation == 0)
        var events = player.makeEventStream().makeAsyncIterator()
        if case let .snapshot(snapshot) = await events.next()?.change {
            precondition(snapshot.state == .idle && !snapshot.isPlaybackReady)
        } else { preconditionFailure("Missing initial playback event") }
        var timing = player.makeTimingStream().makeAsyncIterator()
        let initialTiming = await timing.next()
        precondition(initialTiming?.position == .zero)
        let descriptor = MPVExternalTrack(url: URL(filePath: "/tmp/captions.srt"), type: .subtitle,
                                          clientID: "captions", title: "English", language: "en", selection: .unselected)
        precondition(descriptor.clientID == "captions")
        _ = MPVTextSubtitleOverlay(snapshot: TextSubtitleSnapshot(), videoFrame: { $0 },
                                   placementPolicy: .primaryAuthored, automaticPlacement: .container) { Text($0.text) }
        _ = player.mediaInformation.presentationDimensions
        _ = player.subtitleTracks.first?.sourceStreamIndex
        _ = player.subtitleTracks.first?.subtitleCapabilities?.supportsTimelineQueries
        do {
            _ = try await player.seekAndWait(to: .seconds(2))
            preconditionFailure("Unloaded media cannot seek")
        } catch MPVPlayerError.seekUnavailable {
        } catch { preconditionFailure(String(describing: error)) }
        precondition(!player.configuration.automaticallyPlays)
        precondition(player.configuration.isLoopingEnabled)
        precondition(player.configuration.initialBufferDuration == .seconds(2))
        precondition(player.configuration.networkCacheDuration == .seconds(8))
        precondition(player.bufferStatus.bufferedDurationAhead == .zero)
        precondition(player.videoFeatureCapabilities.requestResult(for: [.inlineOverlays]).outcome == .available)
        player.setVolume(25)
        precondition(player.volume == 25)
        precondition(player.state == .idle)
        let error: any Error = MPVPlayerError.clientUnavailable
        precondition((error as? MPVPlayerError)?.message == "mpv is not available.")
        let plan: MPVExternalPlaybackPlan? = player.externalPlayback.preparationPlan
        precondition(plan == nil && !player.externalPlayback.isTranscoding)
        do {
            _ = try await player.externalPlayback.makePreparationPlan()
            preconditionFailure("Unloaded media cannot produce a preparation plan.")
        } catch let failure as MPVPlayerError {
            guard case .externalPlaybackFailed = failure else { preconditionFailure(failure.message) }
        } catch {
            preconditionFailure(String(describing: error))
        }
        print("Independent Apple consumer loaded the shared core and selected native artifact.")
    }
}
""")
        subprocess.run(["swift", "run", "--package-path", consumer, "-c", "release", "Consumer"], check=True)
        products = Path(
            subprocess.check_output(["swift", "build", "--package-path", consumer, "-c", "release", "--show-bin-path"], text=True).strip()
        )
        for target, source in (("MPVUI", "Sources"), ("MPVCore", "Sources/MPVCore")):
            resources = list((products / f"MPVUI_{target}.bundle").rglob("PrivacyInfo.xcprivacy"))
            if len(resources) != 1 or resources[0].read_bytes() != (ROOT / source / "PrivacyInfo.xcprivacy").read_bytes():
                raise RuntimeError(f"Missing or changed privacy manifest in {target}'s resource bundle")
        publish_evidence(
            summary={"independentAppleConsumer": "passed", "nativeSelection": binary, "privacyManifestTargets": ["MPVCore", "MPVUI"]}
        )


if __name__ == "__main__":
    main()
