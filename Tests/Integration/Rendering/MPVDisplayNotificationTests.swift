import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Suite(.tags(.integration, .hdr), .serialized)
@MainActor
struct MPVDisplayNotificationTests {

    @Test
    func `headroom polling stops with the item and resumes on replay`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hdrPolicy: .always,
            isLoopingEnabled: true,
            videoOutput: .metal
        ))
        defer { fixture.close() }
        let surface = fixture.surface
        let player = fixture.player
        try await fixture.loadPaused()

        let pausedPolls = surface.headroomPollCount
        try await eventually("paused HDR surface polls for brightness changes") { surface.headroomPollCount > pausedPolls }

        player.stop()
        let stopped = await player.lifecycleDiagnostics()
        try #require(stopped.handlesCreated == 1 && stopped.handlesDestroyed == 1)
        surface.activateRenderingSurface()
        let stoppedPolls = surface.headroomPollCount
        // Leave the surface attached for three timer intervals.
        try await Task.sleep(for: .milliseconds(750))
        #expect(surface.headroomPollCount == stoppedPolls)
        #expect(player.state == .stopped)

        player.play()
        try await eventually("replayed HDR surface polls again") {
            player.state == .playing && surface.headroomPollCount > stoppedPolls
        }
        if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
            surface.edrHeadroomOverrideForTesting = (3, 4)
            try await eventually("replayed surface adopts the new headroom") { surface.metalLayer.contentsHeadroom == 3 }
        }
        #expect(player.lastError == nil)
    }

    @Test
    func `display notifications coalesce into one live color update`() async throws {
        let center = NotificationCenter()

        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hdrPolicy: .always,
            videoOutput: .metal
        ), notificationCenter: center)
        defer { fixture.close() }
        fixture.surface.edrHeadroomOverrideForTesting = (2, 2)
        fixture.surface.updateRenderingConfiguration()
        try await fixture.loadPaused()

        let before = await fixture.player.lifecycleDiagnostics()

        fixture.surface.edrHeadroomOverrideForTesting = (4, 4)
        #if os(macOS)
        let names = [NSApplication.didChangeScreenParametersNotification, NSScreen.colorSpaceDidChangeNotification]
        #else
        let names = [UIScreen.modeDidChangeNotification, UIScreen.referenceDisplayModeStatusDidChangeNotification]
        #endif
        for name in names {
            center.post(name: name, object: nil)
        }

        try await eventually("display change refreshes the native color target") {
            await fixture.player.lifecycleDiagnostics().liveColorUpdates > before.liveColorUpdates
        }

        let after = await fixture.player.lifecycleDiagnostics()

        #expect(after.liveColorUpdates == before.liveColorUpdates + 1)
        #expect(after.handlesCreated == before.handlesCreated)
        #expect(after.loadCommands == before.loadCommands)
        #expect(fixture.player.lastError == nil)
    }

    @Test
    func `brightness changes update SDR status without a color update`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hdrPolicy: .disabled,
            videoOutput: .metal
        ))
        defer { fixture.close() }
        let player = fixture.player
        fixture.surface.edrHeadroomOverrideForTesting = (1, 4)
        fixture.surface.updateRenderingConfiguration()
        try await fixture.loadPaused()

        let before = await player.lifecycleDiagnostics()

        fixture.surface.edrHeadroomOverrideForTesting = (2, 4)
        fixture.surface.updateRenderingConfiguration()

        try await eventually("SDR status reports the new headroom") {
            player.mediaInformation.hdr.displayCapabilities.currentEDRHeadroom == 2
        }

        let after = await player.lifecycleDiagnostics()

        #expect(after.liveColorUpdates == before.liveColorUpdates)
        #expect(after.surfaceResizeCommands == before.surfaceResizeCommands)
        #expect(player.lastError == nil)
    }

    @Test
    func `HDR brightness changes update the renderer without resizing it`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hdrPolicy: .always,
            videoOutput: .metal
        ))
        defer { fixture.close() }
        fixture.surface.edrHeadroomOverrideForTesting = (2, 4)
        fixture.surface.updateRenderingConfiguration()
        try await fixture.loadPaused()

        let before = await fixture.player.lifecycleDiagnostics()

        fixture.surface.edrHeadroomOverrideForTesting = (3, 4)
        fixture.surface.updateRenderingConfiguration()

        let after = await fixture.player.lifecycleDiagnostics()

        #expect(after.liveColorUpdates == before.liveColorUpdates + 1)
        #expect(after.surfaceResizeCommands == before.surfaceResizeCommands)

        if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
            #expect(fixture.surface.metalLayer.contentsHeadroom == 3)
        }

        try await eventually("HDR status reports the new headroom") {
            fixture.player.mediaInformation.hdr.displayCapabilities.currentEDRHeadroom == 3
        }
        #expect(fixture.player.lastError == nil)
    }

    #if os(macOS)
    @Test(arguments: [true, false])
    func `fullscreen notifications commit only the owning windows final geometry`(entering: Bool) async throws {
        let center = NotificationCenter()

        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: .metal
        ), notificationCenter: center)
        defer { fixture.close() }
        try await fixture.loadPaused()

        let start = entering ? NSWindow.willEnterFullScreenNotification : NSWindow.willExitFullScreenNotification
        let end = entering ? NSWindow.didEnterFullScreenNotification : NSWindow.didExitFullScreenNotification
        center.post(name: start, object: fixture.window)
        fixture.surface.setFrameSize(CGSize(width: 500, height: 280))
        fixture.surface.layoutSubtreeIfNeeded()

        #expect(fixture.surface.resizeDiagnosticSnapshot.geometryChangeKind == .animatedTransition)
        #expect(fixture.surface.resizeDiagnosticSnapshot.hasAnimatedFallback)
        center.post(name: end, object: NSObject())

        #expect(fixture.surface.resizeDiagnosticSnapshot.hasAnimatedFallback)
        center.post(name: end, object: fixture.window)

        try await eventually("fullscreen completion commits exact drawable geometry") {
            let snapshot = fixture.surface.resizeDiagnosticSnapshot

            return !snapshot.hasAnimatedFallback && snapshot.inFlight == nil
                && snapshot.committedDrawableSize == fixture.surface.metalLayer.drawableSize
        }

        center.post(name: NSWindow.didChangeScreenNotification, object: fixture.window)

        #expect(fixture.surface.isActiveRenderingSurface)
        #expect(fixture.player.lastError == nil)
    }
    #endif
}
