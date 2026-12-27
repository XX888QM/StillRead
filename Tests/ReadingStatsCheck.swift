import Foundation
import SwiftData

@main
struct ReadingStatsCheck {
    @MainActor
    static func main() async throws {
        let container = try ModelContainer(for: ReadingDay.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        context.autosaveEnabled = false
        context.insert(ReadingDay(day: "pending", seconds: 10))
        let midnight = Calendar.current.startOfDay(for: Date())
        let clock = ContinuousClock.now
        var session = ReadingSession()
        func update(_ seconds: Double, active: Bool) {
            session.update(active: active, context: context,
                           now: midnight.addingTimeInterval(seconds), instant: clock + .seconds(seconds))
        }
        func tick(_ seconds: Double) {
            session.tick(context: context, now: midnight.addingTimeInterval(seconds), instant: clock + .seconds(seconds))
        }
        func totals(_ source: ModelContainer = container) throws -> [String: Int] {
            let days = try ModelContext(source).fetch(FetchDescriptor<ReadingDay>())
            return Dictionary(uniqueKeysWithValues: days.map { ($0.day, $0.seconds) })
        }
        let today = ReadingClock.key(for: midnight)
        let yesterday = ReadingClock.key(for: midnight.addingTimeInterval(-1))
        update(-180, active: false)
        tick(-120)
        update(-90, active: false)
        update(-55, active: true)
        update(-55, active: true)
        let before = try totals()
        precondition(before.isEmpty)
        tick(5)
        update(5, active: false)
        tick(6)
        update(15, active: false)
        let split = try totals()
        precondition(split == [yesterday: 55, today: 5])
        let shelfRows = try context.fetch(FetchDescriptor<ReadingDay>())
        let shelfDay = shelfRows.first { $0.day == today }
        precondition(shelfDay?.seconds == 5)
        for start in [20.0, 120.0, 220.0] {
            update(start, active: true)
            update(start + 45, active: false)
        }
        update(300, active: true)
        let stale = Task { @MainActor in tick(400) }
        stale.cancel()
        await stale.value
        tick(300.5)
        tick(361.25)
        tick(301)
        update(362, active: false)
        let after = try totals()
        precondition(after == [yesterday: 55, today: 202])
        let updatedRows = try context.fetch(FetchDescriptor<ReadingDay>())
        precondition(updatedRows.first { $0.day == today }?.seconds == 202)
        let days = try ModelContext(container).fetch(FetchDescriptor<ReadingDay>())
        precondition(ReadingClock.streak(days: days, now: midnight) == 2)
        for start in [380.0, 450.0] {
            session = ReadingSession()
            update(start, active: true)
            update(start + 0.5, active: false)
        }
        let shortSessions = try totals()
        precondition(shortSessions == [yesterday: 55, today: 203])

        func exitAtMidnight(_ context: ModelContext, save: @escaping (ModelContext) throws -> Void) {
            var reader = ReadingSession()
            reader.update(active: true, context: context,
                          now: midnight.addingTimeInterval(-4), instant: clock - .seconds(4))
            reader.update(active: false, context: context,
                          now: midnight.addingTimeInterval(3), instant: clock + .seconds(3), save: save)
        }
        var attempts = 0
        exitAtMidnight(context) { writer in
            precondition(writer !== context && writer.hasChanges)
            attempts += 1
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let other = try ModelContainer(for: ReadingDay.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var otherAttempts = 0
        exitAtMidnight(ModelContext(other)) { writer in
            otherAttempts += 1
            if otherAttempts == 1 { throw CocoaError(.fileWriteOutOfSpace) }
            try writer.save()
        }
        let unchanged = try totals()
        let isolated = try totals(other)
        precondition(unchanged == shortSessions && isolated.isEmpty)
        session = ReadingSession()
        update(600, active: true)
        update(600, active: false)
        let recovered = try totals()
        precondition(recovered == [yesterday: 59, today: 206])
        let deadline = ContinuousClock.now + .seconds(5)
        while otherAttempts < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let retried = try totals(other)
        let final = try totals()
        precondition(attempts == 1 && final == recovered)
        precondition(otherAttempts == 2 && retried == [yesterday: 4, today: 3])
        precondition(context.hasChanges)
    }
}
