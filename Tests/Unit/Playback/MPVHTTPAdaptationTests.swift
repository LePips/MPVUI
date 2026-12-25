import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit))
struct MPVHTTPAdaptationTests {

    private struct Playback {

        var policy = MPVHTTPAdaptation(.adaptive(maximum: 8))
        var reading = MPVHTTPTransferMeter.Reading()
        var now = ContinuousClock.now
        var position = Duration.zero

        init() {
            policy.reset(.networkChanged, networkLimit: 8)
            sample(0, ahead: 4, elapsed: 0)
        }

        mutating func sample(
            _ download: Int,
            ahead: Double,
            rate: Double = 1,
            mediaRate: Double = 500_000,
            elapsed: Int = 2,
            advancing: Bool = true,
            active: Bool = true,
            idle: Bool = false,
            waiting: Bool = false,
            initial: Bool = false
        ) {
            let interval = Duration.seconds(elapsed)
            now += interval
            reading.active += interval
            reading.bytes += Int64(elapsed * download)
            if advancing {
                position += interval * rate
            }
            let buffer = MPVBufferStatus(
                waitReasons: waiting ? .cache : [],
                bufferedDurationAhead: .seconds(ahead),
                bytesAhead: Int64(mediaRate * ahead)
            )
            policy.update(
                .init(
                    buffer: buffer,
                    position: position,
                    duration: .seconds(10),
                    rate: rate,
                    isActive: active,
                    isIdle: idle,
                    isFillingInitialBuffer: initial
                ),
                reading: reading,
                byteCount: 5_000_000,
                at: now
            )
        }
    }

    @Test
    func `initial pressure counts toward the first trial without delaying the startup range`() {
        var playback = Playback()
        playback.policy.resetSamples()
        for _ in 0 ..< 3 {
            playback.sample(200_000, ahead: 0.5, elapsed: 1, advancing: false, active: false, waiting: true, initial: true)
            #expect(playback.policy.status.requestLimit == 1)
        }
        playback.sample(200_000, ahead: 1, elapsed: 0, advancing: false)
        #expect(playback.policy.status.requestLimit == 2)
        #expect(playback.policy.status.downloadBytesPerSecond == 200_000)
    }

    @Test
    func `growth requires evidence at each step and respects both caps`() {
        var playback = Playback()
        playback.sample(100_000, ahead: 3.5, elapsed: 1)
        #expect(playback.policy.status.requestLimit == 1)
        playback.sample(100_000, ahead: 3, elapsed: 1)
        #expect(playback.policy.status.requestLimit == 2)
        playback.sample(180_000, ahead: 2)
        #expect(playback.policy.status.requestLimit == 4)
        playback.sample(360_000, ahead: 1)
        #expect(playback.policy.status.requestLimit == 8)
        playback.sample(700_000, ahead: 3)
        #expect(playback.policy.status.downloadBytesPerSecond == 700_000)
        playback.policy.reset(.networkChanged, networkLimit: 3)
        #expect(playback.policy.status.requestLimit == 1)
        #expect(playback.policy.status.downloadBytesPerSecond == 0)
        playback.sample(100_000, ahead: 4)
        playback.sample(100_000, ahead: 3)
        playback.sample(180_000, ahead: 2)
        #expect(playback.policy.status.requestLimit == 3)
        #expect(MPVHTTPConcurrency.fixed(99).maximum == 8)
        #expect(MPVHTTPConcurrency.adaptive(maximum: 0).maximum == 1)
    }

    @Test
    func `speed and recent packet density set demand`() {
        var playback = Playback()
        playback.sample(700_000, ahead: 3)
        #expect(playback.policy.status.requestLimit == 1)
        playback.sample(700_000, ahead: 2, rate: 2, mediaRate: 1_000_000)
        #expect(playback.policy.status.consumptionBytesPerSecond == 1_300_000)
        #expect(playback.policy.status.requestLimit == 2)
    }

    @Test
    func `short dips holds stopped clocks and idle caches cannot start trials`() {
        var playback = Playback()
        playback.sample(50000, ahead: 3, elapsed: 1)
        playback.sample(1_200_000, ahead: 4, elapsed: 1)
        playback.sample(100_000, ahead: 3, advancing: false)
        playback.sample(100_000, ahead: 2, active: false, waiting: true)
        playback.sample(100_000, ahead: 1, idle: true)
        playback.sample(100_000, ahead: 0.5)
        #expect(playback.policy.status.requestLimit == 1)
        playback.sample(100_000, ahead: 0, advancing: false, waiting: true)
        #expect(playback.policy.status.requestLimit == 2)
    }

    @Test
    func `ineffective trials and server backpressure impose separate cooldowns`() {
        var playback = Playback()
        playback.sample(200_000, ahead: 3)
        playback.sample(220_000, ahead: 2)
        #expect(playback.policy.status.reason == .noImprovement)
        playback.sample(200_000, ahead: 1, elapsed: 29)
        #expect(playback.policy.status.requestLimit == 1)
        playback.sample(200_000, ahead: 0.5)
        #expect(playback.policy.status.requestLimit == 2)
        playback.policy.reset(.backpressure, at: playback.now)
        playback.sample(200_000, ahead: 3)
        playback.sample(200_000, ahead: 2)
        #expect(playback.policy.status.requestLimit == 1)
        playback.sample(200_000, ahead: 1, elapsed: 6)
        #expect(playback.policy.status.requestLimit == 2)
    }

    @Test
    func `recovered playback cautiously reduces parallelism`() {
        var playback = Playback()
        playback.sample(200_000, ahead: 3)
        playback.sample(390_000, ahead: 2)
        playback.sample(900_000, ahead: 6)
        playback.sample(900_000, ahead: 9, elapsed: 19)
        #expect(playback.policy.status.requestLimit == 4)
        playback.sample(0, ahead: 10, idle: true)
        #expect(playback.policy.status.reason == .stable)
        #expect(playback.policy.status.requestLimit == 2)
        playback.sample(900_000, ahead: 10)
        playback.sample(900_000, ahead: 10, elapsed: 20)
        #expect(playback.policy.status.requestLimit == 1)
    }

    @Test
    func `redirects compare effective ports when deciding whether to keep request headers`() throws {
        for (scheme, port) in [("http", 80), ("https", 443)] {
            let origin = try #require(URL(string: "\(scheme)://media.example/start"))
            let explicit = try #require(URL(string: "\(scheme)://MEDIA.example:\(port)/next"))
            let differentPort = try #require(URL(string: "\(scheme)://media.example:8080/next"))
            let differentHost = try #require(URL(string: "\(scheme)://other.example/next"))
            #expect(HTTPRangeFile.sameOrigin(origin, explicit))
            #expect(HTTPRangeFile.sameOrigin(explicit, origin))
            #expect(!HTTPRangeFile.sameOrigin(origin, differentPort))
            #expect(!HTTPRangeFile.sameOrigin(origin, differentHost))
        }
        let http = try #require(URL(string: "http://media.example:443/start"))
        let https = try #require(URL(string: "https://media.example/next"))
        #expect(!HTTPRangeFile.sameOrigin(http, https))
    }

    @Test
    func `retry delays accept seconds and HTTP dates and reject unsafe values`() {
        #expect(HTTPRetryAfter.delay("5") == 5)
        #expect(HTTPRetryAfter.delay("Thu, 01 Jan 1970 00:00:07 GMT", now: Date(timeIntervalSince1970: 2)) == 5)
        for value in ["-1", "1.5", "bad date", "3600", "18446744073709551616"] {
            #expect(HTTPRetryAfter.delay(value) == nil)
        }
    }
}
