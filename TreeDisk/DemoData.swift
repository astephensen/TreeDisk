import Foundation

/// A made-up folder tree for screenshots and demos, shown when the app is launched with `--demo`.
/// It is generated in memory from a fixed seed, so it looks the same every time and reads no files.
nonisolated enum DemoData {
    static let launchArgument = "--demo"

    static func makeTree() -> FileNode {
        var random = Generator(state: 7)
        let megabyte = 1_048_576.0, gigabyte = 1_073_741_824.0

        func files(_ names: [String], _ range: ClosedRange<Double>) -> [FileNode] {
            names.map { name in
                // Round to whole 4 KB blocks, like sizes on disk.
                let size = Int64(Double.random(in: range, using: &random) / 4096) * 4096
                return FileNode(name: name, kind: .file, size: size, fileCount: 1)
            }
        }
        func numbered(_ prefix: String, _ suffix: String, _ count: Int, _ range: ClosedRange<Double>) -> [FileNode] {
            files((1...count).map { "\(prefix) \($0)\(suffix)" }, range)
        }
        func folder(_ name: String, _ children: [FileNode]) -> FileNode {
            FileNode(directoryNamed: name, children: children)
        }

        let movies = folder("Movies", [
            folder("Holiday 2025", numbered("Clip", ".mov", 8, 0.4 * gigabyte...2.6 * gigabyte)),
            folder("Wedding", files(["Ceremony.mov", "Speeches.mov", "First Dance.mov", "Highlights.mp4"],
                                    1.2 * gigabyte...4.2 * gigabyte)),
            folder("Screen Recordings", numbered("Recording", ".mov", 6, 80 * megabyte...900 * megabyte)),
            folder("Final Cut Library", files(["Render Files", "Original Media"], 3.5 * gigabyte...9 * gigabyte)),
        ])
        let pictures = folder("Pictures", [
            folder("Photo Library", (2022...2026).map { year in
                folder(String(year), numbered("IMG", ".heic", 14, 2 * megabyte...9 * megabyte) + [
                    folder("Videos", numbered("IMG", ".mov", 5, 150 * megabyte...1.1 * gigabyte)),
                ])
            }),
            folder("Scans", numbered("Scan", ".tiff", 9, 20 * megabyte...90 * megabyte)),
        ])
        let music = folder("Music", ["Jazz", "Classical", "Soundtracks", "Podcasts", "Live Sets"].map {
            folder($0, numbered("Track", ".m4a", 14, 6 * megabyte...60 * megabyte))
        } + [
            folder("Projects", files(["Demo Song.band", "Podcast Intro.logicx", "Samples.zip"],
                                     300 * megabyte...1.9 * gigabyte)),
        ])
        let developer = folder("Developer", ["website", "ios-app", "api-server", "data-pipeline", "game-prototype"].map {
            folder($0, [
                folder("node_modules", numbered("package", ".tgz", 12, 5 * megabyte...70 * megabyte)),
                folder("build", files(["debug.bin", "release.bin", "symbols.dSYM"], 60 * megabyte...700 * megabyte)),
                folder("src", numbered("module", ".swift", 8, 8192...204_800)),
            ])
        } + [
            folder("Simulators", files(["iOS 27.simruntime", "iOS 26.simruntime", "watchOS 13.simruntime",
                                        "visionOS 4.simruntime"], 2.5 * gigabyte...7.5 * gigabyte)),
            folder("Docker", files(["disk-image.raw"], 11 * gigabyte...14 * gigabyte) + [
                folder("volumes", files(["postgres.img", "redis.img", "cache.img"], 0.5 * gigabyte...2 * gigabyte)),
            ]),
        ])
        let downloads = folder("Downloads", files(
            ["Installer.dmg", "Ubuntu.iso", "Backup.zip", "Dataset.csv", "Fonts.zip", "Manual.pdf",
             "Archive 2024.zip", "Game Installer.pkg", "Lecture.mp4"], 30 * megabyte...3.4 * gigabyte))
        let documents = folder("Documents", [
            folder("Work", files(["Report Q1.key", "Report Q2.key", "Report Q3.key", "Report Q4.key",
                                  "Budget.numbers", "Contracts.zip"], 15 * megabyte...400 * megabyte)),
            folder("Taxes", files((2019...2026).map { "\($0).pdf" }, 2 * megabyte...30 * megabyte)),
            folder("Virtual Machines", files(["Windows 11.vm", "Linux.vm"], 9 * gigabyte...16 * gigabyte)),
        ])
        let library = folder("Library", [
            folder("Caches", numbered("cache", ".db", 10, 20 * megabyte...600 * megabyte)),
            folder("Application Support", [
                folder("Mail", files(["Mailboxes.db", "Attachments"], 0.8 * gigabyte...2.5 * gigabyte)),
                folder("Messages", files(["Attachments", "chat.db"], 0.6 * gigabyte...3 * gigabyte)),
            ]),
        ])
        let desktop = folder("Desktop", files(["Screenshot 1.png", "Screenshot 2.png", "Notes.txt", "Presentation.key"],
                                              1 * megabyte...120 * megabyte))
        return folder("Home", [movies, pictures, music, developer, downloads, documents, library, desktop])
    }

    /// SplitMix64: small, fast and repeatable.
    private struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
