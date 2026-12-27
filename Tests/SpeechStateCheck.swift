import Foundation
import Observation
import Synchronization

@main
struct SpeechStateCheck {
    static func main() {
        precondition(ParagraphPayload.decode(nil) == nil)
        precondition(ParagraphPayload.decode("bad") == nil)
        let empty = ParagraphPayload.decode(#"{"paragraphs":[],"offsets":[],"sectionStarts":{}}"#)
        precondition(empty?.paragraphs == [])
        precondition(ParagraphPayload.decode(#"{"paragraphs":["A"],"offsets":[],"sectionStarts":{}}"#) == nil)
        precondition(ParagraphPayload.decode(#"{"paragraphs":["A","B"],"offsets":[0,1],"sectionStarts":{"part":1}}"#)?.sectionStarts["part"] == 1)
        let pending = PendingSpeech()
        let initial = pending.begin()
        let changed = DispatchSemaphore(value: 0)
        let observed = withObservationTracking { pending.id } onChange: { changed.signal() }
        precondition(observed == initial)
        precondition(pending.remove(initialOnly: true))
        precondition(changed.wait(timeout: .now()) == .success)
        precondition(pending.id == nil && !pending.remove(matching: initial))

        let first = pending.begin()
        let retry = pending.begin()
        precondition(!pending.remove(matching: first) && pending.id == retry)
        precondition(pending.remove(matching: retry) && !pending.remove(matching: retry))

        let chapter = pending.begin(transition: true)
        precondition(!pending.remove(initialOnly: true) && pending.id == chapter)
        let next = pending.begin(transition: true)
        precondition(!pending.remove(matching: chapter))
        precondition(pending.remove(matching: next))
        let stopped = pending.begin(transition: true)
        pending.remove()
        precondition(!pending.remove(matching: stopped) && pending.id == nil)

        let current = pending.begin()
        let accepted = Mutex(0)
        DispatchQueue.concurrentPerform(iterations: 32) { i in
            if i.isMultiple(of: 2) ? pending.remove(initialOnly: true) : pending.remove(matching: current) {
                accepted.withLock { $0 += 1 }
            }
        }
        precondition(accepted.withLock { $0 } == 1 && pending.id == nil)

        let ids = [NSObject(), NSObject(), NSObject()].map(ObjectIdentifier.init)
        var narration = SpeechChapter()
        narration.append(ids[0], at: 0)
        precondition(narration.start(ids[0], needsRequeue: true) == nil)
        narration.clearQueue()
        narration.append(ids[1], at: 3)
        narration.append(ids[2], at: 4)
        precondition(narration.start(ids[0], needsRequeue: false) == nil)
        precondition(!narration.finish(ids[0]))
        let start = narration.start(ids[1], needsRequeue: false)
        precondition(start?.index == 3 && start?.first == true)
        precondition(!narration.finish(ids[1]))
        precondition(narration.start(ids[2], needsRequeue: false)?.first == false)
        narration.clearQueue()
        narration.append(ids[0], at: 1)
        precondition(narration.start(ids[0], needsRequeue: false)?.first == false)
        narration.clearQueue()
        precondition(narration.start(ids[0], needsRequeue: false) == nil)
        narration = SpeechChapter()
        narration.append(ids[1], at: 0)
        precondition(narration.start(ids[0], needsRequeue: false) == nil)
        precondition(narration.start(ids[1], needsRequeue: false)?.first == true)
        precondition(narration.finish(ids[1]) && !narration.finish(ids[1]) && narration.lastID == nil)
    }
}
