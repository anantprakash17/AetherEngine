import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// Snug: a native select refused for an empty rendition retries when the first cue lands, if its
/// track is still wanted on the same item.
@MainActor
struct NativeSubtitleSelectRecheckTests {

    @Test("the cue retry proceeds only for the last requested ordinal on the same item")
    func stillWanted() {
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
        let other = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
        #expect(AetherEngine.nativeSubtitleStillWanted(wanted: 1, ordinal: 1, current: item, item: item))
        #expect(!AetherEngine.nativeSubtitleStillWanted(wanted: nil, ordinal: 1, current: item, item: item))
        #expect(!AetherEngine.nativeSubtitleStillWanted(wanted: 0, ordinal: 1, current: item, item: item))
        #expect(!AetherEngine.nativeSubtitleStillWanted(wanted: 1, ordinal: 1, current: other, item: item))
        #expect(!AetherEngine.nativeSubtitleStillWanted(wanted: 1, ordinal: 1, current: nil, item: item))
    }

    @Test("the cue wait resolves when a cue lands and gives up on timeout")
    func awaitCues() async {
        let store = NativeSubtitleCueStore()
        let late = Task.detached {
            try? await Task.sleep(nanoseconds: 100_000_000)
            store.appendCues([SubtitleCue(id: 1, startTime: 0, endTime: 1, body: .text("t"))])
        }
        #expect(await AetherEngine.awaitNativeSubtitleCues(in: store, timeout: 30, interval: 20_000_000))
        await late.value
        #expect(await AetherEngine.awaitNativeSubtitleCues(in: NativeSubtitleCueStore(), timeout: 0.1, interval: 20_000_000) == false)
    }

    @Test("a newer selection, a marker included, cancels a pending empty-rendition retry")
    func newerSelectionCancelsRetry() throws {
        let engine = try AetherEngine()
        let pending = Task<Void, Never> { try? await Task.sleep(nanoseconds: 5_000_000_000) }
        engine.nativeSubtitleCueRetryTask = pending
        engine.setNativeSubtitleSelected(track: 1, markerOnly: true)
        #expect(pending.isCancelled)
        #expect(engine.nativeSubtitleCueRetryTask == nil)
        #expect(engine.nativeSubtitleSelectionIsMarker)
    }

    @Test("the retry's own replay leaves the host's marker as it set it")
    func replayKeepsMarker() throws {
        let engine = try AetherEngine()
        engine.setNativeSubtitleSelected(track: 1, markerOnly: true)
        engine.applyNativeSubtitleSelection(track: 1)
        #expect(engine.nativeSubtitleMarkerOrdinal == 1)
        #expect(engine.nativeSubtitleSelectionIsMarker)
    }
}
