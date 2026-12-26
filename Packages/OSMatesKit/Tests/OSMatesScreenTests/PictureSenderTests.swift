import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesScreenWire
import OSMatesTesting
import OSMatesVideo
import Synchronization
import Testing

@testable import OSMatesScreen

// Which pictures become frames, when, and what they cost a picture that stays.
@Suite(.timeLimit(.minutes(1))) struct PictureSenderTests {
    private final class Viewer: Sendable {
        let outputs = Mutex<[PictureSender.Output]>([])
        let answers = Mutex(true)
        // The path takes so many bits a second, one frame after the other.
        let path = Mutex((rate: Double.infinity, isFree: 0.0))

        func arrival(of frame: VideoFrame) -> Double {
            path.withLock { path in
                path.isFree = max(path.isFree, ScreenClock.seconds) + Double(frame.data.count) * 8 / path.rate
                return path.isFree
            }
        }

        var frames: [(frame: VideoFrame, size: ViewPixels)] {
            outputs.withLock {
                $0.compactMap { if case .frame(let frame, let size) = $0 { (frame, size) } else { nil } }
            }
        }
        var configurations: [VideoConfiguration] {
            outputs.withLock { $0.compactMap { if case .configuration(let made) = $0 { made } else { nil } } }
        }
        var reasons: [NoPicture?] {
            outputs.withLock { $0.compactMap { if case .picture(let reason) = $0 { reason } else { nil } } }
        }
        var isBroken: Bool { outputs.withLock { $0.contains { if case .broken = $0 { true } else { false } } } }
    }

    private let picture = TestPicture(.pages, width: 640, height: 400)
    private let source = DrawnSource()
    private let encoders = FakeEncoders()
    private let viewer = Viewer()

    private func sender(_ timing: PictureSender.Timing = PictureSender.Timing()) -> PictureSender {
        let viewer = viewer
        let (path, sent) = AsyncStream<(sequence: UInt32, arrival: Double)>.makeStream()
        let sender = PictureSender(
            display: 0, started: ScreenClock.seconds, canvas: source.canvas, timing: timing, encoder: encoders.make
        ) { outputs in
            viewer.outputs.withLock { $0 += outputs }
            guard viewer.answers.withLock({ $0 }) else { return }
            for case .frame(let frame, _) in outputs {
                sent.yield((frame.sequence, viewer.arrival(of: frame)))
            }
        }
        // One task answers all, as a task for each frame lets two answers swap on a busy Mac, which breaks the view.
        Task {
            for await (sequence, arrival) in path {
                try? await Task.sleep(for: .seconds(max(0, arrival - ScreenClock.seconds)))
                sender.tell(.done(display: 0, sequence: sequence, held: 0, at: ScreenClock.seconds))
            }
        }
        return sender
    }

    private func view(
        _ width: UInt16 = 640, _ height: UInt16 = 400, codecs: VideoCodecs = [.h264, .hevc], rate: UInt8 = 60
    ) -> PictureSender.Event {
        .view(
            ViewRequest(
                codecs: codecs, frameRate: rate, wantsSound: false,
                displays: [.init(id: 0, width: width, height: height)]))
    }

    private func show(_ number: Int, to sender: PictureSender, _ picture: TestPicture? = nil) async throws {
        let picture = picture ?? self.picture
        source.canvas.draw(try #require(picture.draw(number)))
        await sender.canvasChanged(DrawnSource.change(ViewPixels(width: picture.width, height: picture.height)))
    }

    @Test func nothingIsMadeUntilTheViewerSaysWhatItShows() async throws {
        let sender = sender()
        try await show(1, to: sender)
        try await Task.sleep(for: .milliseconds(100))
        #expect(encoders.asked.isEmpty && viewer.outputs.withLock { $0.isEmpty })

        sender.tell(view())
        try await eventually { !viewer.frames.isEmpty }
        let (configuration, first) = (try #require(viewer.configurations.first), viewer.frames[0].frame)
        #expect(configuration.codec == "avc1.640028" && configuration.width == 640 && configuration.height == 400)
        #expect(first.isKey && first.sequence == 1 && first.configuration == configuration.configuration)
        #expect(encoders.frames[0].number == 1 && viewer.reasons == [nil])
        await sender.end()
        #expect(encoders.ended == 1)
    }

    // It gets sharper in a few frames, and then no change of the canvas that shows nothing new makes one.
    @Test func aPictureThatStaysIsSharpenedAndThenCostsNothing() async throws {
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { encoders.frames.last?.quantizer == Quantizer.sharp }
        try await Task.sleep(for: .milliseconds(200))
        let made = encoders.frames.count
        #expect(zip(encoders.frames, encoders.frames.dropFirst()).allSatisfy { $0.quantizer > $1.quantizer })
        for _ in 0..<10 {
            try await show(1, to: sender)
            await sender.tick()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(encoders.frames.count == made && encoders.asked.count == 1)
        await sender.end()
    }

    @Test func aViewerGetsNoMorePicturesThanItAskedFor() async throws {
        let sender = sender()
        sender.tell(view(rate: 20))
        let start = ContinuousClock.now
        for number in 1...100 {
            try await show(number, to: sender)
            try await Task.sleep(for: .milliseconds(10))
        }
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        let made = encoders.frames.count
        #expect(Double(made) <= seconds * 20 / 0.9 + 2, "\(made) in \(seconds) s")
        await sender.end()
    }

    // The path takes about 16 pictures a second, and a few more until its rate is known; each is the newest, in order.
    @Test func aSlowViewerGetsFewerPictures() async throws {
        encoders.weigh { _ in 40_000 }
        viewer.path.withLock { $0.rate = 5e6 }
        let sender = sender()
        sender.tell(view())
        let start = ContinuousClock.now
        for number in 1...90 {
            try await show(number, to: sender)
            try await Task.sleep(for: .milliseconds(16))
        }
        try await eventually { encoders.frames.last?.number == 90 }
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        let numbers = encoders.frames.compactMap(\.number)
        #expect(numbers == numbers.sorted(), "\(numbers)")
        #expect(Double(Set(numbers).count) <= seconds * 5e6 / (40_000 * 8) + 12, "\(numbers) in \(seconds) s")
        #expect(viewer.frames.map(\.frame.sequence) == Array(1...UInt32(viewer.frames.count)))
        #expect(!viewer.isBroken)
        await sender.end()
    }

    @Test func aViewerThatAnswersNothingGetsAFewFrames() async throws {
        encoders.weigh { _ in 1000 }
        viewer.answers.withLock { $0 = false }
        let sender = sender()
        sender.tell(view())
        for number in 1...60 {
            try await show(number, to: sender)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewer.frames.count <= Pacer.Limits().maximumInFlight)
        await sender.end()
    }

    @Test(arguments: [2, 7] as [UInt32]) func anAnswerOutOfOrderBreaksTheView(_ sequence: UInt32) async throws {
        viewer.answers.withLock { $0 = false }
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { !viewer.frames.isEmpty }
        sender.tell(.done(display: 0, sequence: sequence, held: 0, at: ScreenClock.seconds))
        try await eventually { viewer.isBroken }
        await sender.end()
    }

    // Each key frame is many times a usual one, and a viewer may ask for them as fast as it can write.
    @Test func keyFramesAreLimited() async throws {
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { encoders.frames.count > 1 }
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(900) {
            for _ in 0..<100 { sender.tell(.keyFrame) }
            try await Task.sleep(for: .milliseconds(5))
        }
        let keys = encoders.frames.count(where: \.isKey)
        #expect((3...6).contains(keys), "\(keys)")
        await sender.end()
    }

    @Test func aSizeThatKeepsChangingMakesFewEncoders() async throws {
        let sender = sender()
        try await show(1, to: sender)
        let start = ContinuousClock.now
        var width: UInt16 = 300
        while ContinuousClock.now - start < .milliseconds(900) {
            width = width == 300 ? 600 : 300
            sender.tell(view(width, 400))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect((2...7).contains(encoders.asked.count), "\(encoders.asked.count)")
        sender.tell(view(500, 400))
        try await eventually { viewer.configurations.last?.width == 500 }
        #expect(encoders.ended >= encoders.asked.count - 1)
        await sender.end()
        #expect(encoders.ended == encoders.asked.count)
    }

    @Test func aFrameFarTooHeavyIsMadeAgainOnce() async throws {
        encoders.weigh { $0.number == 2 && !$0.isKey ? 900_000 : 2000 }
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { encoders.frames.last?.quantizer == Quantizer.sharp }
        try await Task.sleep(for: .milliseconds(100))
        try await show(2, to: sender)
        try await eventually { encoders.frames.count { $0.number == 2 } >= 2 }
        let second = encoders.frames.filter { $0.number == 2 }
        #expect(!second[0].isKey && second[1].isKey && second[1].quantizer >= Quantizer.coarse)
        try await eventually { viewer.frames.count(where: \.frame.isKey) == 2 }
        // A sharper one of the same picture may follow, and that one is heavy here too.
        let last = try #require(viewer.frames.lastIndex { $0.frame.isKey })
        #expect(viewer.frames[...last].allSatisfy { $0.frame.data.count == 2000 })
        await sender.end()
    }

    @Test func aFrameTheEncoderDropsComesAgain() async throws {
        encoders.drop(2)
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { !viewer.frames.isEmpty }
        #expect(viewer.frames[0].frame.isKey && viewer.configurations.count == 1)
        await sender.end()
    }

    // As VideoToolbox when the Mac's encoder hangs.
    @Test func anEncoderThatNeverAnswersIsReplaced() async throws {
        encoders.hush(1)
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { encoders.frames.count == 1 }
        await sender.tick()
        #expect(encoders.asked.count == 1, "not at once")
        try await Task.sleep(for: .seconds(PictureSender.Timing().longestEncode))
        await sender.tick()
        try await eventually { encoders.frames.last?.quantizer == Quantizer.sharp }
        try await eventually { encoders.ended == 1 }
        #expect(encoders.asked.count == 2 && viewer.frames[0].frame.isKey)

        // An answer that comes after all counts for no frame of the new session.
        encoders.hush(1)
        try await show(2, to: sender)
        try await eventually { encoders.frames.last?.number == 2 }
        let sent = viewer.frames.count
        encoders.answerLate()
        try await show(3, to: sender)
        try await Task.sleep(for: .milliseconds(100))
        #expect(viewer.frames.count == sent && encoders.frames.last?.number == 2)
        encoders.answerLate()
        try await eventually { encoders.frames.contains { $0.number == 3 } }
        try await eventually { viewer.frames.count > sent + 1 }
        #expect(viewer.frames.map(\.frame.sequence) == Array(1...UInt32(viewer.frames.count)))
        await sender.end()
    }

    @Test func aMacWithoutAnEncoderSaysSoAndTriesAgain() async throws {
        encoders.fail(1)
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { viewer.reasons == [nil, .encoderUnavailable] }
        try await Task.sleep(for: .milliseconds(250))
        #expect(encoders.asked.count == 1, "not before a tick")
        await sender.tick()
        try await eventually { !viewer.frames.isEmpty }
        #expect(viewer.reasons == [nil, .encoderUnavailable, nil])
        await sender.end()
    }

    @Test func aViewerWithoutOurCodecsIsTold() async throws {
        let sender = sender()
        sender.tell(view(codecs: []))
        try await show(1, to: sender)
        try await eventually { viewer.reasons == [.encoderUnavailable] }
        #expect(encoders.asked.isEmpty)
        sender.tell(view(codecs: .hevc))
        try await eventually { encoders.asked.map(\.codec) == [.hevc] }
        await sender.end()
    }

    @Test func aHeldPictureStopsAndGoesOn() async throws {
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { !viewer.frames.isEmpty }
        await sender.held(.captureFailed)
        try await show(2, to: sender)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!encoders.frames.contains { $0.number == 2 })
        await sender.resumed()
        try await show(2, to: sender)
        try await eventually { encoders.frames.contains { $0.number == 2 } }
        #expect(viewer.reasons == [nil, .captureFailed, nil])
        await sender.end()
    }

    @Test func aViewerThatLooksAwayHoldsNoEncoder() async throws {
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { !viewer.frames.isEmpty }
        sender.tell(.view(ViewRequest(codecs: .h264, frameRate: 60, wantsSound: false, displays: [])))
        try await eventually { encoders.ended == 1 }
        try await show(2, to: sender)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!encoders.frames.contains { $0.number == 2 } && encoders.asked.count == 1)
        sender.tell(view())
        try await eventually { encoders.frames.contains { $0.number == 2 && $0.isKey } }
        await sender.end()
    }

    // The viewer's presses are aimed by the size its frame had, also when the new mode shows the same pixels.
    @Test func aNewSizeOfTheDisplayGoesOutThoughItLooksTheSame() async throws {
        let sender = sender()
        sender.tell(view())
        try await show(1, to: sender)
        try await eventually { encoders.frames.last?.quantizer == Quantizer.sharp }
        try await Task.sleep(for: .milliseconds(100))
        var change = DrawnSource.change(ViewPixels(width: 640, height: 400))
        change.display = ViewPixels(width: 1280, height: 800)
        await sender.canvasChanged(change)
        try await eventually { viewer.frames.last?.size == change.display }
        await sender.end()
    }

    @Test(arguments: [
        (1920, 1200, 1920, 1200, 1920, 1200), (1920, 1200, 1000, 2000, 1000, 624), (640, 400, 4000, 4000, 640, 400),
        (5120, 2880, 5120, 2880, 3034, 1706), (640, 400, 1, 1, 2, 2),
    ])
    func aPictureFitsTheViewerAndIsNeverEnlarged(
        _ width: Int, _ height: Int, _ shownWidth: UInt16, _ shownHeight: UInt16, _ madeWidth: Int, _ madeHeight: Int
    ) async throws {
        let sender = sender()
        sender.tell(view(shownWidth, shownHeight))
        await sender.canvasChanged(DrawnSource.change(ViewPixels(width: width, height: height)))
        try await eventually { !encoders.asked.isEmpty }
        let asked = encoders.asked[0]
        #expect(abs(asked.width - madeWidth) <= 2 && abs(asked.height - madeHeight) <= 2, "\(asked)")
        #expect(asked.width * asked.height <= PictureSender.maximumPixels)
        await sender.end()
    }
}
