import Foundation

/// Голосовая команда стартового экрана «Куда едем»: «Построй маршрут на …» (владелец, 19.12.2026).
/// Экран слушает сам; фраза без команды отбрасывается — так разговор в машине не превращается в маршрут.
enum RouteTrigger {
    /// Глаголы команды (основы): «построй», «построить», «проложи», «проложить», «прокладывай».
    static let verbs = ["постро", "проло", "прокла"]
    static let prepositions = ["на", "в", "во", "до", "к", "ко"]

    /// Есть ли в фразе команда (с названием места или без него).
    static func isCommand(_ text: String) -> Bool {
        commandRange(in: text) != nil
    }

    /// «Построй маршрут на Прондницкую 74» → «Прондницкую 74»; nil — команды нет или место не названо.
    static func destination(in text: String) -> String? {
        guard let range = commandRange(in: text) else { return nil }
        var rest = String(text[range.upperBound...])
        // Окончание слова «маршрут» («маршрута», «маршрутом») и знаки после него.
        while let first = rest.first, first.isLetter { rest.removeFirst() }
        rest = rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let words = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        if let first = words.first, prepositions.contains(fold(String(first))) {
            rest = words.count > 1 ? String(words[1]) : ""
        }
        rest = rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return rest.isEmpty ? nil : rest
    }

    /// Где в фразе слово «маршрут» после глагола команды (или в самом начале фразы).
    private static func commandRange(in text: String) -> Range<String.Index>? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard let range = text.range(of: "маршрут", options: options) else { return nil }
        let before = fold(String(text[..<range.lowerBound])).trimmingCharacters(in: .whitespaces)
        if before.isEmpty { return range }
        let lastWord = before.split(separator: " ").last.map(String.init) ?? ""
        return verbs.contains(where: lastWord.hasPrefix) ? range : nil
    }

    private static func fold(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
    }
}

/// Ответ «да / нет» голосом (вопрос «Сохранить ли новое место назначения?»).
enum YesNo {
    static func parse(_ text: String) -> Bool? {
        let t = " " + text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.letters.inverted).joined(separator: " ") + " "
        func has(_ words: [String]) -> Bool { words.contains { t.contains(" \($0) ") } }
        if has(["нет", "не надо", "не нужно", "не сохраняй", "не сохранять", "не", "отмена"]) { return false }
        if has(["да", "сохрани", "сохранить", "сохраняй", "конечно", "ага", "давай", "угу", "запомни"]) { return true }
        return nil
    }
}
