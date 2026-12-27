//
//  DistrictDirectory.swift
//  EdisonParent
//
//  The list of districts the app can read, shipped inside the app.
//
//  It has to ship rather than be fetched, and the reason is worth writing
//  down: the calendar service answers the app directly, but district home
//  pages do not, so there is no way to search for a district at the moment a
//  parent asks. The list is built on a desktop by sweeping the service once,
//  and the result travels with the app.
//

import Foundation

/// One district, as ingest/Build-DistrictList.ps1 writes it. The short keys
/// are not an affectation: at a few thousand rows the long ones cost more
/// than the names do.
struct DistrictRef: Codable, Identifiable, Hashable {
    let o: Int                 // organisation number
    let n: String              // name
    let s: String?             // two-letter state, where it could be worked out
    let u: String?             // website, where it could be worked out
    let k: Int?                // how many schools publish a calendar

    var id: Int { o }
    var name: String { n }
    var state: String { s ?? "" }
    var website: String { u ?? "" }
    var schoolCount: Int { k ?? 0 }

    /// "Edison Township Public Schools (NJ)" - the state matters, because six
    /// different districts are called Lincoln.
    var display: String {
        state.isEmpty ? name : "\(name) (\(state))"
    }

    var siteURL: String {
        guard !website.isEmpty else { return "" }
        return website.hasPrefix("http") ? website : "https://" + website
    }
}

enum DistrictDirectory {

    /// Loaded once and kept. Three thousand small rows is nothing to hold,
    /// and re-reading on every keystroke of a search is not free.
    static let all: [DistrictRef] = {
        guard let url = Bundle.main.url(forResource: "districts", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([DistrictRef].self, from: data) else {
            return []
        }
        return list.sorted { $0.n.localizedCaseInsensitiveCompare($1.n) == .orderedAscending }
    }()

    /// Matches on every word typed, in any order and anywhere in the name, so
    /// "edison nj" and "nj edison" both find it and neither needs the full
    /// "Edison Township Public Schools".
    static func search(_ query: String, limit: Int = 50) -> [DistrictRef] {
        search(query, in: all, limit: limit)
    }

    /// Punctuation is never what anybody is looking for: "St Mary's",
    /// "st. marys".
    private static func words(_ s: String) -> [String] {
        s.lowercased().filter { $0 != "'" && $0 != "\u{2019}" && $0 != "." }
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    static func search(_ query: String, in list: [DistrictRef], limit: Int) -> [DistrictRef] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }

        var out: [DistrictRef] = []
        for d in list {
            let hay = Self.words(d.n + " " + d.state).joined(separator: " ")
            if words.allSatisfy({ hay.contains($0) }) {
                out.append(d)
                if out.count >= limit { break }
            }
        }
        if out.isEmpty { return near(words, in: list, limit: 10) }
        // A district that starts with what was typed is almost always the one
        // meant, so lift those above a mid-word match elsewhere.
        let first = words[0]
        return out.sorted { a, b in
            let aStarts = a.n.lowercased().hasPrefix(first)
            let bStarts = b.n.lowercased().hasPrefix(first)
            if aStarts != bStarts { return aStarts }
            return a.n.localizedCaseInsensitiveCompare(b.n) == .orderedAscending
        }
    }

    /// Nothing is spelled that way, so the ones a letter or two away:
    /// "Edisson", "Conro". The first letter has to be right.
    private static func near(_ typed: [String], in list: [DistrictRef], limit: Int) -> [DistrictRef] {
        guard typed.joined().count >= 4 else { return [] }
        var out: [(d: DistrictRef, off: Int)] = []
        for d in list {
            let names = words(d.n + " " + d.state)
            var off = 0
            for t in typed {
                let most = t.count >= 8 ? 2 : t.count >= 4 ? 1 : 0
                let best = names.filter { $0.first == t.first }
                    .map { AnswerEngine.editDistance(t, $0, max: most) }.min() ?? 99
                if best > most { off = -1; break }
                off += best
            }
            if off >= 0 { out.append((d, off)) }
        }
        return out.sorted { $0.off != $1.off ? $0.off < $1.off : $0.d.n < $1.d.n }.prefix(limit).map(\.d)
    }

    /// Whether what was typed is in one of these names as it stands, or they
    /// are only close to it.
    static func isExact(_ query: String, _ found: [DistrictRef]) -> Bool {
        let typed = words(query)
        return found.contains { d in
            let hay = words(d.n + " " + d.state).joined(separator: " ")
            return typed.allSatisfy { hay.contains($0) }
        }
    }

    /// Two districts can have one name, and most have no state recorded.
    static func sharesName(_ d: DistrictRef) -> Bool {
        d.state.isEmpty && all.contains { $0.o != d.o && $0.n.caseInsensitiveCompare(d.n) == .orderedSame }
    }
}
