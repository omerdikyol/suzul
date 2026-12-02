// Checks version comparison and release parsing, then asks GitHub for the real latest release.
// Run: swiftc Sources/Suzul/Updater.swift scripts/check-update/main.swift -o /tmp/check-update && /tmp/check-update
import Foundation

assert(Updater.isNewer("0.1.2", than: "0.1.1"))
assert(Updater.isNewer("0.1.10", than: "0.1.9"))
assert(Updater.isNewer("v1.0", than: "0.9.9"))
assert(Updater.isNewer("0.2", than: "0.1.9"))
assert(!Updater.isNewer("0.1.1", than: "0.1.1"))
assert(!Updater.isNewer("0.1", than: "0.1.0"))
assert(!Updater.isNewer("0.1.0", than: "0.1.1"))
let sample = #"{"tag_name":"v0.1.2","html_url":"https://github.com/x/y/releases/tag/v0.1.2","assets":[{"name":"Suzul-0.1.2.dmg.sha256","browser_download_url":"https://e/a.sha256"},{"name":"Suzul-0.1.2.dmg","browser_download_url":"https://e/a.dmg"}]}"#
let r = try! Updater.parse(Data(sample.utf8))
assert(r == Updater.Release(version: "0.1.2", download: URL(string: "https://e/a.dmg")!))
let noDmg = try! Updater.parse(Data(#"{"tag_name":"0.3","html_url":"https://g/p","assets":[]}"#.utf8))
assert(noDmg.download.absoluteString == "https://g/p" && noDmg.version == "0.3")
print("parsing: ok")
let sem = DispatchSemaphore(value: 0)
Task { do { print("latest on GitHub:", try await Updater.latest()) } catch { print("GitHub:", error) }; sem.signal() }
sem.wait()
