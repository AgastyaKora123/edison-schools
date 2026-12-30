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
    /// For a district typed in by hand: its schools, and the other names it
    /// goes by. A parent looks for "Edison Academy", and has no reason to know
    /// which district runs it.
    var also: [Names]? = nil

    struct Names: Codable, Hashable {
        var name: String
        var called: [String]
    }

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

/// "Request my school": an email from them to us, written as far as it can be.
/// Nothing leaves the phone until they press Send in Mail, so the promise that
/// the app sends nothing still holds. The address is the one on the website.
enum SchoolRequest {
    static let address = "raghavender.kora@gmail.com"

    static func url(for name: String) -> URL? {
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = address
        c.queryItems = [URLQueryItem(name: "subject", value: "Add my school to Schoolo"),
                        URLQueryItem(name: "body", value: "School or district: \(name)\nTown and state: \nIts website, if you know it: \n")]
        return c.url
    }
}

/// Districts typed in by hand, because nothing on their websites can be read
/// by a program: the calendar is a picture. They ship inside the app. See
/// tools/content/hand-packs.json, which the website uses as well.
enum HandPacks {

    private struct File: Codable { var packs: [KnowledgePack] }

    static let all: [KnowledgePack] = {
        guard let url = Bundle.main.url(forResource: "hand-packs", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return read(data)
    }()

    static func read(_ data: Data) -> [KnowledgePack] {
        (try? JSONDecoder().decode(File.self, from: data))?.packs ?? []
    }

    static func pack(_ orgId: Int) -> KnowledgePack? {
        orgId == 0 ? nil : all.first { $0.district.orgId == orgId }
    }

    /// Its row in the list of districts.
    static func ref(_ p: KnowledgePack) -> DistrictRef {
        DistrictRef(o: p.district.orgId ?? 0, n: p.district.name, s: p.district.state,
                    u: p.district.url.replacingOccurrences(of: "^https?://", with: "", options: .regularExpression),
                    k: p.schools.count,
                    also: p.schools.map { .init(name: $0.name, called: [$0.name, $0.shortName] + $0.aliases) }
                        + [.init(name: "", called: (p.names ?? []) + (p.nearNames ?? []))])
    }
}

enum DistrictDirectory {

    /// Loaded once and kept. Three thousand small rows is nothing to hold,
    /// and re-reading on every keystroke of a search is not free.
    static let all: [DistrictRef] = {
        guard let url = Bundle.main.url(forResource: "districts", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([DistrictRef].self, from: data) else {
            return HandPacks.all.map(HandPacks.ref)
        }
        return (list + HandPacks.all.map(HandPacks.ref)).sorted { $0.n.localizedCaseInsensitiveCompare($1.n) == .orderedAscending }
    }()

    /// By the short name a parent uses. See AnswerEngine.stranger.
    static let places = AnswerEngine.placeNames(all.filter { $0.also == nil })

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

    /// The name, the state, and for a district typed in by hand the names of
    /// its schools.
    private static func named(_ d: DistrictRef) -> String {
        words(([d.n, d.state] + (d.also ?? []).flatMap(\.called)).joined(separator: " ")).joined(separator: " ")
    }

    /// The school of a district typed in by hand that a search is after.
    /// `exact` when its name was typed out, and not only the start of it.
    static func ownSchool(_ d: DistrictRef, _ query: String, exact: Bool = false) -> DistrictRef.Names? {
        let typed = words(query).joined(separator: " ")
        guard !typed.isEmpty else { return nil }
        return (d.also ?? []).first { s in
            s.called.contains {
                let name = words($0).joined(separator: " ")
                return (name.contains(" ") && typed.hasPrefix(name)) || (!exact && name.hasPrefix(typed))
            }
        }
    }

    static func search(_ query: String, in list: [DistrictRef], limit: Int) -> [DistrictRef] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }

        var out: [DistrictRef] = []
        for d in list {
            let hay = named(d)
            if words.allSatisfy({ hay.contains($0) }) { out.append(d) }
        }
        if out.isEmpty { return near(words, in: list, limit: 10) }
        // A district that starts with what was typed is almost always the one
        // meant, so lift those above a mid-word match elsewhere.
        // One whose school was asked for by its full name goes above both.
        let first = words[0]
        func rank(_ d: DistrictRef) -> Int {
            ownSchool(d, query, exact: true) != nil ? 0 : d.n.lowercased().hasPrefix(first) ? 1 : 2
        }
        let ranked: [(d: DistrictRef, at: Int)] = out.map { (d: $0, at: rank($0)) }.sorted { a, b in
            if a.at != b.at { return a.at < b.at }
            return a.d.n.localizedCaseInsensitiveCompare(b.d.n) == .orderedAscending
        }
        return ranked.prefix(limit).map(\.d)
    }

    /// Nothing is spelled that way, so the ones a letter or two away:
    /// "Edisson", "Conro". The first letter has to be right.
    private static func near(_ typed: [String], in list: [DistrictRef], limit: Int) -> [DistrictRef] {
        guard typed.joined().count >= 4 else { return [] }
        var out: [(d: DistrictRef, off: Int)] = []
        for d in list {
            let names = named(d).components(separatedBy: " ")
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
            let hay = named(d)
            return typed.allSatisfy { hay.contains($0) }
        }
    }

    /// Two districts can have one name, and most have no state recorded.
    static func sharesName(_ d: DistrictRef) -> Bool {
        d.state.isEmpty && all.contains { $0.o != d.o && $0.n.caseInsensitiveCompare(d.n) == .orderedSame }
    }
}
