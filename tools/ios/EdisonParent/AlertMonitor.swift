//
//  AlertMonitor.swift
//  Edison Parent
//
//  Reads emergency closings out of the district's public live feed.
//
//  Port of engine/Alerts.ps1 and AlertParser in web/engine.js; change one,
//  change all three. tests/alerts.jsonl is the contract: verbatim posts from
//  the real feed — including the three false positives that tripped the first
//  version ("Closed session: 5:30 PM", "we closed it out by having Rutgers
//  players…", a Memorial Day save-the-date four months out) — and then other
//  districts' wording. A post that mentions a closing without plainly saying
//  one becomes "check": the parent is shown it and the app decides nothing.
//
//  Why polling works here: Edison posts weather closings and delayed openings
//  the AFTERNOON BEFORE — 14:00 to 16:30 in every case on record, never at
//  5am. A phone that checks a few times a day catches them with hours to
//  spare.
//

import Foundation

struct AlertParser {

    let rules: Rules
    private let calendar: Calendar
    /// Only for its date helpers, in the same time zone as `calendar`.
    private let engine: AnswerEngine
    private let dayPattern: String

    /// Patterns are compiled once: a feed is a hundred posts, and there are
    /// some fifty patterns to try on every sentence.
    private final class Compiled { var patterns: [String: NSRegularExpression] = [:] }
    private let compiled = Compiled()

    init(rules: Rules, timeZone: String = "America/New_York") {
        self.rules = rules
        var pack = Self.emptyPack
        pack.district.timeZone = timeZone
        self.engine = AnswerEngine(pack: pack, rules: rules)
        self.dayPattern = Self.makeDayPattern(rules)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZone) ?? TimeZone(identifier: "America/New_York")!
        cal.locale = Locale(identifier: "en_US")
        self.calendar = cal
    }

    // MARK: - One post

    struct RawAlert {
        var kind: String
        var date: Date
        var line: String
        /// Takes back something announced earlier: "open after all".
        var undo = false
    }

    /// What one sentence says about whether there is school. No `days` means
    /// it announces a closing without saying which day.
    private struct Said {
        var kind: String
        var days: [Date]
        var undo: Bool
    }

    /// Lower case, straight quotes, single spaces: what the patterns expect.
    static func plain(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "[\u{2018}\u{2019}\u{02bc}]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "Jan. 26", "Mr. Lee" and "5 p.m." do not end a sentence.
    static func sentences(of line: String) -> [String] {
        line.replacingOccurrences(
                of: #"(?i)\b(mr|mrs|ms|dr|st|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|a\.m|p\.m)\.(?=\s)"#,
                with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"[.!?;\u2022]+(?:\s+|$)"#, with: "\n", options: .regularExpression)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// One pattern from the rules with its <parts> filled in, compiled once.
    private func re(_ pattern: String) -> NSRegularExpression? {
        if let ready = compiled.patterns[pattern] { return ready }
        var full = pattern
        let parts = rules.alerts?.parts ?? [:]
        // Parts use each other: <schools> has <fill> in it. Four rounds is
        // deeper than they go, and cannot loop.
        for _ in 0..<4 {
            for (name, text) in parts { full = full.replacingOccurrences(of: "<\(name)>", with: text) }
        }
        let made = try? NSRegularExpression(pattern: full)
        compiled.patterns[pattern] = made
        return made
    }

    private func found(_ text: String, _ pattern: String) -> Bool {
        guard !pattern.isEmpty, let r = re(pattern) else { return false }
        return r.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private func cut(_ text: String, _ patterns: [String], _ to: String) -> String {
        var t = text
        for p in patterns {
            guard let r = re(p) else { continue }
            t = r.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: (t as NSString).length),
                                           withTemplate: to)
        }
        return Self.plain(t)
    }

    private static let schoolWord = #"\b(schools?|districts?|classes)\b"#
    /// Delays that can only be a school's, whatever else the sentence mentions.
    private static let schoolDelay = #"\b(opening|start|arrival|session|dismissal|release|out|day)\b"#

    /// Reads one sentence. The rules file explains the steps, and their order
    /// is the point: whatever is not a closing is taken out first, so what is
    /// left can be believed.
    private func read(_ sentence: String, postedAt: Date, schoolId: String,
                      _ cfg: Rules.AlertRules) -> [Said] {
        var low = Self.plain(sentence)
        if cfg.reject.contains(where: { low.contains($0) }) { return [] }

        var said: [Said] = []
        low = cut(low, cfg.strip, " ")

        if let back = re(cfg.resumes)?.firstMatch(in: low, range: NSRange(location: 0, length: (low as NSString).length)) {
            let ns = low as NSString
            let runs = dayRuns(ns.substring(from: back.range.location), postedAt: postedAt)
            if let first = runs.first, found(low, Self.schoolWord) {
                said.append(Said(kind: "open", days: first.days, undo: true))
            }
            low = ns.substring(to: back.range.location)
        }

        low = cut(low, cfg.things, " thing ")
        low = cut(low, [cfg.thingAt], " thing ")
        let aboutThing = low.contains("thing")

        // On the district's own feed, a closing that names one school or one
        // level is not everybody's, and there is no telling whose parent is
        // reading.
        let level = schoolId.isEmpty && found(low, cfg.someSchools)
        let single = schoolId.isEmpty && !found(low, #"\b(schools|districts?)\b"#)
            && ((level && found(low, #"\bschool\b"#)) || found(sentence, cfg.oneSchool))
        let maybe = found(low, cfg.maybe)

        struct Hit { var kind: String; var at: Int; var end: Int; var text: String; var undo: Bool }
        let ns = low as NSString
        var hits: [Hit] = []
        func look(_ kind: String, _ patterns: [String], undo: Bool) {
            for p in patterns {
                guard let r = re(p) else { continue }
                for m in r.matches(in: low, range: NSRange(location: 0, length: ns.length)) {
                    let at = m.range.location, end = at + m.range.length
                    if end == at { continue }
                    if hits.contains(where: { at < $0.end && $0.at < end }) { continue }
                    let text = ns.substring(with: m.range)
                    // "Bus 12 is on a two-hour delay": the delay is the bus's.
                    if aboutThing, kind != "closed", !found(low, Self.schoolWord),
                       !found(text, Self.schoolDelay) { continue }
                    hits.append(Hit(kind: kind, at: at, end: end, text: text, undo: undo))
                }
            }
        }
        look("open", cfg.notClosed, undo: true)
        look("check", cfg.calledOff, undo: true)
        for kind in ["closed", "delayed_opening", "early_dismissal"] {
            look(kind, cfg.kinds[kind] ?? [], undo: false)
        }
        if hits.isEmpty { look("open", cfg.open, undo: true) }
        if hits.isEmpty && !aboutThing { look("check", cfg.kinds["check"] ?? [], undo: false) }

        // "Not closed, but on a two-hour delay" is a delay.
        if hits.contains(where: { !$0.undo }) { hits = hits.filter { !$0.undo } }
        hits.sort { $0.at < $1.at }

        for (i, h) in hits.enumerated() {
            let from = i > 0 ? hits[i - 1].end : 0
            let next = i + 1 < hits.count ? hits[i + 1].at : ns.length
            let near = daysNear(
                before: ns.substring(with: NSRange(location: from, length: h.end - from)),
                after: ns.substring(with: NSRange(location: h.end, length: next - h.end)),
                postedAt: postedAt)
            let unsure = maybe || single
                || (level && (h.kind == "closed" || h.kind == "open" || found(low, cfg.forSome)))
            if h.kind == "open" && (unsure || near.until) { continue }
            let kind = (unsure || near.until) ? "check" : h.kind
            if near.days.isEmpty && h.kind != "open"
                && (h.undo || kind == "check" || ns.length > 100 || !found(h.text, cfg.undated)) { continue }
            said.append(Said(kind: kind, days: near.days, undo: h.undo))
        }
        return said
    }

    /// Extracts the operational alerts in one live-feed post body.
    ///
    /// Pass `schoolId` when the post came from one school's own feed.
    func alerts(inStatus status: String, postedAt: Date, schoolId: String = "") -> [RawAlert] {
        guard let cfg = rules.alerts else { return [] }
        let text = Self.htmlToText(status)
        guard !text.isEmpty else { return [] }

        let postedDay = calendar.startOfDay(for: postedAt)
        // A weather post always means today or tomorrow. The lead window
        // stops a save-the-date note from overriding the calendar.
        func inReach(_ d: Date) -> Bool {
            let lead = days(from: postedDay, to: d)
            return lead >= -1 && lead <= cfg.maxLeadDays
        }

        var out: [RawAlert] = []
        var undated = false, openSaid = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.count >= 8 else { continue }
            for sentence in Self.sentences(of: line) {
                for r in read(sentence, postedAt: postedDay, schoolId: schoolId, cfg) {
                    if r.days.isEmpty {
                        if r.kind == "open" { openSaid = true } else { undated = true }
                    }
                    for d in r.days where inReach(d) {
                        out.append(RawAlert(kind: r.kind, date: d, line: line, undo: r.undo))
                    }
                }
            }
        }

        // "SCHOOLS CLOSED", and no day anywhere near it. Use the one other day
        // the post names, or else today and tomorrow, and leave it to the
        // parent.
        if undated && out.isEmpty {
            let all = dayRuns(Self.plain(text), postedAt: postedDay).map { $0.days }
            let named = all.first { run in run.contains { $0 > postedDay && inReach($0) } }
            // "Spring Break is March 22-26. Schools will be closed that week."
            let later = named == nil && all.contains { run in (run.first ?? postedDay) > postedDay }
            var line = text.replacingOccurrences(of: "\\s*\\n\\s*", with: " ", options: .regularExpression)
            if line.count > 300 { line = String(line.prefix(297)) + "..." }
            out = (named ?? (later ? [] : [postedDay, add(1, to: postedDay)]))
                .map { RawAlert(kind: "check", date: $0, line: line) }
        }

        // "The delay for tomorrow is cancelled. Schools will open on time."
        if openSaid {
            for i in out.indices where out[i].kind == "check" && out[i].undo { out[i].kind = "open" }
        }

        // One post, one verdict a day. Something definite beats "back to
        // normal", which beats "not decided" - unless nothing was taken back.
        func weigh(_ a: RawAlert) -> Int {
            switch a.kind {
            case "closed", "delayed_opening", "early_dismissal": return 3
            case "check": return a.undo ? 0 : 2
            case "open":  return 1
            default:      return 0
            }
        }
        var seen = Set<String>()
        return out.filter { a in
            let day = AnswerEngine.iso(a.date)
            if out.contains(where: { AnswerEngine.iso($0.date) == day && weigh($0) > weigh(a) }) { return false }
            return seen.insert(a.kind + day).inserted
        }
    }

    // MARK: - Which day

    private func add(_ n: Int, to d: Date) -> Date {
        calendar.date(byAdding: .day, value: n, to: d) ?? d
    }

    private func days(from a: Date, to b: Date) -> Int {
        calendar.dateComponents([.day], from: a, to: b).day ?? 0
    }

    /// The days a closing is about: the first ones named after it, or the
    /// last ones before it. "January 25 - schools will be closed tomorrow" is
    /// about the 26th; "Thursday, October 2, all schools will be closed" has
    /// nothing after it. `until` marks "closed through Friday", which leaves
    /// the days in between to be inferred, so nothing is claimed about them.
    private func daysNear(before: String, after: String, postedAt: Date) -> (days: [Date], until: Bool) {
        let b = dayRuns(before, postedAt: postedAt), a = dayRuns(after, postedAt: postedAt)
        let gap = a.first.map { (after as NSString).substring(to: $0.at) } ?? ""
        let elsewhere = found(gap, #"\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|by|held|and (the|our|all))\b"#)
        if let first = a.first, let last = first.days.last, !elsewhere || b.isEmpty {
            if found(gap, #"\b(until|till|through|thru)( on)?\s*$"#) {
                var span: [Date] = []
                var d = postedAt
                while d <= last && span.count < 15 { span.append(d); d = add(1, to: d) }
                return (span, true)
            }
            return (first.days, false)
        }
        return (b.last?.days ?? [], false)
    }

    /// Every day, or joined-up list of days, a piece of text names, in order.
    /// "Thursday, November 5, and Friday, November 6" is one run of two days;
    /// so are "January 26-27" and "Monday and Tuesday".
    ///
    /// Tolerates the district's real punctuation: "Monday, January, 26."
    private func dayRuns(_ low: String, postedAt: Date) -> [(at: Int, days: [Date])] {
        guard let marksRe = re(dayPattern) else { return [] }
        let ns = low as NSString
        func group(_ m: NSTextCheckingResult, _ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }

        struct Mark { var at: Int; var end: Int; var date: Date; var sort: String; var span = false }
        var marks: [Mark] = []
        var pos = 0
        while pos <= ns.length,
              let m = marksRe.firstMatch(in: low, range: NSRange(location: pos, length: ns.length - pos)) {
            let end = m.range.location + m.range.length
            pos = end
            var date: Date?
            var sort = "date"
            var month: Int?
            var year: Int?
            if let name = group(m, 1) {
                month = rules.months[name]
                year = group(m, 3).flatMap { Int($0) }
                date = engine.resolveMonthDay(month: month ?? 0, day: Int(group(m, 2) ?? "") ?? 0,
                                              year: year, today: postedAt)
            } else if let mo = group(m, 4) {
                year = group(m, 6).flatMap { y in Int(y).map { y.count < 3 ? $0 + 2000 : $0 } }
                date = engine.resolveMonthDay(month: Int(mo) ?? 0, day: Int(group(m, 5) ?? "") ?? 0,
                                              year: year, today: postedAt)
                // "grades 9-12" and "from 12-1" are not dates.
                if let d = date, year == nil, abs(days(from: postedAt, to: d)) > 14 { date = nil }
            } else if let name = group(m, 8) {
                sort = "weekday"
                date = group(m, 7) == "last"
                    ? add(-7, to: postedAt)
                    : engine.nextWeekday(from: postedAt, weekday: rules.weekdays[name] ?? 0,
                                         strictlyAfter: group(m, 7) == "next")
            } else {
                sort = "word"
                switch group(m, 9) {
                case "tomorrow":  date = add(1, to: postedAt)
                case "yesterday": date = add(-2, to: postedAt)
                default:          date = postedAt
                }
            }
            guard let d = date else { continue }
            marks.append(Mark(at: m.range.location, end: end, date: d, sort: sort))

            // "January 26-28", "January 26 and 27"
            if let month,
               let tail = re(Self.tailPattern)?.firstMatch(in: ns.substring(from: end),
                                                           range: NSRange(location: 0, length: ns.length - end)) {
                let rest = ns.substring(from: end) as NSString
                if let d2 = engine.resolveMonthDay(month: month, day: Int(rest.substring(with: tail.range(at: 2))) ?? 0,
                                                   year: year, today: postedAt), d2 > d {
                    let joint = rest.substring(with: tail.range(at: 1))
                    pos = end + tail.range.length
                    marks.append(Mark(at: end, end: pos, date: d2, sort: "number",
                                      span: !joint.contains("and") && !joint.contains("&")))
                }
            }
        }

        struct Item { var date: Date; var sort: String; var span: Bool }
        var runs: [(at: Int, items: [Item])] = []
        for (i, k) in marks.enumerated() {
            guard i > 0, let last = runs.last?.items.last else {
                runs.append((k.at, [Item(date: k.date, sort: k.sort, span: false)]))
                continue
            }
            let r = runs.count - 1, n = runs[r].items.count - 1
            let from = marks[i - 1].end
            let gap = ns.substring(with: NSRange(location: from, length: k.at - from))
            if k.sort == "number" {
                runs[r].items.append(Item(date: k.date, sort: "date", span: k.span))
            } else if k.sort != last.sort && found(gap, #"^[\s,.():\u2013\u2014-]*$"#) {
                // "tomorrow, Tuesday, January 26" is one day said three ways,
                // and the written-out date is the one to go by.
                if k.sort == "date" {
                    runs[r].items[n].date = k.date
                    runs[r].items[n].sort = "date"
                }
            } else if found(gap, #"^\s*(-|\u2013|\u2014|to|through|thru)\s*$"#) {
                runs[r].items.append(Item(date: k.date, sort: k.sort, span: true))
            } else if found(gap, #"^(\s*\([^)]*\))?[\s,]*(and|or|&|/|,)\s*(on\s+)?$"#) {
                runs[r].items.append(Item(date: k.date, sort: k.sort, span: false))
            } else {
                runs.append((k.at, [Item(date: k.date, sort: k.sort, span: false)]))
            }
        }

        return runs.map { run -> (at: Int, days: [Date]) in
            var list: [Date] = []
            for it in run.items {
                if it.span, let start = list.last {
                    var d = add(1, to: start)
                    while d < it.date && list.count < 15 { list.append(d); d = add(1, to: d) }
                }
                list.append(it.date)
            }
            return (run.at, list)
        }
    }

    private static let tailPattern =
        #"^\s*(-|\u2013|\u2014|to\b|through\b|thru\b|,?\s*and\b|&)\s*(\d{1,2})(?:st|nd|rd|th)?(?!\d|[:/.]\d|\s*-?\s*(?:am|pm|a\.m|p\.m|hours?|hrs?|min|day|noon)\b)"#

    private static func makeDayPattern(_ rules: Rules) -> String {
        func alt(_ names: [String]) -> String {
            names.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
                .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        // "sat" and "sun" are ordinary words, and there is no school then anyway.
        let weekdays = alt(rules.weekdays.keys.filter { $0 != "sat" && $0 != "sun" })
        let months = alt(Array(rules.months.keys))
        return "\\b(\(months))\\.?\\s*,?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?(?![0-9])"
            + "|\\b(\\d{1,2})[/.\\-](\\d{1,2})(?:[/.\\-](\\d{2,4}))?(?![0-9])"
            + "|\\b(?:(last|next)\\s+)?(\(weekdays))\\b"
            + "|\\b(tomorrow|today|this morning|this afternoon|yesterday)\\b"
    }

    // MARK: - Whole feed

    /// Parses a `/live_feeds` response body into merged alerts.
    ///
    /// Pass `schoolId` when reading one school's own feed: those alerts apply
    /// only to that school.
    func alerts(inFeed data: Data, schoolId: String = "", now: Date = Date()) -> [ClosingAlert] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let posts = root["live_feeds"] as? [[String: Any]] else { return [] }

        let freshDays = rules.alerts?.freshDays ?? 14
        guard let cutoff = calendar.date(byAdding: .day, value: -freshDays, to: now) else { return [] }

        var found: [ClosingAlert] = []
        for post in posts {
            let status = post["status"] as? String ?? ""
            let pubRaw = (post["publishing_at"] as? String) ?? (post["formatted_date"] as? String) ?? ""
            guard let posted = Self.parseFeedDate(pubRaw), posted >= cutoff else { continue }

            let id: String
            if let n = post["id"] as? Int { id = String(n) }
            else { id = (post["id"] as? String) ?? UUID().uuidString }

            for a in alerts(inStatus: status, postedAt: posted, schoolId: schoolId) {
                found.append(ClosingAlert(
                    id: "\(id)-\(a.kind)-\(AnswerEngine.iso(a.date))",
                    kind: a.kind,
                    date: AnswerEngine.iso(a.date),
                    postedAt: ISO8601DateFormatter().string(from: posted),
                    text: a.line,
                    author: post["author_name"] as? String ?? "",
                    scope: schoolId.isEmpty ? "district" : "school",
                    schoolId: schoolId.isEmpty ? nil : schoolId,
                    undo: a.undo ? true : nil
                ))
            }
        }
        return Self.merge(found)
    }

    /// Closings this phone already showed that a fresh read of the feed should
    /// not drop. A feed hands over its newest posts only, so a closing can
    /// slide off the end while it still stands. One that should be there and
    /// is not was taken down, and goes.
    static func stillStanding(_ saved: [ClosingAlert], inFeed data: Data) -> [ClosingAlert] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let posts = root?["live_feeds"] as? [[String: Any]] ?? []
        let times = posts.compactMap { post in
            parseFeedDate((post["publishing_at"] as? String) ?? (post["formatted_date"] as? String) ?? "")
        }
        guard let oldest = times.min() else { return saved }
        return saved.filter { ($0.postedDate ?? .distantPast) < oldest }
    }

    /// The rest of the feed.
    ///
    /// Everything that was not a closing: the board meeting that moved, the
    /// concert, the deadline. Mirrors
    /// AlertParser.prototype.announcementsFromFeed in web/engine.js and
    /// Get-AnnouncementsFromFeed in engine/Alerts.ps1.
    ///
    /// - Parameter alertPostIds: ids of posts that already produced a closing
    ///   alert. Those are shown by the alert banner, in stronger words and
    ///   with the date worked out, so repeating them here would be the app
    ///   saying the same thing twice.
    func announcements(inFeed data: Data, schoolId: String = "",
                       alertPostIds: [String] = [], now: Date = Date()) -> [Announcement] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let posts = root["live_feeds"] as? [[String: Any]] else { return [] }

        let covered = Set(alertPostIds)
        let keepDays = rules.alerts?.announcementDays ?? 120
        let most = rules.alerts?.announcementCount ?? 20
        let today = calendar.startOfDay(for: now)

        var out: [Announcement] = []
        for post in posts {
            let id: String
            if let n = post["id"] as? Int { id = String(n) }
            else { id = (post["id"] as? String) ?? "" }
            if covered.contains(id) { continue }

            let pubRaw = (post["publishing_at"] as? String) ?? (post["formatted_date"] as? String) ?? ""
            guard let posted = Self.parseFeedDate(pubRaw) else { continue }
            let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: posted), to: today).day ?? 0
            if age > keepDays || age < -1 { continue }

            let body = Self.cleanAnnouncement(Self.htmlToText(post["status"] as? String ?? ""))
            if body.count < 15 { continue }
            let text = body.count > 600 ? String(body.prefix(597)) + "..." : body

            out.append(Announcement(
                id: id,
                date: AnswerEngine.iso(posted),
                postedAt: ISO8601DateFormatter().string(from: posted),
                title: Self.announcementTitle(body),
                text: text,
                author: post["author_name"] as? String ?? "",
                schoolId: schoolId))
        }
        out.sort { $0.date > $1.date }
        return Array(out.prefix(most))
    }

    /// Strips the masthead districts paste at the top of every post.
    ///
    /// Edison's read "Edison Township Public Schools", then a blank line,
    /// then the date, then a blank line, then the actual news. Left in, every
    /// announcement would open with the same two lines.
    static func cleanAnnouncement(_ text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        while lines.count > 1 {
            let first = lines[0]
            let isDate = first.range(of: #"^[A-Z][a-z]+ \d{1,2}, \d{4}$"#, options: .regularExpression) != nil
                || first.range(of: #"^\d{1,2}/\d{1,2}/\d{2,4}$"#, options: .regularExpression) != nil
            let isMasthead = first.count < 60 && first.range(
                of: #"(public schools|school district|township schools)$"#,
                options: [.regularExpression, .caseInsensitive]) != nil
            if isDate || isMasthead { lines.removeFirst(); continue }
            break
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let abbreviated =
        #"\b(mr|mrs|ms|dr|st|jr|sr|vs|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|a\.m|p\.m)$"#

    /// The first sentence, or the first line, whichever is shorter.
    static func announcementTitle(_ body: String) -> String {
        let firstLine = body.split(separator: "\n", omittingEmptySubsequences: false)
            .first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        var t = firstLine
        var from = firstLine.startIndex
        while let r = firstLine.range(of: #"[.!?](?=\s|$)"#, options: .regularExpression,
                                      range: from..<firstLine.endIndex) {
            from = r.upperBound
            let at = firstLine.distance(from: firstLine.startIndex, to: r.lowerBound)
            if at < 15 { continue }
            if at > 110 { break }
            // "Mr. Lee", "Dec. 17" and "7 p.m." do not end a sentence.
            let before = String(firstLine[..<r.lowerBound])
            if firstLine[r] == ".", before.range(of: abbreviated, options: [.regularExpression, .caseInsensitive]) != nil { continue }
            t = String(firstLine[..<r.upperBound])
            break
        }
        return t.count > 110 ? String(t.prefix(107)) + "..." : t
    }

    /// One alert per (school, kind, date), keeping the most recently posted
    /// wording — then drops any school alert that merely repeats a district
    /// one. Every school republishes the district's closing posts verbatim,
    /// so without this a district snow day shows up 21 times.
    ///
    /// A later "open after all" or "the delay is cancelled" from the same feed
    /// replaces what that feed said about the day before. Only the same feed:
    /// a school reposting an old "schools are open" must not undo a district
    /// closing. `was` and `wasText` remember what was replaced, so the change
    /// can be shown, and so a school's copy of the old post goes with it.
    static func merge(_ alerts: [ClosingAlert]) -> [ClosingAlert] {
        var best: [String: ClosingAlert] = [:]
        for a in alerts {
            let key = "\(a.schoolId ?? "")|\(a.kind)|\(a.date)"
            if let existing = best[key] {
                let lhs = a.postedDate ?? .distantPast
                let rhs = existing.postedDate ?? .distantPast
                if lhs <= rhs { continue }
            }
            best[key] = a
        }

        func posted(_ a: ClosingAlert) -> Date { a.postedDate ?? .distantPast }
        var all = best.values.sorted { posted($0) < posted($1) }
        for u in all where u.undo == true {
            let feed = u.schoolId ?? "", at = posted(u)
            let old = all.filter { a in
                guard a.date == u.date, (a.schoolId ?? "") == feed, posted(a) < at else { return false }
                return u.kind == "open" || a.kind != "closed"
            }
            guard !old.isEmpty else { continue }
            let lost = old.filter { $0.kind != "open" }.max { $0.rank < $1.rank }
            let was = lost?.kind ?? old.first?.was
            if u.was == nil, was != nil, let i = all.firstIndex(of: u) {
                all[i].was = was
                all[i].wasText = lost?.text ?? old.first?.wasText
            }
            all.removeAll { old.contains($0) }
        }
        func bare(_ s: String?) -> String { (s ?? "").lowercased().filter { $0.isLetter || $0.isNumber } }
        let undone = all.filter { ($0.schoolId ?? "").isEmpty && $0.was != nil }
        all.removeAll { a in
            !(a.schoolId ?? "").isEmpty && undone.contains {
                $0.date == a.date && $0.was == a.kind && bare($0.wasText) == bare(a.text)
            }
        }

        let districtKeys = Set(all
            .filter { ($0.schoolId ?? "").isEmpty }
            .map { "\($0.kind)|\($0.date)" })

        return all
            .filter { a in
                guard let sid = a.schoolId, !sid.isEmpty else { return true }
                return !districtKeys.contains("\(a.kind)|\(a.date)")
            }
            .sorted { $0.date > $1.date }
    }

    // MARK: - Helpers

    static func parseFeedDate(_ s: String) -> Date? {
        if let d = ISO8601DateFormatter.withFractionalSeconds.date(from: s) { return d }
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        // "2026-02-23 14:16:59" — the feed's formatted_date fallback.
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "America/New_York")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: s)
    }

    /// Live-feed bodies are small HTML fragments, mostly <br> and <p>.
    static func htmlToText(_ html: String) -> String {
        var t = html
        t = t.replacingOccurrences(of: "(?is)<(script|style)\\b[^>]*>.*?</\\1>", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?is)<br\\s*/?>", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?is)</(p|div|li|tr|h[1-6])>", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?s)<[^>]+>", with: " ", options: .regularExpression)
        t = decodeEntities(t)
        t = t.replacingOccurrences(of: "[\\u00a0\\u200b]", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^[ \\t]+|[ \\t]+$", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "(\r?\n){2,}", with: "\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ s: String) -> String {
        var t = s
        let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
                   "&#39;": "'", "&apos;": "'", "&nbsp;": " ", "&rsquo;": "\u{2019}",
                   "&lsquo;": "\u{2018}", "&ldquo;": "\u{201c}", "&rdquo;": "\u{201d}",
                   "&ndash;": "\u{2013}", "&mdash;": "\u{2014}", "&hellip;": "…"]
        for (k, v) in map { t = t.replacingOccurrences(of: k, with: v) }
        return t
    }

    /// A minimal pack, only so date helpers on AnswerEngine can be reused
    /// without a real one loaded.
    static let emptyPack = KnowledgePack(
        schemaVersion: 1, generatedAt: "",
        district: .init(name: "", url: "", phone: "", address: "", timeZone: "America/New_York"),
        schools: [], bells: [], calendar: [], facts: [], contacts: [],
        alertFeedUrl: nil, schoolFeedUrls: nil, alerts: nil
    )
}
