import Foundation

/// Reads product Swift sources for seal/guard tests. Prefer the live tree under
/// `CashTrees_iOS/`; fall back to a bundled `.swift.src` snapshot when the
/// Simulator sandbox blocks `#filePath` host FS walks (same model as
/// `VoiceV4PreconnectRejectTests.productSource`).
enum ProductSourceReader {
    private final class BundleToken {}

    static func read(_ name: String, filePath: String = #filePath) -> String {
        var dir = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let candidates = [
                dir.appendingPathComponent("CashTrees_iOS/\(name)"),
                dir.deletingLastPathComponent().appendingPathComponent("CashTrees_iOS/\(name)"),
            ]
            for candidate in candidates {
                if let text = try? String(contentsOf: candidate, encoding: .utf8), !text.isEmpty {
                    return text
                }
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        let stem = (name as NSString).deletingPathExtension
        if let url = Bundle(for: BundleToken.self).url(forResource: stem, withExtension: "swift.src"),
           let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            return text
        }
        return ""
    }
}
