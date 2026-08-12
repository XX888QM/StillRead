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

enum ReadingLog {
    /// 往「今天」这条记录上加一分钟，没有就建一条
    @MainActor
    static func addMinute(context: ModelContext) {
        let today = ReadingClock.todayKey
        let existing = try? context.fetch(
            FetchDescriptor<ReadingDay>(predicate: #Predicate { $0.day == today }))
        if let day = existing?.first {
            day.seconds += 60
        } else {
            context.insert(ReadingDay(day: today, seconds: 60))
        }
        try? context.save()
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
