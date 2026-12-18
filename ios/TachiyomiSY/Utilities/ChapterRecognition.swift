import Foundation

/// Simplified port of Tachiyomi's `ChapterRecognition`: extracts a chapter number
/// from a chapter name such as "Vol. 2 Chapter 12.5" or "Ch. 3".
enum ChapterRecognition {
    struct Result {
        let number: Double
        let volume: Double?
    }

    private static let chapterPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:chapter|chap|ch|episode|ep)\.?\s*#?\s*(\d+(?:[.,]\d+)?)"#,
        options: []
    )
    private static let volumePattern = try! NSRegularExpression(
        pattern: #"(?i)(?:volume|vol)\.?\s*(\d+(?:[.,]\d+)?)"#,
        options: []
    )
    private static let bareNumberPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:vol(?:ume)?\.?\s*\d+\s*)?[-_ ]*(\d+(?:[.,]\d+)?)\s*$"#,
        options: []
    )

    static func parse(name: String) -> Result {
        let range = NSRange(name.startIndex..., in: name)
        var number: Double = -1
        if let match = chapterPattern.firstMatch(in: name, options: [], range: range),
           let valueRange = Range(match.range(at: 1), in: name) {
            number = Double(name[valueRange].replacingOccurrences(of: ",", with: ".")) ?? -1
        } else if let match = bareNumberPattern.firstMatch(in: name, options: [], range: range),
                  let valueRange = Range(match.range(at: 1), in: name) {
            number = Double(name[valueRange].replacingOccurrences(of: ",", with: ".")) ?? -1
        }
        var volume: Double?
        if let match = volumePattern.firstMatch(in: name, options: [], range: range),
           let valueRange = Range(match.range(at: 1), in: name) {
            volume = Double(name[valueRange].replacingOccurrences(of: ",", with: "."))
        }
        return Result(number: number, volume: volume)
    }
}
