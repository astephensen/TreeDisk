import SwiftUI

@main struct MyApp: App {
    /// The app's public website, linked from the About window.
    static let website = URL(string: "https://treedisk.com")!

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .defaultSize(width: 1100, height: 760)
        #if os(macOS)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About TreeDisk") { showAbout() }
            }
        }
        #endif
    }

    #if os(macOS)
    /// The standard About window, with a link to the website where the credits go.
    private func showAbout() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let credits = NSAttributedString(
            string: Self.website.host() ?? Self.website.absoluteString,
            attributes: [
                .link: Self.website,
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .paragraphStyle: paragraph,
            ])
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApplication.shared.activate()
    }
    #endif
}
