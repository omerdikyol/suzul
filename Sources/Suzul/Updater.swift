// Checks GitHub for a newer Suzul release. It only tells you and links to the download: installing in place would
// need an update framework (Sparkle) and its signing keys, more than a one-file DMG app needs for now.
import Foundation

enum Updater {
    struct Release: Equatable {
        let version: String
        /// The disk image if the release has one, else the release page.
        let download: URL
    }

    static let repo = "omerdikyol/suzul"

    /// This app's version from its Info.plist; nil when run as a bare binary from `swift build`.
    static var current: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }

    /// Compares dotted versions number by number ("0.1.10" is newer than "0.1.9"); a leading "v" is ignored.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            (s.hasPrefix("v") ? String(s.dropFirst()) : s).split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// The latest published release. Sends nothing but the request itself (no identifiers).
    static func latest() async throws -> Release {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, timeoutInterval: 15)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("Suzul", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> Release {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Body: Decodable { let tag_name: String; let html_url: URL; let assets: [Asset] }
        let b = try JSONDecoder().decode(Body.self, from: data)
        let dmg = b.assets.first { $0.name.hasSuffix(".dmg") }?.browser_download_url
        let v = b.tag_name.hasPrefix("v") ? String(b.tag_name.dropFirst()) : b.tag_name
        return Release(version: v, download: dmg ?? b.html_url)
    }
}
