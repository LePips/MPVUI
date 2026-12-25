import AVFoundation
import CoreGraphics
@testable import MPVUI
import QuartzCore
import Testing

@Suite(.tags(.unit))
@MainActor
struct MPVNativeSubtitleLayerGeometryTests {

    @Test
    func `only nested bounds animations start tracking and reach the attached layers`() throws {
        let host = MPVMetalLayer()
        var starts = 0
        host.geometryAnimationDidStart = { starts += 1 }
        let opacity = CABasicAnimation(keyPath: "opacity")
        let nested = CAAnimationGroup()
        nested.animations = [opacity, CABasicAnimation(keyPath: "bounds.size.width")]
        nested.duration = 0.5
        let group = CAAnimationGroup()
        group.animations = [opacity, nested]
        group.duration = 1

        // Metal tracks geometry even without native child layers.
        host.add(group, forKey: "resize")
        #expect(host.hasGeometryAnimation && starts == 1)
        host.removeAnimation(forKey: "resize")
        #expect(!host.hasGeometryAnimation)

        let video = CALayer()
        host.addSublayer(video)
        host.videoSublayer = video
        let fade = CAAnimationGroup()
        fade.animations = [opacity]
        fade.duration = 1
        host.add(fade, forKey: "fade")
        #expect(!host.hasGeometryAnimation && starts == 1)
        #expect(video.animation(forKey: "fade") == nil)

        host.add(group, forKey: "resize")
        #expect(host.hasGeometryAnimation && starts == 2)
        let forwarded = try #require(video.animation(forKey: "resize") as? CAAnimationGroup)
        let child = try #require(forwarded.animations?.first as? CAAnimationGroup)
        #expect(forwarded.animations?.count == 1 && child.animations?.count == 1)
        #expect((child.animations?.first as? CAPropertyAnimation)?.keyPath == "bounds.size.width")
        #expect(child.duration == 0.5 && forwarded.duration == 1)
        #expect(group.animations?.count == 2 && nested.animations?.count == 2)
        host.removeAnimation(forKey: "resize")
        #expect(!host.hasGeometryAnimation && video.animation(forKey: "resize") == nil)
    }

    @Test
    func `video and subtitle layers share layout and explicit resize animations`() {
        let host = MPVMetalLayer()
        let video = AVSampleBufferDisplayLayer()
        let subtitles = AVSampleBufferDisplayLayer()
        host.addSublayer(video)
        host.addSublayer(subtitles)
        host.videoSublayer = video
        host.osdSublayer = subtitles
        host.bounds = CGRect(x: 4, y: 6, width: 640, height: 360)
        #expect(video.bounds == host.bounds)
        #expect(subtitles.bounds == video.bounds)
        #expect(subtitles.position == video.position)
        #expect(subtitles.anchorPoint == video.anchorPoint)

        let animation = CABasicAnimation(keyPath: "bounds.size")
        animation.fromValue = CGSize(width: 320, height: 180)
        animation.toValue = CGSize(width: 640, height: 360)
        animation.duration = 0.4
        host.add(animation, forKey: "resize")
        #expect(video.animation(forKey: "resize")?.duration == 0.4)
        #expect(subtitles.animation(forKey: "resize")?.duration == 0.4)
        host.removeAnimation(forKey: "resize")
        #expect(video.animation(forKey: "resize") == nil)
        #expect(subtitles.animation(forKey: "resize") == nil)

        // A superseded host must not alter a layer now attached elsewhere.
        let successor = MPVMetalLayer()
        successor.addSublayer(subtitles)
        successor.osdSublayer = subtitles
        successor.bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        host.bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(subtitles.bounds == successor.bounds)
    }
}
