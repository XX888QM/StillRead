import SwiftUI
import SwiftData

@main
struct ReaderApp: App {
    init() {
        Paths.ensure()
        RemoteContentBlocker.attach()
    }

    var body: some Scene {
        WindowGroup {
            BookshelfView()
        }
        .modelContainer(for: [Book.self, Highlight.self, ReadingDay.self])
    }
}
