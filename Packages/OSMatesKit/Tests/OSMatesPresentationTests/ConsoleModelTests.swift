import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ConsoleModelTests {
    final class Source {
        var log = ""
        var failure: (any Error)?
        var reads = 0

        @MainActor
        func model() -> ConsoleModel {
            ConsoleModel {
                self.reads += 1
                if let failure = self.failure { throw failure }
                return self.log
            }
        }
    }

    private func text(_ model: ConsoleModel) -> String? {
        if case .shows(let console) = model.state { console.text } else { nil }
    }

    @Test func followsTheLogFromEmptyToANewRun() async {
        let source = Source()
        let model = source.model()
        #expect(model.state == .reading)
        await model.refresh()
        #expect(model.state == .empty)

        source.log = "one\n"
        await model.refresh()
        #expect(text(model) == "one")
        source.log = "one\ntwo\n"
        await model.refresh()
        #expect(text(model) == "one\ntwo")

        // The next start empties the file.
        source.log = ""
        await model.refresh()
        #expect(model.state == .empty)
    }

    @Test func saysWhyItCannotReadAndComesBack() async {
        let source = Source()
        source.log = "one\n"
        let model = source.model()
        await model.refresh()
        source.failure = ServiceError.workerNotReady("dev")
        await model.refresh()
        #expect(model.state == .failed(Explanation(ServiceError.workerNotReady("dev"))) && !model.isGone)

        source.failure = nil
        await model.refresh()
        #expect(text(model) == "one")
    }

    @Test func keepsWhatATemporaryMachineWroteLast() async {
        let source = Source()
        source.log = "panic\n"
        let model = source.model()
        await model.refresh()
        // The deletion takes the log, then the machine.
        source.log = ""
        await model.refresh()
        source.failure = ServiceError.noSuchMachine("dev copy")
        await model.follow(every: .milliseconds(1))
        #expect(model.isGone && text(model) == "panic")
    }

    @Test func aNewRunsEmptyLogIsNotTheOldOneOnceDeleted() async {
        let source = Source()
        source.log = "old\n"
        let model = source.model()
        await model.refresh()
        source.log = ""
        await model.refresh()
        await model.refresh()
        source.failure = ServiceError.noSuchMachine("dev")
        await model.refresh()
        #expect(model.state == .failed(Explanation(ServiceError.noSuchMachine("dev"))) && model.isGone)
    }

    @Test func readsAgainUntilItsWindowCloses() async {
        let source = Source()
        let model = source.model()
        let following = Task { await model.follow(every: .milliseconds(5)) }
        while source.reads < 3 {
            await Task.yield()
        }
        following.cancel()
        await following.value
        let reads = source.reads
        try? await Task.sleep(for: .milliseconds(30))
        #expect(source.reads == reads)
    }
}
