import Foundation

/// Normalizes noisy No-Intro / Redump / TOSEC ROM filenames into clean display titles
/// and Libretro Thumbnail filenames cleanly without altering real game subtitles.
public enum RomTitleNormalizer {
    private static let knownExtensions: Set<String> = [
        "gba", "chd", "iso", "pbp", "bin", "img", "cue",
        "nds", "sfc", "smc", "swc", "fig",
        "n64", "z64", "v64", "md", "gen", "cso",
        "3ds", "cci", "zcci", "cia", "rvz", "wbfs", "gcz",
        "xci", "nsp", "nsz", "zip", "rar", "7z"
    ]

    /// Extracts a clean display title from filenames like
    /// `Castlevania - Aria of Sorrow (USA) (Rev 1) [!].gba` -> `Castlevania - Aria of Sorrow`.
    public static func normalize(_ rawName: String) -> String {
        var value = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return rawName }

        // 0. Strip trailing split-archive segment markers (.001, .002, .part1) before ROM extension detection
        if let splitRegex = try? NSRegularExpression(pattern: #"(?i)(?:\.(?:\d{3,4}|part\d{1,3}))+$"#) {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            value = splitRegex.stringByReplacingMatches(in: value, range: range, withTemplate: "")
        }

        // 1. Strip last known ROM/archive extension if present
        if let dotIdx = value.lastIndex(of: ".") {
            let ext = value[value.index(after: dotIdx)...].lowercased()
            if knownExtensions.contains(ext) {
                value = String(value[..<dotIdx])
            }
        }

        // 2. Replace underscores; convert dot-delimited names (when no spaces exist) into spaces
        value = value.replacingOccurrences(of: "_", with: " ")
        if !value.contains(" ") && value.filter({ $0 == "." }).count >= 1 {
            value = value.replacingOccurrences(of: ".", with: " ")
        }

        // 3. Remove trailing or inline region / dump / disc / revision metadata in (...), [...], {...}
        let bracketPattern = #"\s*(\([^)]*\)|\[[^\]]*\]|\{[^}]*\})"#
        if let regex = try? NSRegularExpression(pattern: bracketPattern) {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            value = regex.stringByReplacingMatches(in: value, range: range, withTemplate: "")
        }

        // 4. Remove standalone trailing "Disc X" / "Disk X" / "v1.0" markers if left outside parentheses
        let discPattern = #"(?i)\s*[-–—]?\s*\b(disc|disk)\s*\d+\b\s*$"#
        if let discRegex = try? NSRegularExpression(pattern: discPattern) {
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            value = discRegex.stringByReplacingMatches(in: value, range: range, withTemplate: "")
        }

        // 5. Collapse whitespace and strip trailing punctuation
        value = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-–—· "))

        // 6. Move trailing ", The" / ", A" / ", An" article cleanly (even before " - Subtitle")
        let articleSuffixes: [(suffix: String, prefix: String)] = [
            (", The", "The "),
            (", the", "The "),
            (", A", "A "),
            (", An", "An ")
        ]
        let rewriteArticle: (String) -> String = { segment in
            for (suffix, prefix) in articleSuffixes where segment.hasSuffix(suffix) {
                let stem = String(segment.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                if !stem.isEmpty {
                    return prefix + stem
                }
            }
            return segment
        }
        if let sepRange = value.range(of: " - ") {
            let mainTitle = String(value[..<sepRange.lowerBound])
            let subtitle = String(value[sepRange.lowerBound...])
            value = rewriteArticle(mainTitle) + subtitle
        } else {
            value = rewriteArticle(value)
        }

        return value.isEmpty ? rawName : value
    }

    /// Sanitizes a title to match `thumbnails.libretro.com` filename rules (`&*/:`<>?\|` -> `_`).
    public static func libretroThumbnailFilename(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "&*/:`<>?\\|\"")
        var out = ""
        out.reserveCapacity(title.count)
        for scalar in title.unicodeScalars {
            if forbidden.contains(scalar) {
                out.append("_")
            } else {
                out.append(Character(scalar))
            }
        }
        return out
    }

    /// Generates ordered candidate titles for Libretro Thumbnails lookup.
    public static func libretroCandidates(forRawFilename rawName: String, cleanTitle: String) -> [String] {
        var candidates: [String] = []
        let sanitizedClean = libretroThumbnailFilename(cleanTitle)

        // Include raw filename stem (stripped of extension & [!] etc.) in case "(USA)" matches exact No-Intro DB
        var stem = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dotIdx = stem.lastIndex(of: ".") {
            let ext = stem[stem.index(after: dotIdx)...].lowercased()
            if knownExtensions.contains(ext) {
                stem = String(stem[..<dotIdx])
            }
        }
        let sanitizedStem = libretroThumbnailFilename(stem)
        if !sanitizedStem.isEmpty {
            candidates.append(sanitizedStem)
        }

        for region in [" (USA)", " (Europe)", " (World)", " (Japan)", ""] {
            let c = sanitizedClean + region
            if !c.isEmpty && !candidates.contains(c) {
                candidates.append(c)
            }
        }
        return candidates
    }
}
