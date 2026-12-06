<img src="website/logo.svg" width="128" height="128" alt="TreeDisk icon">

# TreeDisk

TreeDisk shows you what's taking up space on your Mac. Pick a folder or a whole drive and it draws it as a ring chart, so the biggest things are the easiest to spot.

![TreeDisk showing a home folder as a ring chart](website/screenshot.png)

[Download on the Mac App Store](https://apps.apple.com/app/id6843547281?mt=12) · [treedisk.com](https://treedisk.com)

## What it does

- **Fast scans.** It reads whole folders at a time instead of file by file.
- **Always up to date.** The chart follows changes on disk as they happen, so you don't scan again after tidying up.
- **Opens instantly.** Folders you've scanned before appear straight away, then catch up with anything that changed.
- **Knows about iCloud.** Folders that live only in the cloud are skipped, because they take no space on your Mac.
- **Clean up as you go.** Reveal any item in Finder or move it to the Trash from the chart.
- **Private.** Everything stays on your Mac. No account, no analytics, no network connection.

## Building it

You need a recent Xcode. The app runs on macOS 15 or later.

1. Open `TreeDisk.xcodeproj` in Xcode.
2. Choose the TreeDisk scheme and press Run.

There are no dependencies to install.

To see the app with made-up data instead of scanning a real folder, launch it with the `--demo` argument.

## What's in here

| Folder | Contents |
| --- | --- |
| `TreeDisk/` | The app. |
| `website/` | The site at treedisk.com, deployed by GitHub Pages on every push to `main`. |
| `scripts/` | `appstore-screenshots.sh` makes the App Store screenshots from the demo data. |

A few places to start reading:

- `DiskScanner.swift` reads folders and adds up sizes.
- `FolderWatcher.swift` listens for changes on disk.
- `ScanCache.swift` saves scan results so folders open quickly next time.
- `SunburstView.swift` draws the chart.

## Check it yourself

The app can read your files, so you shouldn't have to take my word for what it does with them. The [website](https://treedisk.com) has a prompt you can paste into an AI assistant to review this code before you install anything.

## Licence

The code is under the [MIT licence](LICENSE). The TreeDisk name and icon are not part of that licence, so please don't use them in a way that suggests your own version is the official app.

Made by [Alan Stephensen](https://alan.io) in Sydney.
