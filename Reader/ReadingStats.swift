import Foundation
import SwiftData

/// 一天的阅读时长。按天一条记录，用来算「今天读了多久」和「连续读书天数」
@Model
final class ReadingDay {
    /// yyyy-MM-dd，本地时区。用字符串当天键：跨时区、跨夏令时都不会算错天
    @Attribute(.unique) var day: String = ""
    var seconds: Int = 0

    init(day: String, seconds: Int = 0) {
        self.day = day
        self.seconds = seconds
    }
}

@MainActor
struct ReadingSession {
    private var started: ContinuousClock.Instant?
    private var container: ModelContainer?
    private static let balances = NSMapTable<ModelContainer, ReadingBalance>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    mutating func tick(context: ModelContext, now: Date = .now, instant: ContinuousClock.Instant = .now) {
        guard started != nil, container === context.container, !Task.isCancelled else { return }
        update(active: true, context: context, now: now, instant: instant)
    }

    /// 往「今天」这条记录上加一分钟，没有就建一条
    mutating func update(active: Bool, context: ModelContext,
                         now: Date = .now, instant: ContinuousClock.Instant = .now,
                         save: ((ModelContext) throws -> Void)? = nil) {
        let previous = started
        if let previous, instant < previous { return }
        let source = container ?? context.container
        let balance = Self.balances.object(forKey: source) ?? ReadingBalance()
        Self.balances.setObject(balance, forKey: source)
        started = active ? instant : nil
        container = active ? context.container : nil
        if let previous, instant > previous {
            let elapsed = (instant - previous).components
            var cursor = now.addingTimeInterval(-Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18)
            let calendar = Calendar.current
            while cursor < now, let day = calendar.dateInterval(of: .day, for: cursor), day.end > cursor {
                let end = min(day.end, now)
                let interval = balance.remainder + end.timeIntervalSince(cursor)
                let seconds = Int(interval)
                balance.remainder = interval - Double(seconds)
                if seconds > 0 { balance.pending[ReadingClock.key(for: cursor), default: 0] += seconds }
                cursor = end
            }
        }
        balance.flush(in: source, save: save)
    }
}

@MainActor
private final class ReadingBalance {
    var remainder: TimeInterval = 0
    var pending: [String: Int] = [:]
    private var retry: Task<Void, Never>?

    func flush(in container: ModelContainer, save: ((ModelContext) throws -> Void)?, delay: Int = 1) {
        guard !pending.isEmpty else { return }
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        do {
            for (key, seconds) in pending {
                let request = FetchDescriptor<ReadingDay>(predicate: #Predicate { $0.day == key })
                if let day = try writer.fetch(request).first {
                    day.seconds += seconds
                } else {
                    writer.insert(ReadingDay(day: key, seconds: seconds))
                }
            }
            if let save { try save(writer) } else { try writer.save() }
            pending.removeAll()
            retry?.cancel()
            retry = nil
        } catch {
            writer.rollback()
            guard retry == nil else { return }
            retry = Task { [weak self, weak container] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, let container else { return }
                self.retry = nil
                self.flush(in: container, save: save, delay: min(60, delay * 2))
            }
        }
    }
}

enum ReadingClock {
    static var todayKey: String { key(for: Date()) }

    static func key(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// 连续天数：从今天（或昨天，今天还没读也算连着）往前数，断一天就停
    static func streak(days: [ReadingDay], now: Date = Date()) -> Int {
        let read = Set(days.filter { $0.seconds > 0 }.map(\.day))
        guard !read.isEmpty else { return 0 }
        let cal = Calendar.current
        var cursor = now
        // 今天没读就从昨天开始数，不然刚过零点会显示断签
        if !read.contains(key(for: cursor)) {
            guard let yesterday = cal.date(byAdding: .day, value: -1, to: cursor) else { return 0 }
            cursor = yesterday
        }
        var count = 0
        while read.contains(key(for: cursor)) {
            count += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prev
        }
        return count
    }

    /// 「12 分钟」/「1 小时 20 分钟」/「不到 1 分钟」
    static func durationText(seconds: Int) -> String {
        let minutes = seconds / 60
        if minutes < 1 { return String(localized: "Less than 1 min") }
        if minutes < 60 { return String(format: String(localized: "%d min"), minutes) }
        return String(format: String(localized: "%d h %d min"), minutes / 60, minutes % 60)
    }
}
