import Foundation

/// One button in Quick Filters: a built-in file-type filter, or a search the user named and saved.
public struct QuickFilter: Codable, Identifiable, Equatable, Sendable {
    public enum Scope: String, Codable, Sendable, CaseIterable {
        case name, content, both
    }

    /// Built-ins keep fixed ids ("pdf", …); saved searches get a UUID string.
    public var id: String
    public var name: String
    /// SF Symbol name.
    public var icon: String
    /// Free text in the search syntax; may be empty.
    public var words: String
    /// Lowercase extensions without dots, already normalized.
    public var extensions: [String]
    /// Where to search; nil leaves the current choice alone.
    public var scope: Scope?
    public var isBuiltIn: Bool

    public init(
        id: String = UUID().uuidString, name: String, icon: String = "bookmark", words: String = "",
        extensions: [String] = [], scope: Scope? = nil, isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.words = words
        self.extensions = QuickFilters.normalizedExtensions(extensions.joined(separator: ","))
        self.scope = scope
        self.isBuiltIn = isBuiltIn
    }

    /// True when the filter would search for nothing.
    public var isEmpty: Bool {
        trimmedWords.isEmpty && extensions.isEmpty
    }

    /// The search text: `ext:a OR ext:b` for types alone, the words alone, or the types group
    /// followed by the words, which the index joins with AND. Words with a top-level `OR` are
    /// bracketed (`(ext:a OR ext:b) AND (x OR y)`) so the `OR` can't escape the file types;
    /// other words are not, because a bracketed group of only exclusions (`-draft`) matches
    /// nothing.
    public var query: String {
        let types = extensions.map { "ext:\($0)" }
        let words = trimmedWords
        if words.isEmpty { return types.joined(separator: " OR ") }
        if types.isEmpty { return words }
        let group = "(\(types.joined(separator: " OR ")))"
        return QuickFilters.hasTopLevelOr(words) ? "\(group) AND (\(words))" : "\(group) \(words)"
    }

    var trimmedWords: String {
        words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Extensions are normalized again whenever data is decoded, so stored text can't carry
    // search syntax into `query`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? "bookmark"
        words = try container.decodeIfPresent(String.self, forKey: .words) ?? ""
        let raw = try container.decodeIfPresent([String].self, forKey: .extensions) ?? []
        extensions = QuickFilters.normalizedExtensions(raw.joined(separator: ","))
        scope = try container.decodeIfPresent(Scope.self, forKey: .scope)
        isBuiltIn = try container.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
    }
}

public enum QuickFilters {
    /// The built-in type filters, in their default order.
    public static func defaults() -> [QuickFilter] {
        [
            builtIn("alloffice", "All Office", "doc.text", ["doc", "docx", "ppt", "pptx", "xls", "xlsx", "pdf"]),
            builtIn("doc", "DOC", "doc.richtext", ["doc", "docx"]),
            builtIn("pdf", "PDF", "doc.fill", ["pdf"]),
            builtIn("xls", "XLS", "tablecells", ["xls", "xlsx"]),
            builtIn("ppt", "PPT", "rectangle.on.rectangle", ["ppt", "pptx"]),
            builtIn("code", "Code", "chevron.left.forwardslash.chevron.right",
                    ["swift", "py", "js", "ts", "tsx", "jsx", "c", "cpp", "h", "m", "java", "go", "rs", "rb", "php"]),
            builtIn("images", "Images", "photo", ["jpg", "jpeg", "png", "gif", "bmp", "tiff", "svg", "webp", "heic"]),
            builtIn("videos", "Videos", "film", ["mp4", "mov", "avi", "mkv", "webm", "m4v", "flv"]),
        ]
    }

    /// The extensions of the old "Custom" filter before anyone edited it.
    static let legacyCustomDefault = ["txt", "md", "rtf", "csv", "json", "xml", "yml", "yaml"]

    private static func builtIn(_ id: String, _ name: String, _ icon: String, _ extensions: [String]) -> QuickFilter {
        QuickFilter(id: id, name: name, icon: icon, extensions: extensions, isBuiltIn: true)
    }

    /// Splits on commas and whitespace, drops leading dots, lowercases, keeps only ASCII letters
    /// and digits (any other character could change the meaning of a search), and removes
    /// duplicates, keeping the first.
    public static func normalizedExtensions(_ text: String) -> [String] {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        var seen = Set<String>()
        var result: [String] = []
        for piece in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            var ext = piece.lowercased()
            while ext.hasPrefix(".") { ext.removeFirst() }
            guard !ext.isEmpty, ext.allSatisfy(allowed.contains), seen.insert(ext).inserted else { continue }
            result.append(ext)
        }
        return result
    }

    /// The filters stored by earlier versions (`fileTypeFilters_v2`: id, name, extensions, icon).
    /// Built-ins keep the user's extensions (entries that aren't plain letters and digits are
    /// dropped). The old "Custom" filter becomes a saved search named "Text & Data", listed
    /// first, with its extensions. Missing or unreadable data gives the defaults plus that preset.
    public static func migrate(v2 data: Data?) -> [QuickFilter] {
        struct Legacy: Decodable {
            let id: String
            let name: String
            let extensions: [String]
        }
        var filters = defaults()
        var custom = legacyCustomDefault
        guard let data, let legacy = try? JSONDecoder().decode([Legacy].self, from: data) else {
            return [QuickFilter(name: "Text & Data", icon: "doc.plaintext", extensions: custom)] + filters
        }
        var cleared = Set<String>()
        for old in legacy {
            let extensions = normalizedExtensions(old.extensions.joined(separator: ","))
            // A list the user emptied in the old Settings searched for nothing: that filter is
            // left out (Settings › Restore Default Filters brings a built-in back). A list whose
            // entries are all unusable keeps the default.
            if old.extensions.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                cleared.insert(old.id)
            } else if old.id == "custom" {
                if !extensions.isEmpty { custom = extensions }
            } else if let index = filters.firstIndex(where: { $0.id == old.id }), !extensions.isEmpty {
                filters[index].extensions = extensions
            }
        }
        filters.removeAll { cleared.contains($0.id) }
        let preset = cleared.contains("custom")
            ? [] : [QuickFilter(name: "Text & Data", icon: "doc.plaintext", extensions: custom)]
        return preset + filters
    }

    /// True when `words` has an `OR` operator outside quotes and brackets. Brackets and quotes
    /// end a word (`(a)OR(b)`), and a backslash escapes the next character inside quotes.
    static func hasTopLevelOr(_ words: String) -> Bool {
        var depth = 0
        var quoted = false
        var escaped = false
        var token = ""
        func endOfWord() -> Bool {
            defer { token = "" }
            return token == "OR" && depth == 0
        }
        for character in words + " " {
            if quoted {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    quoted = false
                }
                continue
            }
            switch character {
            case "\"":
                if endOfWord() { return true }
                quoted = true
            case "(":
                if endOfWord() { return true }
                depth += 1
            case ")":
                if endOfWord() { return true }
                depth = max(depth - 1, 0)
            case _ where character.isWhitespace:
                if endOfWord() { return true }
            default:
                token.append(character)
            }
        }
        return false
    }

    /// Every file type to offer as a checkbox: the built-in types, common text types, then any other
    /// type used by the user's filters or already ticked.
    public static func availableExtensions(filters: [QuickFilter], ticked: Set<String>) -> [String] {
        let all = defaults().flatMap(\.extensions) + legacyCustomDefault
            + filters.flatMap(\.extensions) + ticked.sorted()
        var seen = Set<String>()
        return all.filter { seen.insert($0).inserted }
    }

    /// True when the search box, ticked types and scope are what `filter` stands for. A filter
    /// without words says nothing about the search box.
    public static func isActive(
        _ filter: QuickFilter, words: String, ticked: Set<String>, scope: QuickFilter.Scope
    ) -> Bool {
        guard !filter.isEmpty, Set(filter.extensions) == ticked, filter.scope ?? scope == scope else { return false }
        return filter.trimmedWords.isEmpty
            || filter.trimmedWords == words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The search box, ticked types and scope after clicking `filter`. A filter with words sets both; one with
    /// only file types keeps the words, and clicking it again while active unticks them.
    public static func applying(
        _ filter: QuickFilter, words: String, ticked: Set<String>, scope: QuickFilter.Scope
    ) -> (words: String, ticked: Set<String>, scope: QuickFilter.Scope) {
        if filter.trimmedWords.isEmpty {
            if isActive(filter, words: words, ticked: ticked, scope: scope) { return (words, [], scope) }
            return (words, Set(filter.extensions), filter.scope ?? scope)
        }
        return (filter.trimmedWords, Set(filter.extensions), filter.scope ?? scope)
    }

    /// Moves `id` to just before `targetID`, or to the end when `targetID` is nil or unknown.
    public static func move(_ filters: [QuickFilter], id: String, before targetID: String?) -> [QuickFilter] {
        guard id != targetID, let moving = filters.first(where: { $0.id == id }) else { return filters }
        var result = filters.filter { $0.id != id }
        if let targetID, let index = result.firstIndex(where: { $0.id == targetID }) {
            result.insert(moving, at: index)
        } else {
            result.append(moving)
        }
        return result
    }

    /// Built-ins back to their defaults (a deleted one returns, after the user's own filters);
    /// saved searches and the order of what remains are kept.
    public static func restoreBuiltIns(_ filters: [QuickFilter]) -> [QuickFilter] {
        let defaults = defaults()
        var result = filters.map { filter in
            defaults.first { $0.id == filter.id && filter.isBuiltIn } ?? filter
        }
        for builtIn in defaults where !result.contains(where: { $0.id == builtIn.id }) {
            result.append(builtIn)
        }
        return result
    }
}
