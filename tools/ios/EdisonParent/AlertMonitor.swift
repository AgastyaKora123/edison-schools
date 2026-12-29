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

    /// The words of the district's own name.
    private let ours: Set<String>
    /// Finds one of the district's schools in a post.
    private let schoolNames: NSRegularExpression?
    /// What each school is called, by its id.
    private let bySchool: [String: [String]]
    private let levels: [String: String]

    /// - Parameter pack: whose posts these are. A school named in one, or
    ///   another district, is told apart by it.
    init(rules: Rules, timeZone: String = "America/New_York", of whose: KnowledgePack? = nil) {
        self.rules = rules
        (self.ours, self.schoolNames, self.bySchool) = Self.names(in: whose)
        self.levels = Dictionary((whose?.schools ?? []).filter { ["elementary", "middle", "high"].contains($0.level) }.map { ($0.id, $0.level) },
                                 uniquingKeysWith: { a, _ in a })
        var pack = Self.emptyPack
        pack.district.timeZone = timeZone
        self.engine = AnswerEngine(pack: pack, rules: rules)
        self.dayPattern = Self.makeDayPattern(rules)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: timeZone) ?? TimeZone(identifier: "America/New_York")!
        cal.locale = Locale(identifier: "en_US")
        self.calendar = cal
    }

    private static let commonName = #"^(the|of|at|and|school|schools|district|public|township|twp|city|county|town|borough|regional|community|central|unified|independent|consolidated|area|isd|cisd|usd|cusd|sd|high|middle|elementary|primary|intermediate|junior|senior|secondary|academy|preschool|early|learning|childhood|center|campus|charter|magnet|north|south|east|west|new|day|alternative|success|online|virtual)$"#

    private static func isCommon(_ word: String) -> Bool { word.range(of: commonName, options: .regularExpression) != nil }

    /// The names to look for in a post. Mirrors namesIn in web/engine.js.
    private static func names(in pack: KnowledgePack?) -> (Set<String>, NSRegularExpression?, [String: [String]]) {
        guard let pack else { return ([], nil, [:]) }
        func words(_ s: String) -> [String] {
            plain(s).replacingOccurrences(of: "[^a-z0-9\\u00c0-\\u024f' ]+", with: " ", options: .regularExpression)
                .split(separator: " ").map(String.init)
        }
        let ours = Set(words(pack.district.name))
        // "Township" is in our name, and in "Piscataway Township Schools".
        let special = ours.filter { !isCommon($0) }, mine = special.isEmpty ? ours : special
        var found = Set<String>(), bySchool: [String: [String]] = [:]
        for s in pack.schools {
            bySchool[s.id] = []
            for n in [s.name, s.shortName] + s.aliases {
                var all = words(n)
                let full = all.joined(separator: " ").replacingOccurrences(of: " schools?$", with: "", options: .regularExpression)
                if full.count > 2 { bySchool[s.id]?.append(full) }
                while let last = all.last, last == "jr" || isCommon(last) { all.removeLast() }
                let own = all.filter { !isCommon($0) && !ours.contains($0) }, name = all.joined(separator: " ")
                if !own.isEmpty, name.count > 2, Int(all.joined()) == nil { found.insert(name); bySchool[s.id]?.append(name) }
            }
        }
        guard !found.isEmpty else { return (mine, nil, bySchool) }
        let alt = found.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return (mine, try? NSRegularExpression(pattern: "(?:^|[^a-z0-9'])(?:\(alt))" +
            #"(?![a-z0-9]|'s|s'| (?:and \w+'s|jr|day|birthday|holiday|ave|avenue|street|st|road|rd|drive|lane|highway|boulevard|blvd|turnpike|pike|county|library|hospital)(?![a-z]))"#), bySchool)
    }

    private func namesASchool(_ s: String) -> Bool {
        schoolNames?.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// Whether a sentence on the district's own feed names one of its schools.
    private func namesOne(_ sentence: String, _ low: String, _ cfg: Rules.AlertRules) -> Bool {
        if found(sentence, cfg.named ?? "") { return true }
        return namesASchool(Self.nameText(low))
    }

    private static let levelWord = try! NSRegularExpression(pattern: #"\b(elementary|middle|high)\b(?=\s+(?:schools?|students|and|or|levels?)\b)"#)
    private static let gradeSpan = try! NSRegularExpression(pattern: #"\bgrades?\s+(k|\d{1,2})\s*(?:-|\u2013|to|through)\s*(\d{1,2})\b"#)

    /// Whether a sentence on one school's feed is about others, and not about
    /// it.
    private func namesElse(_ sentence: String, _ low: String, _ schoolId: String, _ cfg: Rules.AlertRules) -> Bool {
        let t = " \(Self.nameText(low)) "
        guard let own = bySchool[schoolId], !own.contains(where: { t.contains(" \($0) ") }) else { return false }
        // "No school at the high school tomorrow", from an elementary school.
        if let level = levels[schoolId], !found(low, cfg.everyone ?? "$^") {
            let ns = low as NSString, all = NSRange(location: 0, length: ns.length)
            var said: [String] = []
            for m in Self.levelWord.matches(in: low, range: all) { said.append(ns.substring(with: m.range(at: 1))) }
            for m in Self.gradeSpan.matches(in: low, range: all) {
                let from = Int(ns.substring(with: m.range(at: 1))) ?? 0, to = Int(ns.substring(with: m.range(at: 2))) ?? 0
                if from <= 5 { said.append("elementary") }
                if from <= 8 && to >= 6 { said.append("middle") }
                if to >= 9 { said.append("high") }
            }
            if !said.isEmpty && !said.contains(level) || found(low, #"\b(?:seniors|juniors|sophomores|freshmen)\b"#) { return true }
        }
        // "Edison High School", in Edison: only the whole name tells.
        if bySchool.values.contains(where: { $0.contains { $0.contains(" ") && t.contains(" \($0) ") } }) { return true }
        return namesASchool(t) || found(sentence, cfg.oneSchool ?? "$^") || found(sentence, cfg.named ?? "$^")
    }

    /// Not the man the holiday is for: "in honor of Dr. Martin Luther King".
    private static func nameText(_ low: String) -> String {
        low.replacingOccurrences(of: "[.,;:()\"]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\b(honor of|honoring|observance of|observing|memory of|birthday of|celebrat\w+|dr) (?:the )?(?:dr )?(?=\S)"#,
                                  with: "$1x", options: .regularExpression)
    }

    /// Whether it is about another district's schools: "Woodbridge schools are
    /// closed".
    private func namesOther(_ sentence: String, _ cfg: Rules.AlertRules) -> Bool {
        guard !ours.isEmpty, let r = re(cfg.otherDistrict ?? "") , cfg.otherDistrict != nil else { return false }
        let ns = sentence as NSString
        return r.matches(in: sentence, range: NSRange(location: 0, length: ns.length)).contains { m in
            let words = Self.plain(ns.substring(with: m.range(at: 1))).split(separator: " ").map(String.init)
            return !words.allSatisfy(Self.isCommon) && !words.contains { ours.contains($0) } && !namesASchool(words.joined(separator: " "))
        }
    }

    // MARK: - One post

    struct RawAlert {
        var kind: String
        var date: Date
        var line: String
        /// Takes back something announced earlier: "open after all".
        var undo = false
        /// See ClosingAlert.
        var about: String? = nil
        var weak = false
        var ongoing = false
        /// See Said.
        var extra = false
        /// See ClosingAlert.
        var again = false
        /// See Said.
        var like: String? = nil
        /// Which sentence it came from, and whether that speaks of a closing.
        var at = -1
        var shut = false
        /// See Said.
        var net = false
    }

    /// What one sentence says about whether there is school. No `days` means
    /// it announces a closing without saying which day.
    private struct Said {
        var kind: String
        var days: [Date]
        var undo: Bool
        var about: String? = nil
        var ongoing = false
        /// What the words were about, whatever was made of them.
        var like: String? = nil
        /// A day off that becomes a school day, and not school starting again.
        var extra = false
        /// See ClosingAlert.
        var again = false
        /// "The two-hour delay has been cancelled", and no day in it.
        var back = false
        /// Read from no more than a word or two and a day. See Rules `hint`.
        var net = false
    }

    /// Lower case, straight quotes, single spaces: what the patterns expect.
    static func plain(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "[\u{2018}\u{2019}\u{02bc}]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: #"\b([ap])\.\s?m\b\.?"#, with: "$1m", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "Jan. 26", "Mr. Lee" and "5 p.m." do not end a sentence.
    static func sentences(of line: String) -> [String] {
        line.replacingOccurrences(of: #"(?i)\b([js]r)\.(?=\s+(?:elementary|middle|high|school|day|memorial|birthday|holiday)\b)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(
                of: #"(?i)\b(mr|mrs|ms|dr|st|vs|jan|feb|mar|apr|jun|jul|aug|sept|sep|oct|nov|dec|mon|tues|tue|wed|thurs|thu|fri|hrs?|a\.m|p\.m)\.(?=\s)"#,
                with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\b([A-Z])\.(?=\s+[A-Z][a-z])"#, with: "$1", options: .regularExpression)   // "J.P. Stevens"
            // A question keeps its mark: it announces nothing.
            .replacingOccurrences(of: #"\?+(?=\s|$)"#, with: "?.", options: .regularExpression)
            .replacingOccurrences(of: #"[.!;\u2022]+(?:\s+|$)"#, with: "\n", options: .regularExpression)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// "Schools will close at 1 p.m. today" is an early dismissal, and
    /// "buildings will be closed by 4 p.m." is after school. Neither is a day
    /// off.
    private func closingHours(_ text: String) -> String {
        let low = text.replacingOccurrences(of: #"\bearly\s+clos(?:ing|ure)\b(?!\s+(?:procedur|polic|plan))"#, with: "early dismissal", options: .regularExpression)
        guard let r = re(Self.closingHour) else { return low }
        let ns = low as NSString
        var out = "", from = 0
        for m in r.matches(in: low, range: NSRange(location: 0, length: ns.length)) {
            func group(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
            let words = group(1) ?? "", hour = group(2) ?? "", half = group(4) ?? ""
            var h = hour == "noon" ? 12 : Int(hour) ?? 0
            if half == "pm" && h < 12 { h += 12 } else if half != "am" && h < 8 { h += 12 }
            var new = ns.substring(with: m.range)              // "closed as of 6 a.m."
            if h >= 10 && h <= 23 {
                let before = ns.substring(to: m.range.location)
                let office = found(before, #"\boffices?\b[^.;,]{0,20}$"#) && !found(before, #"\b(?:schools|classes|students|buildings)\b|\bschool\b(?!\s+offices?)"#)
                if !closesSchool(before) || h >= 15 || office || (low.contains("thing") && isThings(low, m.range.location, m.range.location + m.range.length)) {
                    new = "thing " + words
                } else {
                    new = "early dismissal \(words)at \(hour)\(group(3).map { ":" + $0 } ?? "")\(half == "am" || half == "pm" ? " " + half : "")"
                }
            }
            out += ns.substring(with: NSRange(location: from, length: m.range.location - from)) + new
            from = m.range.location + m.range.length
        }
        return out + ns.substring(from: from)
    }

    /// Whether what "closes tomorrow at noon" is school: "All schools will",
    /// "we are", nothing at all. "The PTO raffle closes" and "the form will
    /// close" are about something else.
    private func closesSchool(_ head: String) -> Bool {
        let part = head.replacingOccurrences(of: #"[,:;]\s|\b(?:and|but|so|that|because)\s"#, with: "\n", options: .regularExpression).components(separatedBy: "\n").last ?? ""
        let words = part.replacingOccurrences(of: "[^a-z' ]+", with: " ", options: .regularExpression).split(separator: " ").map(String.init).filter {
            !found($0, #"^(?:will|be|is|are|was|also|now|both|all|on|to|today|tomorrow|this|next|(?:mon|tues|wednes|thurs|fri)day|(?:mon|tue|tues|wed|thu|thur|thurs|fri)|jan\w*|feb\w*|mar|march|apr\w*|may|june?|sept?\w*|oct\w*|nov\w*|dec\w*|reminder|update|early|then|please|note|st|nd|rd|th)$"#)
        }
        guard let last = words.last, !found(part, #"\b(?:schools|districts?|we|classes|students)\b"#) else { return true }
        return found(last, #"^(?:school|buildings?|campus(?:es)?|offices?|everyone|elementary|middle|high|preschools?|academy|isd)$"#)
            || namesASchool(" " + words.suffix(4).joined(separator: " "))
    }

    private static let closingHour = #"\bclos(?:e|es|ed|ing)\s+((?:(?:for|the|day|today|tomorrow|this|afternoon|early|on|mon(?:day)?|tues?(?:day)?|wed(?:nesday)?|thu(?:rs(?:day)?)?|fri(?:day)?|january|february|march|april|may|june|september|october|november|december|\d{1,2}(?:st|nd|rd|th)?)\b,?\s+)*)(?:(?:beginning|starting|effective)\s+)?(?:at|by|after|as\s+of|beginning|starting)\s+(noon|\d{1,2})(?::(\d\d))?(?!\d|/|st\b|nd\b|rd\b|th\b)(?:\s*(am|pm|o'clock)\b)?"#

    /// "Edison Schools / CLOSED / Tuesday, January 12", in three lines, is one
    /// sentence.
    static func joinClosed(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)([^\n.!?]*[a-z][^\n.!?]*)\n\s*((?:(?:will be|are|is)\s+)?closed)(?=\W*(?:\n|$))"#, with: "$1 $2", options: .regularExpression)
            // "Status: CLOSED / Date: Tuesday, January 12"
            .replacingOccurrences(of: #"(?i)\bstatus:[ \t]*([^\n:]*\b(?:clos|delay|dismiss|early|late)[^\n:]*)\n\s*date:[ \t]*"#, with: "Schools $1 ", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\bdate:[ \t]*([^\n]*\d)[ \t]*\n\s*status:[ \t]*(?=[^\n]*\b(?:clos|delay|dismiss|early|late))"#, with: "$1: Schools ", options: .regularExpression)
            // "DELAYED OPENING / Tuesday, February 2", at the top of a post.
            .replacingOccurrences(of: #"(?i)^(?![^\n]{0,60}\b(?:january|february|march|april|may|june|september|october|november|december)\s+\d)((?:[^\n]{0,60}\n\s*)?[^\n\d]{0,20}\b(?:delayed\s+opening|late\s+start|hour\s+delay|early\s+dismissal)[\s!:]*)\n\s*((?:(?:mon|tues|wednes|thurs|fri)day,?\s+)?(?:january|february|march|april|may|june|september|october|november|december)\s+\d{1,2}(?:,\s*\d{4})?\s*(?:\n|$))"#, with: "$1 $2", options: .regularExpression)
            // "February 15 was scheduled as a holiday. It will now be a school day."
            .replacingOccurrences(of: #"(?i)\b((?:was|were|had been)\s[^\n.!?]{0,60}?\b(?:holiday|day off|break))[.!]\s+(?:it|this|(?:that|this) day)(?=\s+(?:will|is)\s[^\n.!?]{0,40}?\bschool day\b)"#, with: "$1 and", options: .regularExpression)
            // Not in a list of dates, where the next line has news of its own.
            .replacingOccurrences(of: #"(?i)(^|\n)(?![^\n]*?(?:\b(?:mon|tues|wednes|thurs|fri)day\b|\b(?:jan|feb|mar|apr|may|june?|sept?|oct|nov|dec)[a-z]*\.?\s+\d|\d/\d)[^\n]*\bclosed)([^\n]*\bclosed)[\s:-]*\n\s*(?=(?:(?:today|tomorrow|on)\b|(?:mon|tues|wednes|thurs|fri)day\b|(?:january|february|march|april|may|june|september|october|november|december)\s+\d|\d{1,2}/\d))"#, with: "$1$2 ", options: .regularExpression)
    }

    /// Whether what was found is said of a thing, and not of school.
    private func isThings(_ low: String, _ at: Int, _ end: Int) -> Bool {
        let ns = low as NSString, after = ns.substring(from: end)
        if found(after, #"^[\s,]*(?:(?:on|for|in|with|to|of|all|any|the|our|some|no|both|at|\d+)\s+)*thing\b"#), !found(after, #"^\s*,"#) { return true }
        // The nearest part of the sentence in front of it that is more than a
        // day or a verb: "All things planned for tomorrow, January 12, are
        // cancelled".
        let parts = ns.substring(to: at).replacingOccurrences(of: #"[,:]\s|\b(?:and|but|so|because|while)\b"#, with: "\n", options: .regularExpression)
            .components(separatedBy: "\n")
        for part in parts.reversed() {
            if let thing = part.range(of: "thing", options: .backwards) {
                return !found(String(part[thing.lowerBound...]), #"\b(?:we|students|everyone|children)\b"#)
            }
            let words = part.replacingOccurrences(of: #"\b(?:are|is|was|will|be|been|being|has|have|had|also|now|all|both|to|on|for|the|this|next|today|tomorrow|tonight|(?:mon|tues|wednes|thurs|fri|satur|sun)day|january|february|march|april|may|june|september|october|november|december|a|an|two|one|three)\b|[^a-z]+"#, with: "", options: .regularExpression)
            if !words.isEmpty { return false }
        }
        return false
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

    /// How far ahead a day school is on may be announced (a make-up day is
    /// named months ahead, in the post about the snow day), and so how old a
    /// post may be.
    private static let openLeadDays = 200

    private static let schoolWord = #"\b(schools?|districts?|classes)\b"#
    /// Delays that can only be a school's, whatever else the sentence mentions.
    private static let schoolDelay = #"\b(opening|start|arrival|session|dismissal|release|out|day)\b"#

    /// Reads one sentence. The rules file explains the steps, and their order
    /// is the point: whatever is not a closing is taken out first, so what is
    /// left can be believed.
    private func read(_ sentence: String, postedAt: Date, schoolId: String,
                      _ cfg: Rules.AlertRules) -> [Said] {
        var low = Self.plain(sentence)
        if low.hasSuffix("?") { return [] }            // "Will school be closed tomorrow?"
        if cfg.reject.contains(where: { low.contains($0) }) { return [] }

        var said: [Said] = []
        low = cut(low, cfg.strip, " ")

        let asked = Self.plain(sentence)

        // "The concert will be on Thursday, February 11 due to the recent
        // closing"
        if let why = cfg.reason, let r = re(why) {
            let ns = low as NSString
            var out = "", from = 0
            for m in r.matches(in: low, range: NSRange(location: 0, length: ns.length)) {
                let text = ns.substring(with: m.range), end = m.range.location + m.range.length
                let next = ns.substring(with: NSRange(location: end, length: min(12, ns.length - end)))
                let runs = dayRuns(text, postedAt: postedAt) + dayRuns(next, postedAt: postedAt).filter { $0.at < 2 }
                let tomorrows = found(text, #"\btomorrow's\b"#)
                let soon = !runs.isEmpty || tomorrows ? tomorrows || runs.contains { $0.days.contains { $0 >= postedAt } }
                    : found(low, #"\b(?:today|tomorrow|tonight|this (?:morning|afternoon|evening))\b"#)
                        && !dayRuns(low, postedAt: postedAt).contains { $0.days.contains { days(from: postedAt, to: $0) > 1 } }
                out += ns.substring(with: NSRange(location: from, length: m.range.location - from)) + (soon ? text : " ")
                from = end
            }
            low = (out + ns.substring(from: from)).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }

        // "Closed Wednesday, January 13, not tomorrow": tomorrow is taken back.
        if let not = cfg.notDay, let m = re(not)?.firstMatch(in: low, range: NSRange(location: 0, length: (low as NSString).length)),
           found(low, Self.schoolWord) || found(low, #"\bwe\b"#) {
            let ns = low as NSString, rest = ns.substring(from: m.range.location + m.range.length)
            if let run = dayRuns(rest, postedAt: postedAt).first, run.at == 0, !run.week, let day = run.days.first {
                said.append(Said(kind: "check", days: [day], undo: true))
                var left = rest
                if let r = left.range(of: #"^(?:\w+day|\w+)\b(?:,?\s+[a-z]+\s+\d{1,2})?"#, options: .regularExpression) { left.replaceSubrange(r, with: " ") }
                low = ns.substring(to: m.range.location) + left
            }
        }

        // "We will use Presidents Day, February 15, as a make-up day."
        if let use = cfg.makeUp, let made = re(use)?.firstMatch(in: asked, range: NSRange(location: 0, length: (asked as NSString).length)) {
            // "Due to today's closing, March 29 will now be a school day": the
            // day it is said of, and not the one that is the reason. "Schools
            // will be closed on February 2, and March 29 will now be a school
            // day" is two pieces of news.
            let ns = asked as NSString
            var from = 0
            if let lead = re(cfg.leadIn ?? "$^")?.firstMatch(in: asked, range: NSRange(location: 0, length: ns.length)), lead.range.length <= made.range.location { from = lead.range.length }
            let head = ns.substring(with: NSRange(location: from, length: made.range.location - from)) as NSString
            let shut = re(#"\b(?:clos(?:ed|ing|e)|no school)\b"#)?.firstMatch(in: head as String, range: NSRange(location: 0, length: head.length))
            let join = head.range(of: " and ", options: .backwards)
            if let shut, join.location != NSNotFound, join.location > shut.range.location {
                said += read(head.substring(to: join.location), postedAt: postedAt, schoolId: schoolId, cfg)
                from += join.location + 5
            }
            let runs = dayRuns(ns.substring(from: from), postedAt: postedAt), end = made.range.location + made.range.length - from
            if let run = runs.last(where: { $0.at < end }) ?? runs.first {
                return said + [Said(kind: "open", days: run.days, undo: true, extra: true)]
            }
        }
        // "The make-up day for this closure will be Monday, March 29."
        if let on = cfg.makeUpOn, !found(asked, cfg.maybe),
           let m = re(on)?.firstMatch(in: asked, range: NSRange(location: 0, length: (asked as NSString).length)) {
            let rest = (asked as NSString).substring(from: m.range.location + m.range.length)
            if let run = dayRuns(rest, postedAt: postedAt).first, !run.week {
                said.append(Said(kind: "open", days: run.days, undo: true, extra: true))
            }
            if let cut = re(on)?.firstMatch(in: low, range: NSRange(location: 0, length: (low as NSString).length)) {
                low = (low as NSString).substring(to: cut.range.location)
            }
        }

        var reopens: Date?
        if let back = re(cfg.resumes)?.firstMatch(in: low, range: NSRange(location: 0, length: (low as NSString).length)) {
            let ns = low as NSString
            let runs = dayRuns(ns.substring(from: back.range.location), postedAt: postedAt)
            if let first = runs.first, !found(ns.substring(to: back.range.location), #"\boffices?\b[^.;]{0,12}$"#),
               found(low, Self.schoolWord) || (found(low, #"\bwe\b"#) && !cut(low, cfg.things, " thing ").contains("thing")) {
                reopens = first.days.first
                let some = schoolId.isEmpty && (found(asked, cfg.someSchools) || namesOne(sentence, asked, cfg) || namesOther(sentence, cfg))
                said.append(Said(kind: "open", days: first.days, undo: true,
                                 again: !some && !cut(low, cfg.things, " thing ").contains("thing")))
            }
            low = ns.substring(to: back.range.location)
        }

        low = cut(low, cfg.things, " thing ")
        low = closingHours(cut(low, [cfg.thingAt], " thing "))
        let aboutThing = low.contains("thing")
        // "The game cancelled because of the school closing will be played
        // Wednesday": the day is the game's.
        if aboutThing, found(low, cfg.moved ?? "$^") { return said }

        // On the district's own feed, a closing that names one school or one
        // level is not everybody's, and there is no telling whose parent is
        // reading.
        let level = schoolId.isEmpty && (found(low, cfg.someSchools) || found(asked, cfg.someSchools))
        let everyone = found(low, cfg.everyone ?? "")
        let bySchool = !found(low, #"\b(schools|districts?)\b"#)
            && ((level && found(low, #"\bschool\b"#)) || found(sentence, cfg.oneSchool))
        let single = schoolId.isEmpty ? bySchool || (!everyone && namesOne(sentence, asked, cfg)) : namesElse(sentence, asked, schoolId, cfg)
        let maybe = found(low, cfg.maybe) || found(asked, #"\bin the event (?:of|that)\b"#) || (schoolId.isEmpty && namesOther(sentence, cfg))
        let part = level && !everyone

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
                    // "Bus 12 is on a two-hour delay": the delay is the
                    // bus's. "We will be on a two-hour delay so that the lots
                    // can be cleared" is not.
                    if aboutThing, kind != "closed", !found(low, Self.schoolWord), !found(text, #"\bstudents\b"#),
                       kind == "check" || !found(text, Self.schoolDelay), isThings(low, at, end) { continue }
                    if kind == "check", !undo {
                        // "The high school guidance office will be closed Friday"
                        let upTo = ns.substring(to: end)
                        if found(upTo, #"\bthing\s+(?:(?:will|is|are|be|also|now|remain)\s+)*clos(?:ed|ing)$"#),
                           !found(upTo, #"\b(?:schools|classes|districts?(?!')|buildings|and|all)\b"#) { continue }
                        // "The game scheduled for tomorrow has been
                        // cancelled", "Coffee with the Principal is cancelled".
                        if found(text, #"^(?:cancel+ed|called\s+off)$"#),
                           !found(low, #"\b(?:schools|classes|students|districts?|buildings|sessions?|everything|all|school\s+day)\b"#),
                           !found(low, Self.schoolWord) || found(ns.substring(to: at), #"\bthing\b"#) { continue }
                    }
                    // "Tomorrow is a virtual day, not a snow day": not a
                    // normal one.
                    let remote = undo && kind == "open" && patterns == cfg.notClosed && found(low, #"^(?!.*\bnot\s+(?:be\s+)?(?:an?\s+)?(?:virtual|remote)\b).*\b(?:virtual|remote|e-?learning|online|cyber|asynchronous)\b[^.;]{0,25}?\bday\b"#)
                    hits.append(Hit(kind: remote ? "check" : kind, at: at, end: end, text: text, undo: undo))
                }
            }
        }
        look("open", cfg.notClosed, undo: true)
        look("check", cfg.calledOff, undo: true)
        for kind in ["closed", "delayed_opening", "early_dismissal"] {
            look(kind, cfg.kinds[kind] ?? [], undo: false)
        }
        // "Early dismissal today and closed tomorrow"
        if hits.contains(where: { !$0.undo }), !hits.contains(where: { $0.kind == "closed" }), let also = cfg.alsoClosed {
            look("closed", [also], undo: false)
        }
        // "Open tomorrow and closed Wednesday". When both are said of one day,
        // or no telling of which, neither is to be believed.
        var mixed = hits.contains { $0.kind == "closed" && !$0.undo }, both = false
        if mixed || hits.isEmpty {
            let before = hits.count
            look("open", cfg.open, undo: true)
            // "Open from 11 to 1 for meal pickup" is not school.
            hits = hits.enumerated().filter { $0.offset < before || !found(ns.substring(from: $0.element.end), cfg.openFor ?? "") }.map(\.element)
            // "School will be in session virtually tomorrow"
            if !mixed, !hits.isEmpty, found(low, cfg.remoteWord ?? "") {
                for i in hits.indices { hits[i].kind = "check"; hits[i].undo = false }
            }
            if !mixed, !hits.isEmpty, let also = cfg.alsoClosed { look("closed", [also], undo: false) }
            mixed = hits.dropFirst(before).contains { $0.kind == "open" } && hits.contains { $0.kind == "closed" && !$0.undo }
        }
        if hits.isEmpty { look("check", cfg.kinds["check"] ?? [], undo: false) }

        // "The delay has been turned into an all-remote day": a delay and a
        // closing in one breath, and no telling which of them stands.
        var torn = false
        if !hits.contains(where: { $0.kind == "closed" }),
           hits.contains(where: { $0.kind == "delayed_opening" || $0.kind == "early_dismissal" }) {
            var left = low
            for h in hits { if let r = left.range(of: h.text) { left.replaceSubrange(r, with: " ") } }
            left = left.replacingOccurrences(of: #"\bthing\b[^.;,]*|\bnot\b[^.;,]{0,12}\bclos\w+"#, with: " ", options: .regularExpression)
            torn = found(left, cfg.closingWord ?? "")
        }

        // "Not closed, but on a two-hour delay" is a delay.
        if !mixed, hits.contains(where: { !$0.undo }) { hits = hits.filter { !$0.undo } }
        hits.sort { $0.at < $1.at }
        /// The days near one hit: between the end of the one before and the start of the next.
        func near(_ i: Int) -> Near {
            let from = i > 0 ? hits[i - 1].end : 0, next = i + 1 < hits.count ? hits[i + 1].at : ns.length
            return daysNear(before: ns.substring(with: NSRange(location: from, length: hits[i].end - from)),
                            after: ns.substring(with: NSRange(location: hits[i].end, length: next - hits[i].end)), postedAt: postedAt)
        }
        if mixed {
            let on = hits.indices.map { near($0).days.map(iso) }
            let open = hits.indices.filter { hits[$0].kind == "open" }, shut = Set(hits.indices.filter { hits[$0].kind == "closed" }.flatMap { on[$0] })
            if open.contains(where: { on[$0].isEmpty || !shut.isDisjoint(with: on[$0]) }) {
                hits = hits.filter { $0.kind != "open" }
                for i in hits.indices where hits[i].kind == "closed" { hits[i].kind = "check" }
                both = true
            }
        }

        var used = Set<String>()
        for (i, h) in hits.enumerated() {
            // "Wednesday is an early dismissal and Thursday is a single session"
            var near = near(i)
            if i + 1 < hits.count {
                let from = i > 0 ? hits[i - 1].end : 0
                let front = ns.substring(with: NSRange(location: from, length: h.end - from))
                let after = ns.substring(with: NSRange(location: h.end, length: hits[i + 1].at - h.end))
                if let r = after.range(of: #"^,?\s*and\b(?:\s+(?:on\s+)?)?"#, options: .regularExpression), !dayRuns(front, postedAt: postedAt).isEmpty,
                   dayRuns(String(after[r.upperBound...]), postedAt: postedAt).contains(where: { $0.at == 0 }) {
                    near = daysNear(before: front, after: "", postedAt: postedAt)
                }
            }
            used.formUnion(near.days.map(iso))
            let unsure = maybe || single || part || torn
            // "Schools are open tomorrow, except Lincoln": somebody's is not.
            let but = h.kind == "open" && found(low, #"\b(?:except(?:ion)?|other than)\b"#)
            if h.kind == "open" && !but && (unsure || near.until) { continue }
            if h.undo && near.week { continue }
            var kind = (unsure || near.until) ? "check" : h.kind
            var on = near.days
            // "Closed until further notice"
            if !h.undo, h.kind == "closed" || h.kind == "check", !aboutThing, found(low, cfg.untilNotice ?? ""),
               found(h.text, #"\b(clos\w+|cancel\w*|no (school|classes))\b"#) {
                var more: [Date] = [], d = on.last.map { add(1, to: $0) } ?? postedAt
                while days(from: postedAt, to: d) <= 14 {
                    if (2...6).contains(calendar.component(.weekday, from: d)) { more.append(d) }
                    d = add(1, to: d)
                }
                said.append(Said(kind: "check", days: more, undo: false, ongoing: true))
                used.formUnion(more.map(iso))
                if on.isEmpty { continue }
            }
            // "Closed Tuesday and will reopen Thursday": Wednesday too.
            if h.kind == "closed", let reopens, let last = on.last {
                var d = add(1, to: last)
                while d < reopens && on.count < 15 { on.append(d); d = add(1, to: d) }
            }
            if near.weekday, kind != "open", let day = on.first {
                // "Closed Monday", posted on a Monday.
                if found(low, cfg.nextDay ?? "") { on = [add(7, to: day)] }
                else if !found(low, cfg.thisDay ?? "") { kind = "check"; on = [day, add(7, to: day)] }
            }
            // "12-month employees report on a two-hour delay."
            if on.isEmpty, h.kind == "delayed_opening" || h.kind == "early_dismissal", !found(low, Self.schoolWord), !found(low, #"\bstudents\b"#),
               found(low, #"\b(staff|employees|personnel|custod\w+|administrators?|offices?)\b"#) { continue }
            // "On delayed opening days, high schools open at 9:40."
            if on.isEmpty, found(low, #"^\W*(?:please\s+note\W+|reminder\W+)?on\s+(?:(?:any|all|a|the)\s+)?(?:[\w-]+\s+){0,2}?(?:delay\w*|late|early|half|single|snow)\b[^.;,]{0,25}?\bdays?\b"#) { continue }
            // "In the event of a two-hour delay, elementary schools begin at
            // 10:55."
            if on.isEmpty, maybe, found(low, #"^(?:[^:]{0,40}:\s*|(?:just\s+)?(?:an?\s+)?(?:\w+\s+)?reminder(?:\s+that)?\s+|please\s+(?:note|remember)\s+(?:that\s+)?)?(?:if|in the (?:event|thing)|in case|when|whenever|should)\b"#) { continue }
            // What an earlier post was about, going by the words that take it back.
            let of = found(h.text, "dismiss|releas|session|half|early") ? "early_dismissal" : found(h.text, "delay|late") ? "delayed_opening" : found(h.text, "clos|cancel") ? "closed" : nil
            // "The two-hour delay has been cancelled", and no day in it.
            if on.isEmpty, h.undo, h.kind == "check" {
                said.append(Said(kind: "check", days: [], undo: true, about: of, back: true))
                continue
            }
            if on.isEmpty && h.kind != "open" && !both {
                if h.undo || ns.length > (h.kind == "closed" ? 220 : 160) { continue }
                if h.kind == "check" { if unsure || !found(low, cfg.undatedCheck ?? "") { continue } }
                else if (kind == "check" && !part && !single) || !(found(h.text, cfg.undated) || found(low, cfg.undatedIf ?? "")) { continue }
            }
            var one = Said(kind: kind, days: on, undo: h.undo && !but, like: h.kind)
            // What it would have been, if it were about everybody.
            if part, !maybe, !single, !torn, kind == "check", !h.undo, h.kind != "check" { one.about = h.kind }
            // "The two-hour delay has been cancelled and schools will open on
            // time today."
            if kind == "check", h.kind == "check", one.undo, !unsure, of != nil, !found(h.text, "moved|changed|postponed|rescheduled"),
               cfg.open.contains(where: { found(ns.substring(from: h.end), $0) }) { one.kind = "open"; one.about = of }
            // "Schools will dismiss at their regular times today" takes back
            // an early dismissal, and not this morning's delay.
            if kind == "open", found(h.text, #"\b(?:dismiss|releas|let\s+out|end)"#) { one.about = "early_dismissal" }
            else if kind == "open", found(h.text, #"\b(?:on\s+time|on-time|no\s+delay|(?:opening|start|arrival)$)"#) { one.about = "delayed_opening" }
            said.append(one)
        }

        // "The single session on February 11 has been moved to February 25":
        // neither day is what the calendar says.
        if hits.contains(where: { $0.undo && $0.kind == "check" && found($0.text, #"\b(?:rescheduled|postponed|moved|changed)\b"#) }) {
            let other = dayRuns(low, postedAt: postedAt).filter { !$0.week }.flatMap(\.days).filter { $0 >= postedAt && !used.contains(iso($0)) }
            if !other.isEmpty { said.append(Said(kind: "check", days: other, undo: true)) }
        }

        // Words of a closing or a day off, a day, and nothing here that could
        // read the two together: a parent should see it, and not "open".
        if hits.isEmpty, !said.contains(where: { $0.kind != "open" }), let hint = cfg.hint, (low as NSString).length <= 300,
           let m = re(hint)?.firstMatch(in: low, range: NSRange(location: 0, length: (low as NSString).length)) {
            let ns = low as NSString, end = m.range.location + m.range.length, text = ns.substring(with: m.range)
            let on = daysNear(before: ns.substring(to: end), after: ns.substring(from: end), postedAt: postedAt).days
                .filter { $0 >= postedAt && $0 <= add(21, to: postedAt) }
            // "All classes and activities are suspended", "classes will not
            // meet"
            let plainly = found(text, #"^(?:schools?|classes)\b.*\b(?:suspended|not\s+(?:thing|operate))$"#)
            let things = aboutThing && !found(text, #"\bstudents\b"#) && isThings(low, m.range.location, end)
            if !on.isEmpty, plainly || (!things && !found(text, #"\bthing\b"#)), !found(low, cfg.openFor ?? "$^") {
                said.append(Said(kind: "check", days: on, undo: false, net: true))
            }
        }

        // A day named in the same breath as a closing, and joined to it in
        // some way this did not follow. Not one to call open.
        if let first = hits.first(where: { $0.kind == "closed" && !$0.undo }) {
            var from = first.end
            var rest: [Date] = []
            for run in dayRuns(low, postedAt: postedAt) where run.at >= from {
                let gap = ns.substring(with: NSRange(location: from, length: run.at - from))
                from = run.at
                if found(ns.substring(from: run.at), #"^[a-z]+('s| (night|evening))\b"#)
                    || found(gap, #"\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|held|until|deadline|original\w*|announc\w+|meet\w*)\b"#) { continue }
                rest += (run.days + run.more).filter {
                    $0 > postedAt && (2...6).contains(calendar.component(.weekday, from: $0)) && !used.contains(iso($0))
                }
            }
            if !rest.isEmpty { said.append(Said(kind: "check", days: rest, undo: false)) }
        }
        return said
    }

    /// Extracts the operational alerts in one live-feed post body.
    ///
    /// Pass `schoolId` when the post came from one school's own feed.
    func alerts(inStatus status: String, postedAt: Date, schoolId: String = "") -> [RawAlert] {
        guard let cfg = rules.alerts else { return [] }
        var text = Self.joinClosed(Self.htmlToText(status))
        guard !text.isEmpty else { return [] }
        // "After-school enrichment runs Tuesdays. There will be no classes on
        // January 19": the program's. Only what comes after it: "No classes
        // tomorrow. Clubs are cancelled too" is school.
        let flat = Self.plain(text)
        if let program = cfg.program, let m = re(program)?.firstMatch(in: flat, range: NSRange(location: 0, length: (flat as NSString).length)),
           !found(flat.replacingOccurrences(of: #"\bafter-? ?schools?\b"#, with: " ", options: .regularExpression),
                  #"\b(?:schools|districts?|snow|weather|emergency)\b|\bschool (?:is|will be) closed\b"#) {
            let first = (text as NSString).range(of: #"(?i)\bno class(?:es)?\b|\bclass(?:es)?\b[^.;]{0,40}?\b(?:cancel|not )"#, options: .regularExpression)
            if first.location != NSNotFound, first.location > m.range.location {
                text = text.replacingOccurrences(of: #"(?i)\bno class(?:es)?\b"#, with: "no sessions", options: .regularExpression)
                    .replacingOccurrences(of: #"(?i)\bclass(?:es)?(?= (?:\w+ ){0,3}(?:cancel|not |resum))"#, with: "sessions", options: .regularExpression)
            }
        }
        // A sheet of times for every kind of day.
        let all = Self.plain(text)
        let sheet = found(all, cfg.sheet ?? "")
            && !found(all, #"\b(?:today|tomorrow|tonight|this morning|in effect|will (?:be )?(?:follow|on|operat)\w*|(?:are|is) (?:follow|operat)\w*)\b"#)

        let postedDay = calendar.startOfDay(for: postedAt)
        // A closing for the week after next is news now, and will be wanted
        // then. The window keeps out a date from a year ago, or one that was
        // misread.
        func inReach(_ d: Date, _ most: Int? = nil) -> Bool {
            let lead = days(from: postedDay, to: d)
            return lead >= -1 && lead <= (most ?? cfg.maxLeadDays)
        }

        var out: [RawAlert] = []
        var undated = "", undatedKind = "", undatedText = "", undatedAt = -1, at = -1, openSaid = false
        var openAbout: String? = nil, back: Said? = nil
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.count >= 8 || found(line.lowercased(), #"^\W*closed\W*$"#) else { continue }
            for sentence in Self.sentences(of: line) {
                at += 1
                let low = Self.plain(sentence)
                for r in read(sentence, postedAt: postedDay, schoolId: schoolId, cfg) {
                    if r.days.isEmpty {
                        if r.back { back = back ?? r }
                        else if r.kind == "open" { openAbout = openSaid && openAbout != r.about ? nil : r.about; openSaid = true }
                        else if sheet, (r.like ?? r.kind) != "closed" || !found(low, #"\b(?:are|is|will be|now)\b"#) { continue }
                        else if undated != "closed" { undated = r.kind; undatedKind = r.like ?? r.kind; undatedText = low; undatedAt = at }
                    }
                    for d in r.days where inReach(d, r.kind == "open" ? Self.openLeadDays : nil) {
                        out.append(RawAlert(kind: r.kind, date: d, line: line, undo: r.undo, about: r.about, ongoing: r.ongoing, extra: r.extra, again: r.again,
                                            like: r.like, at: at, shut: found(low, #"\bclos(ed|ing|ure)\b"#), net: r.net))
                    }
                }
            }
        }

        var short = text.replacingOccurrences(of: "\\s*\\n\\s*", with: " ", options: .regularExpression)
        if short.count > 300 { short = String(short.prefix(297)) + "..." }

        // "SCHOOLS CLOSED", and no day anywhere near it. Use the one other day
        // the post names, or else today and tomorrow, and leave it to the
        // parent.
        // "Good morning. All schools are on a two-hour delay due to icy roads."
        if undated == "delayed_opening", out.isEmpty,
           found(short.lowercased(), #"^\W*(?:(?:edison|[a-z]+)\W+(?:township\W+)?(?:families|community|parents)\W+)?good\s+morning\b"#) {
            out = [RawAlert(kind: "delayed_opening", date: postedDay, line: short)]
        } else if !undated.isEmpty && out.isEmpty {
            var others: [Date] = [], own: [Date] = [], named = false, k = -1
            for raw in text.components(separatedBy: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.count >= 8 || found(line.lowercased(), #"^\W*closed\W*$"#) else { continue }
                for sentence in Self.sentences(of: line) {
                    k += 1
                    let low = Self.plain(sentence)
                    let runs = dayRuns(low, postedAt: postedDay).filter { run in !run.week && run.days.contains { $0 > postedDay } }
                    if runs.isEmpty { continue }
                    let near = runs.first { run in run.days.contains { $0 > postedDay && inReach($0, 7) } }?.days ?? []
                    // "Schools closed. Tuesday, February 2" and "Friday is a
                    // workday. Students do not report" are about that day.
                    // "Schools are closed. The game is moved to Thursday" is
                    // about today.
                    let left = low.replacingOccurrences(of: Self.dayWords, with: " ", options: .regularExpression)
                    if left.split(separator: " ").count < 2 || (k < undatedAt && found(undatedText, #"\bthat day\b"#)) || (k <= undatedAt && !cut(low, cfg.things, " thing ").contains("thing")) {
                        named = true
                        own += near
                    } else { others += near }
                }
            }
            var seen = Set<String>()
            out = (named ? own : others + [postedDay, add(1, to: postedDay)]).filter { seen.insert(iso($0)).inserted }
                .map { RawAlert(kind: "check", date: $0, line: short) }
        } else if !undated.isEmpty,
                  // "Spring Break is March 22-26. No school."
                  !(undated == "closed" && out.contains { $0.net && $0.at <= undatedAt }),
                  // The same news once more, in Spanish, where no day is read.
                  !(undatedKind == "check" && out.contains { $0.kind != "open" } && found(undatedText, #"\b(?:clases?|escuelas?|horas?|retraso|tard[ií]a|tempran[ao])\b"#)),
                  !out.contains(where: { $0.ongoing || (($0.kind == undatedKind || (undatedKind != "closed" && $0.like == undatedKind)) && undatedKind != "check" && !$0.undo) || ($0.kind == "closed" && (undated == "closed" || $0.date <= postedDay)) }) {
            let near = out.indices.filter { out[$0].date >= postedDay }
            // "The delay on Tuesday is cancelled", "We had planned a delay for
            // tomorrow; however, there will be no school".
            let off = near.contains { i in
                let a = out[i]
                return (a.kind == "check" && a.undo) || (undated == "closed" && undatedAt >= a.at && a.kind != "open" && (a.kind != "check" || a.shut))
            }
            if off {
                // "UPDATE: schools are now closed. The two-hour delay
                // announced for Tuesday is no longer in effect." The one day
                // it names is the day.
                let one = undated == "closed" && Set(near.map { iso(out[$0].date) }).count == 1
                for i in near { out[i] = RawAlert(kind: one ? "closed" : "check", date: out[i].date, line: short, about: out[i].about) }
            } else {
                // "Schools are closed and will reopen on Thursday": closed
                // from the day it was posted until then. "Schools are closed.
                // There will be a two-hour delay tomorrow": closed today, by
                // the look of it.
                let back = near.map { out[$0] }.filter { $0.kind == "open" && !$0.extra && $0.date > postedDay }.map(\.date).min()
                let far = back.map { days(from: postedDay, to: $0) > 7 } ?? false
                let holiday = found(undatedText, cfg.nextDay ?? "")
                let sure = back != nil && !far && undated == "closed" && !holiday && !out.contains { $0.kind == "check" }
                    && (found(undatedText, cfg.thisDay ?? "")
                        || found(undatedText, #"\b(are|is|now|remain|stay)\s+(now\s+|still\s+|all\s+)?closed\b|\bschools? closed\b"#))
                if !(far && holiday) {
                    // "Schools will not be closed today. We will open on a
                    // two-hour delay."
                    let undo = near.contains { out[$0].date == postedDay && out[$0].undo }
                    if undo { out.removeAll { $0.date == postedDay } }
                    let stop = far ? add(2, to: postedDay) : back ?? add(2, to: postedDay)
                    var d = postedDay
                    while d < stop {
                        if !out.contains(where: { $0.date == d && $0.kind != "check" }) {
                            out.append(RawAlert(kind: sure ? "closed" : "check", date: d, line: short, undo: undo))
                        }
                        d = add(1, to: d)
                    }
                }
            }
        }

        // "Schools will be closed Tuesday. We will reopen on Thursday."
        if let shut = out.filter({ $0.kind == "closed" }).map(\.date).max(),
           let next = out.filter({ $0.kind == "open" && !$0.extra && $0.date > shut }).min(by: { $0.date < $1.date }),
           next.again || schoolDays(after: shut, before: next.date) < 2 {
            let again = next.date
            var d = add(1, to: shut)
            while d < again { out.append(RawAlert(kind: "check", date: d, line: short)); d = add(1, to: d) }
        }

        // "Winter break has been extended. Students will return on January 11."
        if let later = cfg.laterBack, found(Self.plain(text), later) {
            var late: Date? = nil
            for sentence in Self.sentences(of: text.replacingOccurrences(of: "\\s*\\n\\s*", with: " ", options: .regularExpression)) {
                let low = Self.plain(sentence)
                guard let at = low.range(of: #"\b(?:return\w*|re-?open\w*|resum\w*|first day back|back)\b"#, options: .regularExpression),
                      let run = dayRuns(String(low[at.lowerBound...]), postedAt: postedDay).last(where: { !$0.week }) else { continue }
                late = run.days.last
            }
            if let late, late <= add(21, to: postedDay) {
                var d = add(1, to: postedDay)
                while d < late {
                    if ![1, 7].contains(calendar.component(.weekday, from: d)), !out.contains(where: { iso($0.date) == iso(d) }) { out.append(RawAlert(kind: "check", date: d, line: short)) }
                    d = add(1, to: d)
                }
            }
        }

        // "Correction: that was sent by mistake. Schools are open." Whatever
        // it takes back is no longer certain; on its own it says nothing.
        let whole = out.isEmpty ? cut(Self.plain(text), cfg.things, " thing ") : ""
        if out.isEmpty, found(whole, cfg.correction ?? ""),
           !whole.contains("thing") || found(whole, #"\b(clos\w+|delay\w*|dismiss\w*|no school|snow day)\b"#) {
            return [postedDay, add(1, to: postedDay)].map { RawAlert(kind: "check", date: $0, line: short, undo: true, weak: true) }
        }

        // "The two-hour delay has been cancelled. School will start at the
        // regular time", "We have reversed our decision": of whatever was said
        // before.
        if out.isEmpty, back != nil || ((text as NSString).length <= 400 && ((openSaid && found(Self.plain(text), cfg.openAgain ?? "$^")) || (!whole.contains("thing") && found(whole, cfg.changed ?? "$^")))) {
            return [postedDay, add(1, to: postedDay)].map {
                RawAlert(kind: back != nil && openSaid ? "open" : "check", date: $0, line: short, undo: true, about: back != nil ? back?.about : openAbout, weak: true)
            }
        }

        // "This is a test of the notification system. All schools closed."
        if found(text.lowercased(), #"\bthis is (?:only )?a test\b|\bapril fools?\b"#) {
            for i in out.indices where out[i].kind != "open" { out[i].kind = "check" }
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
            case "check": return a.undo || a.net ? 0 : 2
            case "open":  return 1
            default:      return 0
            }
        }
        // "A post says that schools are closed tomorrow. Schools are open
        // tomorrow." Both of one day: neither is to be believed.
        let opened = Set(out.filter { $0.kind == "open" }.map(\.date)), twice = Set(out.filter { $0.kind == "closed" && opened.contains($0.date) }.map(\.date))
        if !twice.isEmpty {
            out.removeAll { $0.kind == "open" && twice.contains($0.date) }
            for i in out.indices where out[i].kind == "closed" && twice.contains(out[i].date) { out[i].kind = "check"; out[i].line = short }
        }

        var seen = Set<String>()
        return out.filter { a in
            let day = iso(a.date)
            if out.contains(where: { iso($0.date) == day && weigh($0) > weigh(a) }) { return false }
            return seen.insert(a.kind + day).inserted
        }
    }

    private static let dayWords = #"\b(january|february|march|april|june|july|august|september|october|november|december|jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec|(mon|tues?|wed|wednes|thu|thurs?|fri|satur|sun)(day)?|today|tomorrow|on|for|and|the)\b|[^a-z]+"#

    // MARK: - Which day

    private func iso(_ d: Date) -> String { AnswerEngine.iso(d, in: calendar.timeZone) }

    private func add(_ n: Int, to d: Date) -> Date {
        calendar.date(byAdding: .day, value: n, to: d) ?? d
    }

    private func schoolDays(after a: Date, before b: Date) -> Int {
        var n = 0, d = add(1, to: a)
        while d < b { if (2...6).contains(calendar.component(.weekday, from: d)) { n += 1 }; d = add(1, to: d) }
        return n
    }

    private func days(from a: Date, to b: Date) -> Int {
        calendar.dateComponents([.day], from: a, to: b).day ?? 0
    }

    /// The days a closing is about: the first ones named after it, or the
    /// last ones before it. "January 25 - schools will be closed tomorrow" is
    /// about the 26th; "Thursday, October 2, all schools will be closed" has
    /// nothing after it. `until` marks "closed through Friday", which leaves
    /// the days in between to be inferred, so nothing is claimed about them.
    private func daysNear(before: String, after: String, postedAt: Date) -> Near {
        let near = nearest(before: before, after: after, postedAt: postedAt)
        // "For two days beginning tomorrow"
        let both = before + " " + after
        guard !near.week, near.days.count < 2,
              let g = AnswerEngine.capture(both, #"\bfor\s+(?:the\s+next\s+)?(two|three|four|five|[2-5])\s+(?:school\s+)?days\b"#),
              let word = g[1] else { return near }
        let sure = !near.days.isEmpty && !near.until && found(both, #"\b(?:beginning|starting|start(?:s|ing)?)\b"#)
        let many = (["two": 2, "three": 3, "four": 4, "five": 5][word] ?? Int(word) ?? 1) + (near.days.isEmpty ? 1 : 0)
        var list = [near.days.first ?? postedAt]
        var d = add(1, to: list[0])
        while list.count < many {
            if (2...6).contains(calendar.component(.weekday, from: d)) { list.append(d) }
            d = add(1, to: d)
        }
        return Near(days: list, until: !sure)
    }

    /// `week` is "this week", days that were worked out and not said, and
    /// `weekday` one weekday's name that is also the day it was posted.
    private struct Near { var days: [Date]; var until = false; var week = false; var weekday = false }

    private func nearest(before: String, after: String, postedAt: Date) -> Near {
        let b = dayRuns(before, postedAt: postedAt), a = dayRuns(after, postedAt: postedAt)
        let gap = a.first.map { (after as NSString).substring(to: $0.at) } ?? ""
        let elsewhere = found(gap, #"\b(thing|mov\w+|reschedul\w+|postpon\w+|updates?|by|held|and (the|our|all))\b"#)
        if let first = a.first, let last = first.days.last, !elsewhere || b.isEmpty {
            if found(gap, #"\b(until|till|through|thru)( on)?\s*$"#) {
                var span: [Date] = []
                // "Winter Recess begins December 24, and schools will be
                // closed through January 1": from the 24th, not from today.
                var d = b.last?.days.first.flatMap { $0 > postedAt && $0 < last ? $0 : nil } ?? postedAt
                while d <= last && span.count < 15 { span.append(d); d = add(1, to: d) }
                return Near(days: span, until: true)
            }
            return Near(days: first.days, until: first.week || first.until, week: first.week, weekday: first.weekday)
        }
        guard let r = b.last else { return Near(days: []) }
        return Near(days: r.days, until: r.week || r.until, week: r.week, weekday: r.weekday)
    }

    private struct Run { var at: Int; var days: [Date]; var week = false; var until = false; var weekday = false; var more: [Date] = [] }

    /// Every day, or joined-up list of days, a piece of text names, in order.
    /// "Thursday, November 5, and Friday, November 6" is one run of two days;
    /// so are "January 26-27" and "Monday and Tuesday".
    ///
    /// Tolerates the district's real punctuation: "Monday, January, 26."
    private func dayRuns(_ low: String, postedAt: Date) -> [Run] {
        guard let marksRe = re(dayPattern) else { return [] }
        let ns = low as NSString
        func group(_ m: NSTextCheckingResult, _ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }

        struct Mark { var at: Int; var end: Int; var date: Date; var sort: String; var span = false; var slip = false }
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
                if let d = date, year == nil, abs(days(from: postedAt, to: d)) > 14,
                   !(d > postedAt && ns.substring(with: NSRange(location: m.range(at: 4).location + m.range(at: 4).length, length: 1)) == "/"
                     && found(ns.substring(to: m.range.location), #"\(\s*$"#)) { date = nil }
            } else if group(m, 10) != nil {
                sort = "week"
                date = postedAt
            } else if let name = group(m, 8) {
                sort = "weekday"
                date = group(m, 7) == "last"
                    ? add(-7, to: postedAt)
                    : engine.nextWeekday(from: postedAt, weekday: rules.weekdays[name] ?? 0,
                                         strictlyAfter: group(m, 7) == "next")
                // "Due to Tuesday's closing", written on the Wednesday: the
                // last one.
                if group(m, 7) == nil, let d = date, days(from: postedAt, to: d) >= 5,
                   found(ns.substring(to: m.range.location), #"\b(?:due to|because of|after|following|since|from|given)\b[^.;,]{0,40}$"#)
                    || found(ns.substring(from: end), #"^'s\s+(?:\w+\s+){0,2}(?:clos|snow|delay|storm|cancel)"#) { date = add(-7, to: d) }
            } else {
                sort = "word"
                switch group(m, 9) {
                case "tomorrow":  date = add(1, to: postedAt)
                case "yesterday": date = add(-2, to: postedAt)
                case "the day after tomorrow": date = add(2, to: postedAt)
                // "Tomorrow and the following day"
                case let word? where word.hasPrefix("the following") || word.hasPrefix("the next"):
                    var d = add(1, to: marks.last?.date ?? postedAt)
                    while !(2...6).contains(calendar.component(.weekday, from: d)) { d = add(1, to: d) }
                    date = d
                default:          date = postedAt
                }
            }
            guard var d = date else { continue }
            // "January 12, 2026", posted on January 11, 2027: last year's
            // number.
            var slip = false
            if let year, year == calendar.component(.year, from: postedAt) - 1, days(from: postedAt, to: d) < -200,
               let near = engine.resolveMonthDay(month: month ?? Int(group(m, 4) ?? "") ?? 0, day: Int(group(m, month == nil ? 5 : 2) ?? "") ?? 0,
                                                 year: year + 1, today: postedAt), (0...7).contains(days(from: postedAt, to: near)) {
                d = near; slip = true
            }
            // "The week of February 8"
            let weekOf = found(ns.substring(to: m.range.location), #"\bweek\s+of\s+(?:the\s+)?(?:[a-z]+day,?\s+)?$"#)
            if weekOf, sort == "weekday", found(ns.substring(from: end), #"^,?\s+(?:[a-z]+\.?\s+\d|\d)"#) { continue }
            if weekOf { sort = "week"; d = engine.weekStart(d) }
            else if sort == "week", found(group(m, 10) ?? "", #"\b(next|following)\b"#) { d = add(7, to: engine.weekStart(d)) }
            marks.append(Mark(at: m.range.location, end: end, date: d, sort: sort, slip: slip))
            if weekOf { continue }

            // "January 26-28", "January 26 and 27", "January 12, 13, 14 and 15"
            var from = d, stop = end
            while let month, let tail = re(Self.tailPattern)?.firstMatch(in: ns.substring(from: stop),
                                                                         range: NSRange(location: 0, length: ns.length - stop)) {
                let rest = ns.substring(from: stop) as NSString
                guard let d2 = engine.resolveMonthDay(month: month, day: Int(rest.substring(with: tail.range(at: 2))) ?? 0,
                                                      year: year, today: postedAt), d2 > from else { break }
                let joint = rest.substring(with: tail.range(at: 1))
                pos = stop + tail.range.length
                marks.append(Mark(at: stop, end: pos, date: d2, sort: "number",
                                  span: !joint.contains("and") && !joint.contains("&") && !joint.contains(",")))
                from = d2
                stop = pos
            }
        }

        struct Item { var date: Date; var sort: String; var span = false; var bare = false; var slip = false; var not: Date? = nil }
        // Through Friday, or next week's five days when it is the weekend.
        func weekFrom(_ day: Date) -> [Date] {
            let wd = calendar.component(.weekday, from: day)      // 1 = Sunday
            var d = wd == 1 ? add(1, to: day) : wd == 7 ? add(2, to: day) : day, list: [Date] = []
            while calendar.component(.weekday, from: d) < 7 { list.append(d); d = add(1, to: d) }
            return list
        }
        var runs: [(at: Int, items: [Item], until: Bool, more: [Date])] = []
        for (i, k) in marks.enumerated() {
            let last = runs.last?.items.last, open = i > 0 && last != nil && last?.sort != "week"
            let r = runs.count - 1, n = (runs.last?.items.count ?? 0) - 1
            let from = i > 0 ? marks[i - 1].end : 0
            let gap = open ? ns.substring(with: NSRange(location: from, length: k.at - from)) : ""
            // The words between two days, without the punctuation: "Tuesday
            // (2/2) and Wednesday", "from Tuesday, February 2, through
            // Thursday".
            let words = gap.replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: "[(),.:]", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            // "Closed today and Wednesday's concert is moved"
            let joined = open && !found(ns.substring(from: k.end), #"^'s\b"#)
                && found(words, #"^((and|or|&|/|plus|as well as)( (also|again|then|possibly|maybe|likely))?|then)?( (on|for))?( the)?$"#)
            guard open, let last else { runs.append((k.at, [Item(date: k.date, sort: k.sort, slip: k.slip)], false, [])); continue }
            if k.sort == "week" {
                // "Closed tomorrow and for the rest of the week"
                if joined, found(words, #"^(and|through|thru)\b"#) {
                    runs[r].more = weekFrom(k.date).filter { $0 > last.date }
                } else {
                    runs.append((k.at, [Item(date: k.date, sort: k.sort)], false, []))
                }
                continue
            }
            // "Tomorrow, Tuesday, January 26" is one day said three ways, and
            // the written-out date is the one to go by. "Tomorrow, Wednesday
            // and Thursday", said on a Monday, is three days.
            let same = k.sort != "number" && k.sort != last.sort && found(gap, #"^[\s,.():\u2013\u2014-]*$"#)
                && (k.sort == "date" || iso(last.date) == iso(k.date)
                    || (k.sort == "weekday" && calendar.component(.weekday, from: last.date) == calendar.component(.weekday, from: k.date)))
            if k.sort == "number" {
                runs[r].items.append(Item(date: k.date, sort: "date", span: k.span))
            } else if same {
                if k.sort == "date" {
                    // "Tuesday, January 13", when the 13th is a Wednesday. If
                    // a word or a weekday in front of it agrees, the date is
                    // right.
                    if iso(last.date) != iso(k.date),
                       !(last.sort == "weekday" && calendar.component(.weekday, from: last.date) == calendar.component(.weekday, from: k.date)) {
                        runs[r].items[n].not = last.date
                    }
                    runs[r].items[n].slip = k.slip
                    runs[r].items[n].date = k.date
                    runs[r].items[n].sort = "date"
                }
            } else if found(words, #"^(-|\u2013|\u2014|(and )?(continuing )?(to|through|thru)( and including)?)( on)?$"#) {
                runs[r].items.append(Item(date: k.date, sort: k.sort, span: true))
            } else if found(words, #"^(until|till)( on)?$"#) {
                runs[r].items.append(Item(date: k.date, sort: k.sort, span: true))
                runs[r].until = true
            } else if joined, !words.isEmpty || found(gap, "[,)]") || k.sort == last.sort {
                runs[r].items.append(Item(date: k.date, sort: k.sort, bare: words.isEmpty))
            } else {
                runs.append((k.at, [Item(date: k.date, sort: k.sort, slip: k.slip)], false, []))
            }
        }

        return runs.map { run -> Run in
            if let first = run.items.first, first.sort == "week" { return Run(at: run.at, days: weekFrom(first.date), week: true) }
            var list: [Date] = []
            for it in run.items {
                var date = it.date
                // "Closed Thursday and Friday", posted on a Friday: the next
                // one.
                if it.sort == "weekday", let last = list.last { while date <= last { date = add(7, to: date) } }
                if it.span, let start = list.last {
                    var d = add(1, to: start)
                    while d < date && list.count < 15 { list.append(d); d = add(1, to: d) }
                }
                list.append(date)
            }
            // Two answers to "which day": both of them, and neither for
            // certain.
            let wrong = run.items.compactMap(\.not).first
            if let wrong, list.count == 1, abs(days(from: wrong, to: list[0])) <= 14 { list = [wrong, list[0]].sorted() }
            // "February 2, Wednesday": one of the two is wrong, if it is one
            // day.
            let odd = run.items.count == 2 && run.items[1].bare && run.items[1].sort != run.items[0].sort && run.items[1].sort != "date"
            return Run(at: run.at, days: list, until: run.until || odd || wrong != nil || run.items.contains(where: \.slip),
                       weekday: run.items.count == 1 && run.items[0].sort == "weekday" && iso(run.items[0].date) == iso(postedAt),
                       more: run.more)
        }
    }

    private static let tailPattern =
        #"^\s*(-|\u2013|\u2014|to\b|through\b|thru\b|,?\s*and\b|&|,(?=\s*\d{1,2}(?:st|nd|rd|th)?\s*(?:,|and\b|&|-|\u2013|\.?$)))\s*(?:the\s+(?=\d{1,2}(?:st|nd|rd|th)))?(\d{1,2})(?:st|nd|rd|th)?(?!\d|[:/.]\d|\s*-?\s*(?:am|pm|a\.m|p\.m|hours?|hrs?|min|day|noon)\b)"#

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
            + "|\\b(?:(last|next)\\s+)?(\(weekdays))\\b\\.?"
            + "|\\b(the day after tomorrow|the (?:following|next) (?:school )?day|tomorrow|today|this morning|this afternoon|yesterday)\\b"
            + "|\\b(rest of (?:the|this) (?:school )?week|remainder of the (?:school )?week|(?:all|entire|whole|this|this entire|this whole|next|all next|the following) (?:school )?week)\\b"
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
        guard let cutoff = calendar.date(byAdding: .day, value: -freshDays, to: now),
              let oldest = calendar.date(byAdding: .day, value: -Self.openLeadDays, to: now) else { return [] }
        let today = iso(now)

        var found: [ClosingAlert] = []
        for post in posts {
            let status = post["status"] as? String ?? ""
            let pubRaw = (post["publishing_at"] as? String) ?? (post["formatted_date"] as? String) ?? ""
            guard let posted = Self.parseFeedDate(pubRaw, in: calendar.timeZone), posted >= oldest else { continue }

            let id: String
            if let n = post["id"] as? Int { id = String(n) }
            else { id = (post["id"] as? String) ?? UUID().uuidString }

            let whole = String(Self.htmlToText(status)
                .replacingOccurrences(of: "\\s*\\n\\s*", with: " ", options: .regularExpression).prefix(1200))

            for a in alerts(inStatus: status, postedAt: posted, schoolId: schoolId) {
                // An old post counts only for a day that is still to come.
                if posted < cutoff, iso(a.date) < today { continue }
                found.append(ClosingAlert(
                    id: "\(id)-\(a.kind)-\(iso(a.date))",
                    kind: a.kind,
                    date: iso(a.date),
                    postedAt: ISO8601DateFormatter().string(from: posted),
                    text: a.line,
                    author: post["author_name"] as? String ?? "",
                    scope: schoolId.isEmpty ? "district" : "school",
                    schoolId: schoolId.isEmpty ? nil : schoolId,
                    undo: a.undo ? true : nil,
                    about: a.about,
                    weak: a.weak ? true : nil,
                    ongoing: a.ongoing ? true : nil,
                    again: a.again ? true : nil,
                    full: whole == a.line ? nil : whole
                ))
            }
        }
        return Self.merge(found)
    }

    /// The posts in a feed, or nil when it is not a feed: a hotel's sign-in
    /// page answers too, and so does a polite error.
    static func posts(inFeed data: Data) -> [[String: Any]]? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["live_feeds"] as? [[String: Any]]
    }

    /// How long a closing that has gone missing from the feed is still believed.
    static let missingFor: TimeInterval = 30 * 60

    /// Closings this phone already showed that a fresh read of the feed should
    /// not drop.
    ///
    /// A feed hands over its newest posts only, so a closing can slide off the
    /// end while it still stands. And a read can be older than the closing: a
    /// saved copy somewhere between here and the district, handed out after the
    /// post went up. So a missing closing stands for half an hour of trying
    /// again. After that, or as soon as the feed shows something posted later,
    /// which an older copy could not, it is "read this and check". Never
    /// "open": a post that is gone is not the district saying that school is
    /// on.
    ///
    /// Mirrors AlertParser.prototype.stillStanding in web/engine.js.
    static func stillStanding(_ saved: [ClosingAlert], inFeed data: Data, now: Date = Date()) -> [ClosingAlert] {
        let all = posts(inFeed: data) ?? []
        let times = all.compactMap { post in
            parseFeedDate((post["publishing_at"] as? String) ?? (post["formatted_date"] as? String) ?? "")
        }
        guard let oldest = times.min(), let newest = times.max() else { return saved }
        let there = Set(all.map { ($0["id"] as? Int).map(String.init) ?? ($0["id"] as? String) ?? "" })
        return saved.compactMap { a in
            let at = a.postedDate ?? .distantPast
            if at < oldest { return a }
            // Changed since.
            if there.contains(String(a.id.split(separator: "-").first ?? "")) { return nil }
            // Taken down, or never in this copy. But a full page of newer
            // posts, with one old one pinned under them, is a page the closing
            // has slid off.
            let slid = times.filter { $0 > at }.count >= 8 && times.filter { $0 < at }.count < 3
            let taken = newest > at && !slid
            var kept = a
            kept.missing = a.missing ?? now
            if a.kind == "check" || (!taken && now.timeIntervalSince(kept.missing!) < missingFor) { return kept }
            if a.kind == "open" { return nil }
            kept.kind = "check"
            kept.text = "The district posted this, and its page no longer shows it: " + a.text
            return kept
        }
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
            guard let posted = Self.parseFeedDate(pubRaw, in: calendar.timeZone) else { continue }
            let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: posted), to: today).day ?? 0
            if age > keepDays || age < -1 { continue }

            let body = Self.cleanAnnouncement(Self.htmlToText(post["status"] as? String ?? ""))
            if body.count < 15 { continue }
            let text = body.count > 600 ? String(body.prefix(597)) + "..." : body

            out.append(Announcement(
                id: id,
                date: iso(posted),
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
            // One that is only about an older post must not take the place of
            // news.
            let key = "\(a.schoolId ?? "")|\(a.kind)|\(a.date)|\(a.weak == true ? "weak" : "")"
            if let existing = best[key] {
                let lhs = a.postedDate ?? .distantPast
                let rhs = existing.postedDate ?? .distantPast
                if lhs <= rhs { continue }
            }
            best[key] = a
        }

        func posted(_ a: ClosingAlert) -> Date { a.postedDate ?? .distantPast }
        var all = best.values.sorted { posted($0) < posted($1) }
        // A correction that names no day counts only against something.
        let said = all
        all.removeAll { u in
            u.weak == true && !said.contains {
                $0.weak != true && $0.date == u.date && (u.about == nil || $0.kind == u.about) && ($0.schoolId ?? "") == (u.schoolId ?? "") && posted($0) < posted(u)
            }
        }
        // "Closed until further notice" ends with the first day they are back.
        let back = all.filter { $0.kind == "open" }
        all.removeAll { a in
            a.ongoing == true && back.contains { $0.date <= a.date && posted($0) > posted(a) && ($0.schoolId ?? "") == (a.schoolId ?? "") }
        }
        for u in all where u.undo == true {
            let feed = u.schoolId ?? "", at = posted(u)
            let old = all.filter { a in
                guard a.date == u.date, (a.schoolId ?? "") == feed, posted(a) < at else { return false }
                if u.weak == true { return u.about == nil || a.kind == u.about }
                return u.kind == "open" ? u.about == nil || a.kind == u.about : a.kind != "closed"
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
            // It has found what it is about. The schools' feeds are merged with
            // the district's later on, and by then that is gone.
            .map { a in
                guard a.weak == true else { return a }
                var kept = a
                kept.weak = nil
                return kept
            }
            .sorted { $0.date > $1.date }
    }

    // MARK: - Helpers

    static func parseFeedDate(_ s: String, in zone: TimeZone? = nil) -> Date? {
        if let d = ISO8601DateFormatter.withFractionalSeconds.date(from: s) { return d }
        if let d = ISO8601DateFormatter().date(from: s) { return d }
        // "2026-02-23 14:16:59" — the feed's formatted_date fallback.
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone ?? TimeZone(identifier: "America/New_York")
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
