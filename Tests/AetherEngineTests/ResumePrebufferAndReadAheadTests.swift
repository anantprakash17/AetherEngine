import Foundation
import Testing
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

@Suite("VOD resume backward prebuffer and source read-ahead cap", .offCooperativePool)
struct ResumePrebufferAndReadAheadTests {

    private final class RestartRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var indices: [Int] = []

        func record(_ index: Int) {
            lock.lock()
            indices.append(index)
            lock.unlock()
        }

        var all: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return indices
        }
    }

    private func makeSegments(_ count: Int) -> [HLSVideoEngine.Segment] {
        (0..<count).map { index in
            HLSVideoEngine.Segment(
                startPts: Int64(index) * 4_000,
                endPts: Int64(index + 1) * 4_000,
                startSeconds: Double(index) * 4.0,
                durationSeconds: 4.0
            )
        }
    }

    private final class AxisHarness {
        let engine: HLSVideoEngine
        private var codecpar: UnsafeMutablePointer<AVCodecParameters>?
        private let cache = SegmentCache(forwardWindow: 20, backwardWindow: 20)

        init(segmentCount: Int = 120) throws {
            engine = HLSVideoEngine(
                url: URL(fileURLWithPath: "/nonexistent/resume-axis.mkv"),
                dvModeAvailable: false,
                resumeBackwardBufferSegments: 3
            )
            codecpar = avcodec_parameters_alloc()
            codecpar!.pointee.codec_id = AV_CODEC_ID_H264
            codecpar!.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            let plan = (0..<segmentCount).map { i in
                HLSVideoEngine.Segment(
                    startPts: Int64(i) * 4_000,
                    endPts: Int64(i + 1) * 4_000,
                    startSeconds: Double(i) * 4.0,
                    durationSeconds: 4.0
                )
            }
            engine.segmentPlan = plan
            engine.cache = cache
            engine.demuxer = Demuxer()
            engine.savedVideoConfig = .init(
                codecpar: UnsafePointer(codecpar!),
                timeBase: AVRational(num: 1, den: 1000),
                codecTagOverride: nil
            )
            engine.provider = VideoSegmentProvider(
                cache: cache,
                segments: plan,
                codecsString: "avc1.42C00A",
                supplementalCodecs: nil,
                resolution: (16, 16),
                videoRange: .sdr,
                frameRate: 24,
                hdcpLevel: nil,
                sourceBitrate: 1_000_000
            )
        }

        deinit {
            engine.stop()
            avcodec_parameters_free(&codecpar)
        }
    }

    // MARK: - Feature 1: Resume backward prebuffer

    @Test("clampedResumeBackwardBuffer clamps to 0...4")
    func clampedResumeBackwardBuffer() {
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(-10) == 0)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(-1) == 0)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(0) == 0)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(1) == 1)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(3) == 3)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(4) == 4)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(5) == 4)
        #expect(HLSVideoEngine.clampedResumeBackwardBuffer(100) == 4)
    }

    @Test("initialResumeProducerIndex backs off up to 4 segments and clamps at 0")
    func initialResumeProducerIndex() {
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 20, backwardSegments: 0) == 20)
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 20, backwardSegments: -2) == 20)
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 20, backwardSegments: 3) == 17)
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 20, backwardSegments: 4) == 16)
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 20, backwardSegments: 9) == 16)
        // Near start of file clamps at 0 instead of going negative.
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 2, backwardSegments: 3) == 0)
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 0, backwardSegments: 4) == 0)
        #expect(HLSVideoEngine.initialResumeProducerIndex(targetIndex: 3, backwardSegments: 3) == 0)
    }

    @Test("initialColdStartLead preserves +2 forward headroom past the resume target")
    func initialColdStartLeadFormula() {
        // Fresh start from 0: historical lead of 2.
        #expect(HLSVideoEngine.initialColdStartLead(producerBaseIndex: 0, resumeTargetIndex: nil) == 2)
        // Mid-file resume with resumeBackwardBufferSegments == 0: historical lead of 2.
        #expect(HLSVideoEngine.initialColdStartLead(producerBaseIndex: 100, resumeTargetIndex: 100) == 2)
        #expect(HLSVideoEngine.initialColdStartLead(producerBaseIndex: 100, resumeTargetIndex: nil) == 2)
        // Mid-file resume backed up by 3 segments (97 -> 100): 2 + 3 = 5 (covers 97...102).
        #expect(HLSVideoEngine.initialColdStartLead(producerBaseIndex: 97, resumeTargetIndex: 100) == 5)
        // Parked adoption advanced producer past target: lead returns to 2.
        #expect(HLSVideoEngine.initialColdStartLead(producerBaseIndex: 109, resumeTargetIndex: 100) == 2)
        // Partial parked adoption left 1 segment of backward lead (99 -> 100): 2 + 1 = 3.
        #expect(HLSVideoEngine.initialColdStartLead(producerBaseIndex: 99, resumeTargetIndex: 100) == 3)
    }

    @Test("HLSVideoEngine clamps resumeBackwardBufferSegments and threads maxSourceReadAheadBytes into all open profiles")
    func hlsVideoEngineStoresClampedResumeBufferAndReadAheadProfiles() {
        let cap = 4 * 1024 * 1024
        let url = URL(string: "https://example.com/movie.mkv")!
        let engine = HLSVideoEngine(
            url: url,
            dvModeAvailable: false,
            maxSourceReadAheadBytes: cap,
            resumeBackwardBufferSegments: 9
        )
        #expect(engine.resumeBackwardBufferSegments == 4)
        #expect(engine.openProfile.avioMaxReadAheadBytes == cap)
        #expect(engine.companionOpenProfile.avioMaxReadAheadBytes == cap)
        #expect(engine.restartReopenProfile.avioMaxReadAheadBytes == cap)

        let defaultEngine = HLSVideoEngine(url: url, dvModeAvailable: false)
        #expect(defaultEngine.resumeBackwardBufferSegments == 0)
        #expect(defaultEngine.openProfile.avioMaxReadAheadBytes == nil)
        #expect(defaultEngine.companionOpenProfile.avioMaxReadAheadBytes == nil)
        #expect(defaultEngine.restartReopenProfile.avioMaxReadAheadBytes == nil)
    }

    @Test("non-zero-origin VOD resume publishes playlistShiftSeconds when AVPlayer lands on targetIndex ahead of baseIndex")
    func nonZeroOriginResumePublishesShiftAtTargetIndex() throws {
        // Case A: producer opens gate at seg 97 (600s origin, 9s backoff -> presented 591s)
        // BEFORE AVPlayer places seg 100.
        do {
            let harness = try AxisHarness()
            let engine = harness.engine
            let prod = try engine.makeProducer(baseIndex: 97, initialResumeTargetIndex: 100)
            engine.producer = prod

            prod.onVideoShiftKnown?(591_000, 97 * 4_000, 600_000)

            #expect(engine.epochAxisByIndex.opening(at: 97)
                    == EpochAxis(presented: 591, carried: 600, isRecut: false))
            #expect(engine.epochAxisByIndex.opening(at: 100)
                    == EpochAxis(presented: 600, carried: 600, isRecut: false))
            #expect(engine.playlistShiftSeconds == 0)

            engine.handleSegmentPlaced(at: 100)
            #expect(engine.playlistShiftSeconds == 600)

            // A subsequent restart at seg 98 overwrites entries >= 98, dropping the adopted 100 mark.
            let restart = try engine.makeProducer(baseIndex: 98)
            engine.producer = restart
            restart.onVideoShiftKnown?(600_000, 98 * 4_000, 600_000)
            #expect(engine.epochAxisByIndex.opening(at: 98)
                    == EpochAxis(presented: 600, carried: 600, isRecut: false))
            #expect(engine.epochAxisByIndex.opening(at: 100) == nil)
        }

        // Case B: AVPlayer places seg 100 BEFORE the producer opens its gate at seg 97.
        do {
            let harness = try AxisHarness()
            let engine = harness.engine
            let prod = try engine.makeProducer(baseIndex: 97, initialResumeTargetIndex: 100)
            engine.producer = prod

            engine.handleSegmentPlaced(at: 100)
            #expect(engine.playlistShiftSeconds == 0)

            prod.onVideoShiftKnown?(591_000, 97 * 4_000, 600_000)
            #expect(engine.playlistShiftSeconds == 600)
        }

        // Case C: resumeBackwardBufferSegments == 0 (initialResumeTargetIndex == nil) keeps
        // exact existing behavior.
        do {
            let harness = try AxisHarness()
            let engine = harness.engine
            let prod = try engine.makeProducer(baseIndex: 100, initialResumeTargetIndex: nil)
            engine.producer = prod

            prod.onVideoShiftKnown?(591_000, 100 * 4_000, 600_000)
            #expect(engine.epochAxisByIndex.opening(at: 100)
                    == EpochAxis(presented: 591, carried: 600, isRecut: false))
            engine.handleSegmentPlaced(at: 100)
            #expect(engine.playlistShiftSeconds == 591)
        }
    }

    @Test("HLSSegmentProducer startup backpressure bypass predicate covers only pre-target segments before first fetch")
    func startupBackpressureBypassPredicate() {
        #expect(HLSSegmentProducer.bypassesStartupBackpressure(
            segmentIndex: 98, initialResumeTargetIndex: 100, consumerTargetIndex: -1))
        #expect(HLSSegmentProducer.bypassesStartupBackpressure(
            segmentIndex: 100, initialResumeTargetIndex: 100, consumerTargetIndex: -1))
        #expect(!HLSSegmentProducer.bypassesStartupBackpressure(
            segmentIndex: 101, initialResumeTargetIndex: 100, consumerTargetIndex: -1))
        #expect(!HLSSegmentProducer.bypassesStartupBackpressure(
            segmentIndex: 98, initialResumeTargetIndex: nil, consumerTargetIndex: -1))
        #expect(!HLSSegmentProducer.bypassesStartupBackpressure(
            segmentIndex: 98, initialResumeTargetIndex: 100, consumerTargetIndex: 50))
    }

    @Test("pre-anchored HLSSegmentProducer marches through targetIndex before any consumer fetch instead of parking at baseIndex + 1",
          .timeLimit(.minutes(1)))
    func preAnchoredProducerProducesThroughResumeTargetWithoutParking() async throws {
        let dem = Demuxer()
        try dem.open(reader: DataIOReader(data: TinyTransportStreamFixture.data), formatHint: "mpegts")
        defer { dem.close() }
        let videoIdx = dem.videoStreamIndex
        let stream = try #require(dem.stream(at: videoIdx))
        let tb = stream.pointee.time_base
        // TinyTransportStreamFixture carries 8 keyframes at 1 s intervals starting at ~1.4 s (90 kHz).
        let startPts = stream.pointee.start_time != Int64.min ? stream.pointee.start_time : 126_000
        let oneSecondPts = Int64(tb.den) / Int64(max(1, tb.num))
        let boundaries = (0...6).map { startPts + Int64($0) * oneSecondPts }

        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        defer { cache.close() }
        #expect(cache.targetIndex == -1)

        let producer = HLSSegmentProducer(
            demuxer: dem,
            videoStreamIndex: videoIdx,
            video: .init(
                codecpar: UnsafePointer(stream.pointee.codecpar),
                timeBase: tb,
                codecTagOverride: "avc1"
            ),
            cache: cache,
            baseIndex: 97,
            initialResumeTargetIndex: 100,
            videoFallbackDurationPts: oneSecondPts / 2,
            desiredFirstVideoTfdtPts: 97 * oneSecondPts,
            segmentBoundaries: boundaries,
            planAnchorVideoPts: startPts,
            bufferAheadSegments: 10
        )
        producer.start()
        defer {
            producer.stop()
            _ = producer.waitForFinish(timeout: 2)
        }

        // With no consumer fetch yet (cache.targetIndex == -1), the producer must cut and store
        // 97, 98, 99, AND 100 (rather than parking at 98 because 98 - 10 = 88 > -1).
        try await waitFor(upTo: .seconds(10)) {
            cache.peek(index: 100) != nil
        }
        #expect(cache.targetIndex == -1)
        #expect(cache.peek(index: 97) != nil)
        #expect(cache.peek(index: 98) != nil)
        #expect(cache.peek(index: 99) != nil)
        #expect(cache.peek(index: 100) != nil)

        // Once AVPlayer declares target 100, normal backpressure releases 101 as well.
        cache.declareTarget(100)
        try await waitFor(upTo: .seconds(10)) {
            cache.peek(index: 101) != nil
        }
    }

    @Test("empty-cache cold start with initialColdStartLead = 2 + 3 rides target, target+1, target+2 without restarting, and restarts at target+3",
          .timeLimit(.minutes(1)))
    func emptyCacheColdStartPreservesForwardHeadroomPastResumeTarget() {
        // Producer is pre-anchored at 97 for resume target 100 -> initialColdStartLead = 5 (97...102).
        for requested in [100, 101, 102] {
            let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
            defer { cache.close() }
            let recorder = RestartRecorder()

            let provider = VideoSegmentProvider(
                cache: cache,
                segments: makeSegments(140),
                codecsString: "hvc1",
                supplementalCodecs: nil,
                resolution: (1920, 1080),
                videoRange: .sdr,
                frameRate: 24.0,
                hdcpLevel: nil,
                sourceBitrate: 8_000_000,
                restartHandler: { idx in recorder.record(idx) },
                restartActivity: { false },
                initialRestartIndex: 97,
                initialColdStartLead: 5,
                repositionWaitSlice: 0.05,
                repositionRideCapSeconds: 1.0,
                forwardBackpressureWaitSeconds: 2.0
            )

            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                for idx in 97...requested {
                    cache.store(index: idx, data: Data(repeating: UInt8(idx & 0xFF), count: 16))
                }
            }

            let served = provider.mediaSegment(at: requested)
            #expect(served != nil)
            #expect(recorder.all.isEmpty,
                    "expected seg \(requested) within initialColdStartLead=5 from base 97 to avoid restart, got \(recorder.all)")
            #expect(cache.peek(index: 97) != nil)
            #expect(cache.peek(index: 98) != nil)
            #expect(cache.peek(index: 99) != nil)
        }

        // target + 3 (103 = base 97 + 6 > lead 5) triggers a restart at 103.
        do {
            let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
            defer { cache.close() }
            let recorder = RestartRecorder()

            let provider = VideoSegmentProvider(
                cache: cache,
                segments: makeSegments(140),
                codecsString: "hvc1",
                supplementalCodecs: nil,
                resolution: (1920, 1080),
                videoRange: .sdr,
                frameRate: 24.0,
                hdcpLevel: nil,
                sourceBitrate: 8_000_000,
                restartHandler: { [weak cache] idx in
                    recorder.record(idx)
                    cache?.store(index: idx, data: Data(repeating: 0xAA, count: 16))
                },
                restartActivity: { false },
                initialRestartIndex: 97,
                initialColdStartLead: 5,
                repositionWaitSlice: 0.05,
                repositionRideCapSeconds: 1.0,
                forwardBackpressureWaitSeconds: 0.2
            )

            let served = provider.mediaSegment(at: 103)
            #expect(served != nil)
            #expect(recorder.all == [103])
        }
    }

    @Test("default initialColdStartLead of 2 preserves existing empty-cache restart threshold",
          .timeLimit(.minutes(1)))
    func defaultColdStartLeadPreservesExistingBehavior() {
        // Case A: lastRestartIndex + 2 rides without restart.
        do {
            let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
            defer { cache.close() }
            let recorder = RestartRecorder()
            let provider = VideoSegmentProvider(
                cache: cache,
                segments: makeSegments(40),
                codecsString: "hvc1",
                supplementalCodecs: nil,
                resolution: (1920, 1080),
                videoRange: .sdr,
                frameRate: 24.0,
                hdcpLevel: nil,
                sourceBitrate: 8_000_000,
                restartHandler: { idx in recorder.record(idx) },
                restartActivity: { false },
                initialRestartIndex: 10,
                repositionWaitSlice: 0.05,
                repositionRideCapSeconds: 1.0,
                forwardBackpressureWaitSeconds: 2.0
            )
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
                cache.store(index: 12, data: Data(repeating: 0x12, count: 16))
            }
            #expect(provider.mediaSegment(at: 12) != nil)
            #expect(recorder.all.isEmpty)
        }

        // Case B: lastRestartIndex + 3 restarts under default lead (2).
        do {
            let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
            defer { cache.close() }
            let recorder = RestartRecorder()
            let provider = VideoSegmentProvider(
                cache: cache,
                segments: makeSegments(40),
                codecsString: "hvc1",
                supplementalCodecs: nil,
                resolution: (1920, 1080),
                videoRange: .sdr,
                frameRate: 24.0,
                hdcpLevel: nil,
                sourceBitrate: 8_000_000,
                restartHandler: { [weak cache] idx in
                    recorder.record(idx)
                    cache?.store(index: idx, data: Data(repeating: 0x13, count: 16))
                },
                restartActivity: { false },
                initialRestartIndex: 10,
                repositionWaitSlice: 0.05,
                repositionRideCapSeconds: 1.0,
                forwardBackpressureWaitSeconds: 0.2
            )
            #expect(provider.mediaSegment(at: 13) != nil)
            #expect(recorder.all == [13])
        }
    }

    // MARK: - Feature 2: Source read-ahead byte cap

    @Test("AVIOReader.resolvedReadAhead preserves defaults for nil and live, and bounds all VOD read-ahead parameters")
    func resolvedReadAheadBounds() {
        let mib = 1024 * 1024

        // Default VOD (nil): byte-identical defaults.
        #expect(
            AVIOReader.resolvedReadAhead(requested: nil, isLive: false)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 16 * mib,
                    winLowWater: 8 * mib,
                    persistentRangeBytes: Int64(32 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // Default live (nil): 64 MiB window, unchanged defaults.
        #expect(
            AVIOReader.resolvedReadAhead(requested: nil, isLive: true)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 64 * mib,
                    winLowWater: 8 * mib,
                    persistentRangeBytes: Int64(32 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // Live ignores requested cap completely.
        #expect(
            AVIOReader.resolvedReadAhead(requested: 2 * mib, isLive: true)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 64 * mib,
                    winLowWater: 8 * mib,
                    persistentRangeBytes: Int64(32 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // 2 MiB VOD cap -> every bound scales down to 2 MiB (detour reanchor 4 MiB).
        #expect(
            AVIOReader.resolvedReadAhead(requested: 2 * mib, isLive: false)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 2 * mib,
                    winLowWater: 1 * mib,
                    persistentRangeBytes: Int64(2 * mib),
                    seekKeepForwardLimit: 2 * mib,
                    detourBlockSize: 2 * mib,
                    detourReanchorBytes: Int64(4 * mib)
                )
        )

        // 4 MiB VOD cap -> 4 / 2 / 4 / 4 / 4 / 8 MiB.
        #expect(
            AVIOReader.resolvedReadAhead(requested: 4 * mib, isLive: false)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 4 * mib,
                    winLowWater: 2 * mib,
                    persistentRangeBytes: Int64(4 * mib),
                    seekKeepForwardLimit: 4 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // 8 MiB VOD cap -> 8 / 4 / 8 / 8 / 4 / 8 MiB.
        #expect(
            AVIOReader.resolvedReadAhead(requested: 8 * mib, isLive: false)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 8 * mib,
                    winLowWater: 4 * mib,
                    persistentRangeBytes: Int64(8 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // 24 MiB VOD cap -> window stays 16 / 8, range capped at 24 MiB.
        #expect(
            AVIOReader.resolvedReadAhead(requested: 24 * mib, isLive: false)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 16 * mib,
                    winLowWater: 8 * mib,
                    persistentRangeBytes: Int64(24 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // 32 MiB VOD cap -> matches default bounds.
        #expect(
            AVIOReader.resolvedReadAhead(requested: 32 * mib, isLive: false)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 16 * mib,
                    winLowWater: 8 * mib,
                    persistentRangeBytes: Int64(32 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )

        // Below 2 MiB clamps up to 2 MiB.
        for small in [-1, 0, 512 * 1024, 1 * mib] {
            #expect(
                AVIOReader.resolvedReadAhead(requested: small, isLive: false)
                    == AVIOReader.ReadAheadBounds(
                        winHighWater: 2 * mib,
                        winLowWater: 1 * mib,
                        persistentRangeBytes: Int64(2 * mib),
                        seekKeepForwardLimit: 2 * mib,
                        detourBlockSize: 2 * mib,
                        detourReanchorBytes: Int64(4 * mib)
                    )
            )
        }

        // Above 32 MiB clamps down to 32 MiB.
        for large in [64 * mib, 256 * mib, Int.max] {
            #expect(
                AVIOReader.resolvedReadAhead(requested: large, isLive: false)
                    == AVIOReader.ReadAheadBounds(
                        winHighWater: 16 * mib,
                        winLowWater: 8 * mib,
                        persistentRangeBytes: Int64(32 * mib),
                        seekKeepForwardLimit: 8 * mib,
                        detourBlockSize: 4 * mib,
                        detourReanchorBytes: Int64(8 * mib)
                    )
            )
        }

        // Explicit tiny windowHighWaterOverride keeps winLowWater <= winHighWater / 2.
        #expect(
            AVIOReader.resolvedReadAhead(requested: nil, isLive: false, windowHighWaterOverride: 4 * mib)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 4 * mib,
                    winLowWater: 2 * mib,
                    persistentRangeBytes: Int64(32 * mib),
                    seekKeepForwardLimit: 8 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )
        #expect(
            AVIOReader.resolvedReadAhead(requested: 4 * mib, isLive: false, windowHighWaterOverride: 8 * mib)
                == AVIOReader.ReadAheadBounds(
                    winHighWater: 4 * mib,
                    winLowWater: 2 * mib,
                    persistentRangeBytes: Int64(4 * mib),
                    seekKeepForwardLimit: 4 * mib,
                    detourBlockSize: 4 * mib,
                    detourReanchorBytes: Int64(8 * mib)
                )
        )
    }

    @Test("AVIOReader bounds streamHighWater for non-live capped readers without affecting live")
    func streamHighWaterBounds() {
        let mib = 1024 * 1024
        let url = URL(string: "http://127.0.0.1:9/stream.bin")!
        let cappedVOD = AVIOReader(url: url, isLive: false, maxReadAheadBytes: 2 * mib)
        #expect(cappedVOD.streamHighWater == 2 * mib)

        let uncappedVOD = AVIOReader(url: url, isLive: false, maxReadAheadBytes: nil)
        #expect(uncappedVOD.streamHighWater == 64 * mib)

        let cappedLive = AVIOReader(url: url, isLive: true, maxReadAheadBytes: 2 * mib)
        #expect(cappedLive.streamHighWater == 64 * mib)
    }

    @Test("AVIOReader under 2 MiB cap keeps sequential refills <= 2 MiB on the wire",
          .timeLimit(.minutes(1)))
    func avioReaderSequentialRefillsStayWithinTwoMiBCap() throws {
        let cap = 2 * 1024 * 1024
        let server = try #require(ThrottledOriginServer(totalSize: 32 * 1024 * 1024, throttleUs: 0, patternedBody: true))
        defer { server.stop() }
        let reader = AVIOReader(
            url: URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!,
            maxReadAheadBytes: cap
        )
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let chunk = 256 * 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buf.deallocate() }
        var total = 0
        while total < 5 * 1024 * 1024 {
            let n = Int(reader.read(into: buf, size: Int32(chunk)))
            #expect(n > 0)
            guard n > 0 else { break }
            total += n
        }

        let dataRanges = server.requestedRanges.filter { ($0.end ?? 0) - $0.start + 1 > 64 * 1024 }
        #expect(dataRanges.count >= 3, "expected multiple sequential refill ranges across 5 MiB, got \(dataRanges)")
        for range in dataRanges {
            let end = try #require(range.end, "expected bounded Range request, got \(range)")
            #expect(end - range.start + 1 <= Int64(cap),
                    "Range \(range.start)-\(end) exceeded \(cap) B cap")
        }
    }

    @Test("AVIOReader under 2 MiB cap reconnects directly on a 5 MiB forward seek instead of draining intermediate ranges",
          .timeLimit(.minutes(1)))
    func avioReaderForwardSeekPastCappedLimitReconnectsDirectly() throws {
        let cap = 2 * 1024 * 1024
        let targetOffset: Int64 = 5 * 1024 * 1024
        let server = try #require(ThrottledOriginServer(totalSize: 32 * 1024 * 1024, throttleUs: 0, patternedBody: true))
        defer { server.stop() }
        let reader = AVIOReader(
            url: URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!,
            maxReadAheadBytes: cap
        )
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { buf.deallocate() }
        #expect(reader.read(into: buf, size: 64 * 1024) > 0)

        #expect(reader.seek(offset: targetOffset, whence: SEEK_SET) == targetOffset)
        #expect(reader.read(into: buf, size: 64 * 1024) > 0)

        let ranges = server.requestedRanges
        // Direct reconnect at targetOffset (allowing optional small rangeCheckBytes overlap).
        let landedAtTarget = ranges.contains { range in
            range.start <= targetOffset && range.start >= targetOffset - 16 * 1024
        }
        #expect(landedAtTarget, "expected direct reconnect at \(targetOffset), got \(ranges)")
        // Must NOT have serially refilled through the gap around 2 MiB...4 MiB.
        let intermediateGapFetches = ranges.filter { $0.start >= Int64(cap) && $0.start < targetOffset - 16 * 1024 }
        #expect(intermediateGapFetches.isEmpty,
                "expected no serial gap refills before \(targetOffset), got \(intermediateGapFetches)")
        for range in ranges {
            if let end = range.end {
                #expect(end - range.start + 1 <= Int64(cap))
            }
        }
    }

    @Test("AVIOReader clamps boundedInitialFetch (e.g. restartReopen's 8 MiB) to maxReadAheadBytes on VOD",
          .timeLimit(.minutes(1)))
    func avioReaderClampsBoundedInitialFetchToMaxReadAheadBytes() throws {
        let cap = 2 * 1024 * 1024
        let server = try #require(ThrottledOriginServer(totalSize: 32 * 1024 * 1024, throttleUs: 0))
        defer { server.stop() }
        let reader = AVIOReader(
            url: URL(string: "http://127.0.0.1:\(server.port)/movie.bin")!,
            boundedInitialFetch: 8 * 1024 * 1024,
            maxReadAheadBytes: cap
        )
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { buf.deallocate() }
        #expect(reader.read(into: buf, size: 64 * 1024) > 0)

        let bounded = try #require(
            server.requestedRanges.first(where: { $0.start == 0 && $0.end != nil }),
            "expected bounded initial Range request at offset 0, got \(server.requestedRanges)"
        )
        #expect(bounded.end! - bounded.start + 1 == Int64(cap),
                "expected boundedInitialFetch=8 MiB clamped to 2 MiB cap, got \(bounded)")
    }

    // MARK: - LoadOptions parking & reload-option integration

    @Test("normalizedForSessionParking resets resumeBackwardBufferSegments and maxSourceReadAheadBytes")
    func normalizedForSessionParkingResetsNewFields() {
        let baseline = LoadOptions()
        var customized = LoadOptions(
            maxSourceReadAheadBytes: 4 * 1024 * 1024,
            resumeBackwardBufferSegments: 3
        )
        #expect(customized != baseline)
        #expect(customized.normalizedForSessionParking == baseline.normalizedForSessionParking)
        #expect(customized.normalizedForSessionParking.resumeBackwardBufferSegments == 0)
        #expect(customized.normalizedForSessionParking.maxSourceReadAheadBytes == nil)

        customized.resumeBackwardBufferSegments = 4
        customized.maxSourceReadAheadBytes = 8 * 1024 * 1024
        #expect(SessionOptionCorrection.refusedFields(from: baseline, to: customized).isEmpty)
    }

    @Test("parked segment adoption cooperates with pre-anchored resume producer index")
    func parkedAdoptionWithPreAnchoredResume() {
        // Case A: parked segments cover both the backward prebuffer and resume target (95...108).
        let fullHit = HLSVideoEngine.resolvedParkedAdoptionStart(
            initialProducerBaseIndex: 97,
            resumeTargetIndex: 100,
            stored: Set(95...108),
            folded: [],
            planCount: 200
        )
        #expect(fullHit.start == 97)
        #expect(fullHit.frontier == 109)

        // Case B: parked segments begin at the resume target (100...108); fall back so they are adopted.
        let targetOnlyHit = HLSVideoEngine.resolvedParkedAdoptionStart(
            initialProducerBaseIndex: 97,
            resumeTargetIndex: 100,
            stored: Set(100...108),
            folded: [],
            planCount: 200
        )
        #expect(targetOnlyHit.start == 100)
        #expect(targetOnlyHit.frontier == 109)

        // Case C: parked segments lie far below (0...50); preserve pre-anchored start at 97.
        let earlierOnly = HLSVideoEngine.resolvedParkedAdoptionStart(
            initialProducerBaseIndex: 97,
            resumeTargetIndex: 100,
            stored: Set(0...50),
            folded: [],
            planCount: 200
        )
        #expect(earlierOnly.start == 97)
        #expect(earlierOnly.frontier == 97)
    }
}
