//
//  AnswerEngine.swift
//  Edison Parent
//
//  Port of engine/Answer-Query.ps1. That PowerShell script is the oracle and
//  tests/questions.jsonl is the contract: EdisonParentTests runs the same
//  cases against this code, so a divergence fails the build rather than
//  shipping a wrong answer.
//
//  Deterministic and fully offline - no model call, no network. For the
//  questions parents actually ask ("is there school tomorrow", "what time does
//  middle school start", "when is spring break", "who do I call") the answer
//  has to be a specific date or time, so a resolver over structured data beats
//  retrieval over prose.
//

import Foundation

struct AnswerEngine {

    let pack: KnowledgePack
    let rules: Rules

    /// All dates are interpreted in the district's own time zone, so a parent
    /// asking at 11pm Pacific still gets the district's "tomorrow".
    private let calendar: Calendar

    /// Every link an answer cites comes from the pack, never from a constant
    /// in here. Hard-coded links are how a parent in another district ended
    /// up being given Edison's phone number when they asked about absences.
    struct DistrictLinks {
        var site: String
        var calendar: String
        var events: String
        var hours: String
        var feed: String
    }
    let links: DistrictLinks

    /// The district's name, short enough to put in a sentence.
    let districtShort: String

    /// How to refer to all of them at once: "Edison schools", or "schools in
    /// the district" when the pack does not name one.
    let allSchoolsLabel: String

    /// Words worth ignoring when searching the district's pages. The
    /// district's own name is noise - every page says it - and which words
    /// those are depends on the district, so the list is built per district
    /// rather than written down with one district's name in it.
    let stop: Set<String>

    /// Whether this district publishes its school-day calendar at all.
    ///
    /// Plenty of them do not. They publish events - board meetings, job
    /// fairs, graduations - and keep term dates in a PDF somewhere else.
    /// Conroe ISD is one: 66 entries and not a single closing, break or
    /// early dismissal among them. A sample of twelve districts suggested
    /// about half are like this.
    ///
    /// It matters because without it "is there school tomorrow" is answered
    /// "yes, open" purely because the date is a Tuesday. That is a guess
    /// dressed up as a fact, and the day it is wrong is a holiday - the exact
    /// day a parent most needs it right.
    let publishesSchoolSchedule: Bool

    /// The kinds of entry that make a calendar a school calendar rather than
    /// a list of events.
    static let scheduleKinds: Set<String> = [
        "closed", "break", "early_dismissal", "single_session",
        "delayed_opening", "no_school_students", "first_day", "last_day"
    ]

    init(pack: KnowledgePack, rules: Rules) {
        self.pack = pack
        self.rules = rules
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: pack.district.timeZone) ?? TimeZone(identifier: "America/New_York")!
        cal.locale = Locale(identifier: "en_US")
        self.calendar = cal

        let site = pack.district.url
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        func page(_ key: String, _ fallback: String) -> String {
            if let p = pack.district.pages?[key], !p.isEmpty { return p }
            return site.isEmpty ? "" : site + fallback
        }
        self.links = DistrictLinks(
            site: site,
            calendar: page("calendar", "/page/district-yearly-calendar/"),
            events:   page("events",   "/events/"),
            hours:    page("hours",    "/page/school-hours/"),
            feed:     page("feed",     "/live-feed/"))

        let short = Self.shortDistrictName(pack.district.name)
        self.districtShort = short.isEmpty ? "the district" : short
        self.allSchoolsLabel = short.isEmpty ? "schools in the district" : short + " schools"

        var words = Self.stopWords
        for w in pack.district.name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted) where w.count > 2 {
            words.insert(w)
        }
        self.stop = words

        self.publishesSchoolSchedule = pack.calendar.contains {
            Self.scheduleKinds.contains($0.kind)
        }
    }

    /// What to say when the district simply has not published the thing being
    /// asked about. Naming the district makes clear it is them and not the
    /// app, and the link is where the answer actually lives.
    func noScheduleAnswer(_ intent: String) -> Answer {
        var t = "\(districtShort) publishes events to its calendar but not its school-day schedule, "
        t += "so I don't know its closings, breaks or early dismissals."
        if !links.calendar.isEmpty {
            t += "\n\nThose are usually on the district's own calendar page."
        }
        return make(t, intent: intent, kind: "no_schedule",
                    sources: [links.calendar, links.site], confidence: 0.6)
    }

    /// "Edison Township Public Schools" -> "Edison". "Conroe ISD" -> "Conroe".
    /// Districts name themselves in half a dozen house styles; what a parent
    /// calls theirs is almost always the first distinctive word or two.
    ///
    /// Mirrors Get-ShortDistrictName in engine/Answer-Query.ps1 and
    /// shortenDistrict in web/engine.js, including the order of the two
    /// passes - qualifiers first, then the kind of body it is.
    static func shortDistrictName(_ full: String) -> String {
        guard !full.isEmpty else { return "" }
        let qualifiers = "\\b(independent|unified|consolidated|community|county|township|city|area|regional|local|joint|union|central|public|charter)\\b"
        let kinds = "\\b(school district|schools district|school system|schools|school|district|isd|usd|cusd|cisd|sd|psd|cs|academy|academies|corporation|corp)\\b"

        var s = full.replacingOccurrences(of: qualifiers, with: " ",
                                          options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: kinds, with: " ",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)

        // Stripping everything means the name was made only of those words.
        // Fall back to what the district actually calls itself.
        if s.isEmpty {
            s = full.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        return s.split(separator: " ").prefix(2).joined(separator: " ")
    }

    // MARK: - Entry point

    func answer(_ query: String, today: Date = Date(), defaultSchoolId: String = "") -> Answer {
        // Before anything else, in every district.
        if var urgent = safetyAnswer(query) {
            urgent.debug.resolver = "safety"
            return urgent
        }
        let lang = languageOf(query)
        if !lang.isEmpty, let l = rules.languages {
            var a = make(lang == "es" ? l.es : lang == "zh" ? l.zh : l.other,
                         intent: "language", kind: lang, sources: [links.site], confidence: 0.9)
            a.debug.resolver = "language"
            return a
        }

        let norm = Self.normalize(query)
        let todayStart = calendar.startOfDay(for: today)

        guard !norm.isEmpty else {
            return make("Ask me anything about \(allSchoolsLabel) - hours, closings, the calendar, absences.",
                        intent: "empty", kind: "empty", confidence: 0,
                        debug: .init(resolver: "empty", topIntent: "", topScore: 0,
                                     dateSlot: "", schoolSlot: "", levelSlot: "",
                                     scheduleSlot: "", breakSlot: ""))
        }

        // The day first: "MLK Day" is a holiday, not a question about MLK
        // school.
        let usual = pack.schools.first { $0.id == defaultSchoolId }
        let date = resolveDate(norm, today: todayStart, school: resolveSchool(norm) ?? usual)
        let rest = date.map { Self.withoutPhrase(norm, $0.phrase) } ?? norm

        // "When do middle schools get out", from a parent whose saved school
        // is an elementary: the question is about the middle schools, and the
        // saved school's half day is not theirs.
        let level = resolveLevel(norm)
        let fits = level == nil || usual?.level.isEmpty != false || usual?.level == level
        let school = resolveSchool(date?.holiday == true ? rest : norm) ?? (fits ? usual : nil)

        let ctx = Context(
            query: query,
            norm: norm,
            today: todayStart,
            school: school,
            level: level,
            date: date,
            scheduleKind: resolveScheduleKind(norm),
            breakName: resolveBreak(norm),
            counting: Self.asksForCount(norm),
            subject: eventSubject(norm),
            eventWords: eventWords(rest)
        )

        let scores = intentScores(norm)
        let top = scores.first

        // Below this, the query is not clearly any intent - retrieval is a
        // better bet than a resolver guessing at a date.
        var resolver = (top?.score ?? 0) >= 3.0 ? (top?.resolver ?? "fact_search") : "fact_search"

        // Asking what the rules ARE is a different question from asking what
        // today is. "What is the snow day policy" was being answered "yes,
        // school is open today".
        if ctx.date == nil, Self.matches(norm, #"\b(policy|policies|procedure|protocol|rules? (for|about|on)|how does .{0,20}work)\b"#) {
            resolver = "fact_search"
        }

        // Slot evidence disambiguates intents that share vocabulary.
        if ctx.breakName != nil, !Self.containsPhrase(norm, "next") {
            resolver = "break_dates"
        } else if (Self.containsPhrase(norm, "next") || Self.containsPhrase(norm, "upcoming")),
                  ctx.scheduleKind != nil, ctx.date == nil {
            resolver = "next_occurrence"
        }

        // Counting or enumerating is the list question, however it is worded.
        // Without this, "how many early dismissal days are in this school
        // year" landed on day_schedule, found no date, and answered about
        // today - "Saturday, November 21 is a Saturday, so there is no
        // school." Keying off the shape of the question is what fixes that
        // for phrasings nobody has thought of yet.
        if Self.oneDayResolvers.contains(resolver), ctx.date == nil {
            if Self.asksForAll(norm),
               ctx.scheduleKind != nil || Self.matches(norm, Self.multiDaySubjectRe) {
                resolver = "list_occurrences"
            } else if Self.asksForCount(norm) {
                // Counting something that is not on the calendar at all -
                // "how many schools are in the district". Still not a
                // question about today.
                resolver = "fact_search"
            }
        }

        // "What about Friday", "when is MLK Day": a day and nothing else is a
        // question about that day.
        // ("Next month" reads as "the next one", and "teachers convention" as
        // a question about teachers.)
        let dayOnly = resolver == "fact_search" ? (top?.score ?? 0) < 3.0
            : resolver == "next_occurrence" ? ctx.scheduleKind == nil
            : resolver == "staff_lookup" && ctx.date?.holiday == true
        if dayOnly, let d = ctx.date, !namesOwnTopic(rest) {
            resolver = d.isRange ? "calendar_list" : "school_status"
        }

        // Questions told apart by their shape. See shapes in the rules.
        let bare = norm.replacingOccurrences(of: "'", with: "")
        let quiet: Set<String> = ["fact_search", "school_status", "calendar_list", "bell_times",
                                  "day_schedule", "list_occurrences", "next_occurrence"]
        let plainQuestion = ctx.scheduleKind == nil && ctx.breakName == nil
        if resolver != "break_dates", (rules.shapes?.backToSchool ?? []).contains(where: { Self.matches(bare, $0) }) {
            resolver = "back_to_school"
        } else if let p = rules.shapes?.schoolList, Self.matches(bare, p), !pack.schools.isEmpty {
            resolver = "school_list"
        } else if ctx.subject != nil, ctx.breakName == nil, resolver != "contact_info", resolver != "staff_lookup",
                  ctx.date != nil || Self.matches(norm, #"\b(when|next|upcoming|time|day|date)\b"#) {
            resolver = "next_event"
        } else if Self.matches(norm, #"\b(next|upcoming)\b"#), ctx.date == nil, plainQuestion, quiet.contains(resolver) {
            // "The next spirit week" is never a question about school today.
            if !ctx.eventWords.isEmpty {
                if Self.matches(norm, #"\b(when|what (day|date|time))\b|^(is there|the next|next|upcoming)\b(?! steps?\b)"#) {
                    resolver = "next_event"
                } else if resolver != "calendar_list" { resolver = "fact_search" }
            } else if Self.matches(norm, #"\bevents?\b"#) { resolver = "calendar_list" }
        } else if plainQuestion, let p = rules.shapes?.notHours, Self.matches(bare, p),
                  resolver == "bell_times" || (resolver == "break_dates" && Self.matches(norm, #"\bwhat time\b"#)) {
            resolver = resolver == "bell_times" ? "next_event" : "fact_search"
        } else if Self.matches(norm, #"\b(first|last) day of (school|classes|the school year)\b"#) {
            resolver = "break_dates"
        } else if resolver == "day_schedule", ctx.date == nil, ctx.scheduleKind != nil,
                  Self.matches(norm, #"\b(schedule|hours|times)\b"#) {
            resolver = "bell_times"
        }

        // A question that names a member of staff is about that person,
        // whatever else it is worded like. "What is Maria Ramsey's email"
        // reaches here as fact_search, because no word list can hold every
        // name in a district; the roster can, so it is asked. Only the two
        // buckets that mean "no better idea" are overridden - a question
        // that already resolved to the calendar or the bell times keeps its
        // answer.
        if resolver == "fact_search" || resolver == "contact_info",
           staffNamesSomeone(norm, school: ctx.school) {
            resolver = "staff_lookup"
        }

        // What parents ask and the collection misses.
        let parent = staffNamesSomeone(norm, school: ctx.school) ? nil : pickParentAnswer(ctx)
        if let parent { resolver = "parent_answer:" + parent.topic.id }

        let debug = Answer.Debug(
            resolver: resolver,
            topIntent: top?.id ?? "",
            topScore: top?.score ?? 0,
            dateSlot: ctx.date.map { "\(Self.iso($0.start))..\(Self.iso($0.end)) (\($0.phrase))" } ?? "",
            schoolSlot: ctx.school?.id ?? "",
            levelSlot: ctx.level ?? "",
            scheduleSlot: ctx.scheduleKind ?? "",
            breakSlot: ctx.breakName ?? ""
        )

        if let parent {
            var found = resolveParentAnswer(ctx, parent)
            found.debug = debug
            return found
        }

        var result: Answer
        switch resolver {
        case "school_status":   result = resolveSchoolStatus(ctx)
        case "day_schedule":    result = resolveDaySchedule(ctx)
        case "bell_times":      result = resolveBellTimes(ctx)
        case "next_occurrence": result = resolveNextOccurrence(ctx)
        case "break_dates":     result = resolveBreakDates(ctx)
        case "calendar_list":   result = resolveCalendarList(ctx)
        case "list_occurrences": result = resolveListOccurrences(ctx)
        case "absence_report":  result = resolveAbsenceReport(ctx)
        case "contact_info":    result = resolveContactInfo(ctx)
        case "staff_lookup":    result = resolveStaffLookup(ctx)
        case "announcements":   result = resolveAnnouncements(ctx)
        case "back_to_school":  result = resolveBackToSchool(ctx)
        case "school_list":     result = resolveSchoolList(ctx)
        case "next_event":      result = resolveNextEvent(ctx)
        default:                result = resolveFactSearch(ctx)
        }
        result.debug = debug
        return result
    }

    // MARK: - Context

    struct Context {
        var query: String
        var norm: String
        var today: Date
        var school: School?
        var level: String?
        var date: DateSlot?
        var scheduleKind: String?
        var breakName: String?
        /// They asked for a number, so the list answer leads with one.
        var counting: Bool = false
        /// The meeting the question names, and the words left once its day
        /// and the filler are taken out.
        var subject: Rules.EventSubject? = nil
        var eventWords: [String] = []
    }

    struct DateSlot {
        var start: Date
        var end: Date
        var isRange: Bool
        var phrase: String
        /// Named by a holiday rather than a date.
        var holiday = false
    }

    // MARK: - Before anything else

    /// Somebody who may be in danger, or may hurt themselves. The app is a
    /// calendar with a question box, and children use it too, so this goes
    /// ahead of every other answer. The words are in the rules file. Nil for
    /// everything else.
    func safetyAnswer(_ query: String) -> Answer? {
        guard let cfg = rules.safety else { return nil }
        let raw = query.lowercased()
        let q = Self.normalize(Self.foldAccents(raw)).replacingOccurrences(of: "'", with: "")
        func hit(_ g: Rules.Safety.Group) -> Bool {
            g.patterns.contains { Self.matches(q, $0) } || g.raw.contains { raw.contains($0) }
        }
        var group: Rules.Safety.Group? = nil
        if hit(cfg.selfHarm) { group = cfg.selfHarm }
        else if !Self.matches(q, cfg.not), hit(cfg.danger) { group = cfg.danger }
        guard let group else { return nil }
        var t = group.text
        if languageOf(query) == "es" || Self.matches(q, #"\bquier[oe]\b"#) { t = cfg.es + "\n\n" + t }
        return make(t, intent: "safety", kind: "safety", confidence: 1)
    }

    /// Drops accents: "mañana" is typed both ways.
    static func foldAccents(_ s: String) -> String {
        s.decomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "[\\u0300-\\u036f]", with: "", options: .regularExpression)
    }

    /// "es", "zh", "other", or "" for a question this app can read.
    func languageOf(_ query: String) -> String {
        guard let cfg = rules.languages else { return "" }
        let raw = query.lowercased()
        let words = Self.foldAccents(raw)
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        func any(_ ranges: [ClosedRange<UInt32>]) -> Int {
            raw.unicodeScalars.filter { s in ranges.contains { $0.contains(s.value) } }.count
        }
        let foreign = any([0x0370...0x1dff, 0x2e80...0xd7ff, 0xf900...0xfaff])
        if foreign >= 2, foreign >= words.count {
            return any([0x4e00...0x9fff]) > 0 && any([0x3040...0x30ff, 0xac00...0xd7af]) == 0 ? "zh" : "other"
        }
        if any([0x1ea0...0x1eff]) > 0 { return "other" }
        if words.contains(where: { cfg.english.contains($0) }) { return "" }
        let hits = words.filter { cfg.spanish.contains($0) }
        return hits.count >= 2 && hits.count * 2 >= words.count && hits.contains { !cfg.weak.contains($0) } ? "es" : ""
    }

    // MARK: - Text normalisation

    static func normalize(_ q: String) -> String {
        var s = q.lowercased()
        s = s.replacingOccurrences(of: "\u{2018}", with: "'")
        s = s.replacingOccurrences(of: "\u{2019}", with: "'")
        s = s.replacingOccurrences(of: "\u{02bc}", with: "'")
        s = s.replacingOccurrences(of: "&", with: " and ")
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789/:'-. ")
        s = String(s.map { allowed.contains($0) ? $0 : " " })
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    static func tokens(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Whole-word phrase containment, so "sun" does not match "sunday".
    static func containsPhrase(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: needle)
            .replacingOccurrences(of: "\\ ", with: "\\s+")
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        return haystack.range(of: pattern, options: .regularExpression) != nil
    }

    static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    static func capture(_ s: String, _ pattern: String) -> [String?]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    /// The question with the words for its day taken out.
    static func withoutPhrase(_ norm: String, _ phrase: String) -> String {
        guard !phrase.isEmpty else { return norm }
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
            .replacingOccurrences(of: "\\ ", with: " ")
            .replacingOccurrences(of: "s(?= |$)", with: "'?s'?", options: .regularExpression)
            .replacingOccurrences(of: " ", with: "\\s+")
        guard let r = norm.range(of: "(?<![a-z0-9])\(escaped)(?![a-z0-9])", options: .regularExpression) else { return norm }
        return norm.replacingCharacters(in: r, with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Does this question name a topic of its own? "What about Tuesday?" does
    /// not; "what about transportation?" does. Anything left after removing
    /// filler, dates and school names counts.
    func namesOwnTopic(_ norm: String) -> Bool {
        var known: Set<String> = ["week", "weekend", "month", "day", "today", "tomorrow", "next", "this", "last"]
        known.formUnion(rules.dateWords.keys)
        known.formUnion(rules.weekdays.keys)
        known.formUnion(rules.months.keys)
        for s in pack.schools { for t in s.matchTerms { known.formUnion(Self.tokens(t)) } }
        return Self.tokens(norm).contains {
            !stop.contains($0) && !known.contains($0) && !Self.matches($0, "^\\d+(st|nd|rd|th)?$")
        }
    }

    // MARK: - The shape of the question

    // Whether someone wants a number, a list, or a yes-or-no about one day is
    // a property of the SHAPE of the question, not of its vocabulary. "How
    // many early dismissals are there this year" and "is today an early
    // dismissal" share every keyword that matters; only the shape separates
    // them. A word list in the rules file will always miss a phrasing. This
    // does not, which is why the routing below keys off it.
    //
    // These four mirror COUNTING_RE, SPAN_RE, ENUMERATE_RE and
    // MULTI_DAY_SUBJECT in web/engine.js, and the same four in
    // engine/Answer-Query.ps1. Change one, change all three.
    static let countingRe =
        "(?:^|[^a-z0-9])(how many|how much|how often|number of|count of)(?:[^a-z0-9]|$)"
    static let spanRe =
        "(?:^|[^a-z0-9])(this (school )?year|the (school )?year|whole year|rest of the|all year|left|remaining)(?:[^a-z0-9]|$)"
    static let enumerateRe =
        "(?:^|[^a-z0-9])(list|every|all the|all of the)(?:[^a-z0-9]|$)"
    static let multiDaySubjectRe =
        "(?:^|[^a-z0-9])(days? off|holidays?|closings?|closures?|no school|half days?|early dismissals?|single sessions?|late starts?|delayed openings?|snow days?)(?:[^a-z0-9]|$)"

    /// Resolvers that answer about one particular day. Any of them reached by
    /// a counting question is a routing mistake, not a hard question.
    static let oneDayResolvers: Set<String> =
        ["school_status", "day_schedule", "bell_times", "fact_search"]

    static func asksForCount(_ norm: String) -> Bool { matches(norm, countingRe) }

    static func asksForAll(_ norm: String) -> Bool {
        matches(norm, countingRe) || matches(norm, enumerateRe) || matches(norm, spanRe)
    }

    // MARK: - Date slot

    // ---- days said in relation to another day

    static let countWords: [String: Int] = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
                                            "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "couple": 2]
    static let countRe = "(?:a (?=couple))?(\\d{1,3}|an|a|one|two|three|four|five|six|seven|eight|nine|ten|couple)( of)?"

    private func day(_ d: Date, _ n: Int) -> Date { calendar.date(byAdding: .day, value: n, to: d)! }

    /// Easter Sunday, by the anonymous Gregorian method.
    private func easter(_ y: Int) -> Date {
        let a = y % 19, b = y / 100, c = y % 100
        let d = b / 4, e = b % 4, f = (b + 8) / 25
        let g = (b - f + 1) / 3, h = (19 * a + b - d - g + 15) % 30
        let i = c / 4, k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7
        let m = (a + 11 * h + 22 * l) / 451, n = h + l - 7 * m + 114
        return calendar.date(from: DateComponents(year: y, month: n / 31, day: n % 31 + 1))!
    }

    /// One year's date for a holiday that moves: see movingHolidays in the
    /// rules.
    private func movingHoliday(_ rule: Rules.MovingHoliday, _ y: Int) -> Date {
        if let n = rule.fromEaster { return day(easter(y), n) }
        let first = calendar.date(from: DateComponents(year: y, month: rule.month, day: 1))!
        func dow(_ d: Date) -> Int { calendar.component(.weekday, from: d) - 1 }
        let d: Date
        if rule.nth > 0 {
            d = day(first, (rule.weekday - dow(first) + 7) % 7 + (rule.nth - 1) * 7)
        } else {
            let last = day(calendar.date(byAdding: .month, value: 1, to: first)!, -1)
            d = day(last, -((dow(last) - rule.weekday + 7) % 7))
        }
        return day(d, rule.after)
    }

    /// A holiday whose date changes every year. Some follow a rule ("the
    /// third Monday in January"). The rest follow another calendar, and are
    /// looked for on the school's own rather than worked out.
    private func holidayDate(_ norm: String, today: Date, school: School?) -> DateSlot? {
        let q = norm.replacingOccurrences(of: "'", with: "")
        let moving = rules.movingHolidays ?? [:], listed = rules.calendarHolidays ?? [:]
        let names = (Array(moving.keys) + Array(listed.keys)).sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
        guard let n = names.first(where: { Self.containsPhrase(q, $0) }) else { return nil }
        let dates: [Date]
        if let rule = moving[n] {
            let y = calendar.component(.year, from: today)
            dates = [y - 1, y, y + 1].map { movingHoliday(rule, $0) }
        } else {
            dates = pack.calendar.filter { e in
                guard Self.scheduleKinds.contains(e.kind) || e.kind == "check" else { return false }
                guard e.scope == "district" || (school.map { e.schoolIds.contains($0.id) } ?? false) else { return false }
                let title = e.title.lowercased()
                return listed[n]!.contains { title.contains($0) }
            }.compactMap { parsePackDate($0.date) }
        }
        // The likeliest of them: a past one costs three times as much.
        func score(_ d: Date) -> Double {
            // Whole days: the clocks changing in between is not part of a day.
            let delta = (d.timeIntervalSince(today) / 86400.0).rounded()
            return delta >= -3 ? abs(delta) : abs(delta) * 3
        }
        guard let d = dates.min(by: { score($0) < score($1) }) else { return nil }
        return DateSlot(start: d, end: d, isRange: false, phrase: n, holiday: true)
    }

    /// "in 3 days", "a week from Monday", "two weeks ago", "the day after
    /// Christmas", "the Friday after Thanksgiving", "the week of April 5".
    /// These used to be read as today, because the words around the day were
    /// not understood and the day itself was never found.
    private func relativeDate(_ norm: String, today: Date, school: School?) -> DateSlot? {
        let num = Self.countRe, edge = "(?<![a-z0-9])"
        func count(_ w: String?) -> Int { Self.countWords[w ?? ""] ?? Int(w ?? "") ?? 0 }
        func one(_ d: Date, _ g: [String?], _ holiday: Bool = false) -> DateSlot {
            DateSlot(start: d, end: d, isRange: false, phrase: g[0] ?? "", holiday: holiday)
        }
        if let g = Self.capture(norm, edge + "in " + num + " (day|week)s?(?![a-z0-9])") {
            return one(day(today, count(g[1]) * (g[3] == "week" ? 7 : 1)), g)
        }
        if let g = Self.capture(norm, edge + num + " (day|week)s? ago(?![a-z0-9])") {
            return one(day(today, -count(g[1]) * (g[3] == "week" ? 7 : 1)), g)
        }

        // Something counted from another day, which is worked out on its own.
        var holiday = false
        func from(_ rest: String?) -> Date? {
            let rest = rest ?? ""
            if Self.matches(rest, "^now(?![a-z0-9])") { return today }
            guard let r = resolveDate(rest, today: today, school: school), !r.isRange else { return nil }
            holiday = r.holiday
            return r.start
        }
        if let g = Self.capture(norm, edge + num + " (day|week)s? (before|after|from) (.+)$"), let r = from(g[5]) {
            let n = count(g[1]) * (g[3] == "week" ? 7 : 1)
            return one(day(r, g[4] == "before" ? -n : n), g, holiday)
        }
        if let g = Self.capture(norm, edge + "day (before|after) (.+)$"), let r = from(g[2]) {
            return one(day(r, g[1] == "before" ? -1 : 1), g, holiday)
        }
        if let g = Self.capture(norm, edge + "week (of|before|after) (.+)$"), let r = from(g[2]) {
            let s = day(weekStart(r), g[1] == "of" ? 0 : g[1] == "before" ? -7 : 7)
            return DateSlot(start: s, end: day(s, 6), isRange: true, phrase: "the week of " + dateShort(s))
        }
        let names = rules.weekdays.keys.sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        if let g = Self.capture(norm, edge + "(" + names + ") (before|after) (.+)$"), let r = from(g[3]) {
            let gap = (calendar.component(.weekday, from: r) - 1 - (rules.weekdays[g[1] ?? ""] ?? 0) + 7) % 7
            let back = gap == 0 ? 7 : gap
            return one(day(r, g[2] == "before" ? -back : 7 - back % 7), g, holiday)
        }
        return nil
    }

    func resolveDate(_ norm: String, today: Date, school: School? = nil) -> DateSlot? {
        // "How many days off in three weeks" counts; it does not name a day.
        if !Self.asksForCount(norm), let rel = relativeDate(norm, today: today, school: school) { return rel }

        if Self.containsPhrase(norm, "last week") {
            let s = day(weekStart(today), -7)
            return DateSlot(start: s, end: day(s, 6), isRange: true, phrase: "last week")
        }
        if Self.containsPhrase(norm, "last month") {
            let first = calendar.date(from: calendar.dateComponents([.year, .month], from: today))!
            return DateSlot(start: calendar.date(byAdding: .month, value: -1, to: first)!, end: day(first, -1),
                            isRange: true, phrase: "last month")
        }

        // 1. week / month ranges
        if Self.containsPhrase(norm, "next week") {
            let s = calendar.date(byAdding: .day, value: 7, to: weekStart(today))!
            return DateSlot(start: s, end: calendar.date(byAdding: .day, value: 6, to: s)!,
                            isRange: true, phrase: "next week")
        }
        if Self.containsPhrase(norm, "this week") {
            let s = weekStart(today)
            return DateSlot(start: s, end: calendar.date(byAdding: .day, value: 6, to: s)!,
                            isRange: true, phrase: "this week")
        }
        if Self.containsPhrase(norm, "next month") {
            let first = calendar.date(from: calendar.dateComponents([.year, .month], from: today))!
            let s = calendar.date(byAdding: .month, value: 1, to: first)!
            let e = calendar.date(byAdding: .day, value: -1, to: calendar.date(byAdding: .month, value: 1, to: s)!)!
            return DateSlot(start: s, end: e, isRange: true, phrase: "next month")
        }
        if Self.containsPhrase(norm, "this month") {
            let s = calendar.date(from: calendar.dateComponents([.year, .month], from: today))!
            let e = calendar.date(byAdding: .day, value: -1, to: calendar.date(byAdding: .month, value: 1, to: s)!)!
            return DateSlot(start: s, end: e, isRange: true, phrase: "this month")
        }

        // 2. relative day words, longest first so "day after tomorrow" wins
        for key in rules.dateWords.keys.sorted(by: { $0.count > $1.count }) {
            if Self.containsPhrase(norm, key) {
                let d = calendar.date(byAdding: .day, value: rules.dateWords[key]!.offsetDays, to: today)!
                return DateSlot(start: d, end: d, isRange: false, phrase: key)
            }
        }

        // 3. month + day, either order
        let monthNames = rules.months.keys.sorted { $0.count > $1.count }
        let alt = monthNames.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")

        if let g = Self.capture(norm, "(?<![a-z])(\(alt))\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?(?![0-9])"),
           let mName = g[1], let dStr = g[2], let mo = rules.months[mName], let day = Int(dStr) {
            if let d = resolveMonthDay(month: mo, day: day, year: g.count > 3 ? Int(g[3] ?? "") : nil, today: today) {
                return DateSlot(start: d, end: d, isRange: false, phrase: "\(mName) \(dStr)")
            }
        }
        if let g = Self.capture(norm, "(?<![0-9])(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:of\\s+)?(\(alt))\\.?(?:\\s*,?\\s*(\\d{4}))?(?![0-9])"),
           let dStr = g[1], let mName = g[2], let mo = rules.months[mName], let day = Int(dStr) {
            if let d = resolveMonthDay(month: mo, day: day, year: g.count > 3 ? Int(g[3] ?? "") : nil, today: today) {
                return DateSlot(start: d, end: d, isRange: false, phrase: "\(dStr) \(mName)")
            }
        }

        // 4. bare month name = that whole month.
        //    Checked BEFORE the numeric form, matching the order in
        //    engine/Answer-Query.ps1. The two only disagree on a query
        //    carrying both a month word and an M/D number, but the engines
        //    are only an oracle for each other if they stay in step.
        for n in monthNames where Self.containsPhrase(norm, n) {
            let mo = rules.months[n]!
            var comps = calendar.dateComponents([.year, .month], from: today)
            var year = comps.year!
            if mo < comps.month! - 6 { year += 1 }
            comps = DateComponents(year: year, month: mo, day: 1)
            guard let s = calendar.date(from: comps) else { continue }
            let e = calendar.date(byAdding: .day, value: -1, to: calendar.date(byAdding: .month, value: 1, to: s)!)!
            return DateSlot(start: s, end: e, isRange: true, phrase: n)
        }

        // 5. numeric M/D, M/D/YY
        if let g = Self.capture(norm, "(?<![0-9])(\\d{1,2})[/\\-](\\d{1,2})(?:[/\\-](\\d{2,4}))?(?![0-9])"),
           let mStr = g[1], let dStr = g[2], let mo = Int(mStr), let day = Int(dStr) {
            var year: Int? = nil
            if g.count > 3, let yStr = g[3], var y = Int(yStr) {
                if y < 100 { y += 2000 }
                year = y
            }
            if let d = resolveMonthDay(month: mo, day: day, year: year, today: today) {
                return DateSlot(start: d, end: d, isRange: false, phrase: "\(mStr)/\(dStr)")
            }
        }

        // 5b. named holidays. Longest name first, so "christmas eve" is not
        //     swallowed by "christmas". These are days nobody puts on a
        //     school calendar - the calendar has "Winter Recess", not
        //     "Christmas Eve" - but which parents ask about by name. Without
        //     this, "is there school on christmas eve" found no date at all
        //     and was answered about today.
        for n in (rules.holidays ?? [:]).keys.sorted(by: { $0.count > $1.count })
        where Self.containsPhrase(norm, n) {
            guard let md = rules.holidays?[n], md.count >= 2 else { continue }
            if let d = resolveMonthDay(month: md[0], day: md[1], year: nil, today: today) {
                return DateSlot(start: d, end: d, isRange: false, phrase: n, holiday: true)
            }
        }
        if let moved = holidayDate(norm, today: today, school: school) { return moved }

        // 6. weekday names. "next friday" = first Friday strictly after today;
        //    bare / "this" friday = first Friday from today onward.
        for n in rules.weekdays.keys.sorted(by: { $0.count > $1.count }) where Self.containsPhrase(norm, n) {
            let target = rules.weekdays[n]!     // Sunday = 0, matching .weekday - 1
            let isNext = Self.matches(norm, "(?<![a-z])next\\s+\(NSRegularExpression.escapedPattern(for: n))")
            if Self.matches(norm, "(?<![a-z])(last|past)\\s+\(NSRegularExpression.escapedPattern(for: n))") {
                let gap = (calendar.component(.weekday, from: today) - 1 - target + 7) % 7
                let p = day(today, -(gap == 0 ? 7 : gap))
                return DateSlot(start: p, end: p, isRange: false, phrase: "last \(n)")
            }
            let d = nextWeekday(from: today, weekday: target, strictlyAfter: isNext)
            return DateSlot(start: d, end: d, isRange: false, phrase: isNext ? "next \(n)" : n)
        }

        // 7. the weekend: this one, unless they said next
        if Self.containsPhrase(norm, "weekend") {
            let next = Self.containsPhrase(norm, "next weekend")
            let sunday = calendar.component(.weekday, from: today) == 1
            let s = sunday && !next ? today
                : day(nextWeekday(from: today, weekday: 6, strictlyAfter: false), next ? 7 : 0)
            return DateSlot(start: s, end: sunday && !next ? s : day(s, 1), isRange: true,
                            phrase: next ? "next weekend" : "this weekend")
        }

        return nil
    }

    /// Picks the year that makes a bare "march 10" read naturally: future
    /// readings are cheap, past ones cost triple, so in November "march 10"
    /// means next March.
    func resolveMonthDay(month: Int, day: Int, year: Int?, today: Date) -> Date? {
        guard month >= 1, month <= 12, day >= 1, day <= 31 else { return nil }
        if let y = year, y > 0 {
            return calendar.date(from: DateComponents(year: y, month: month, day: day))
        }
        let thisYear = calendar.component(.year, from: today)
        var best: Date? = nil
        var bestScore = Double.greatestFiniteMagnitude
        for y in [thisYear - 1, thisYear, thisYear + 1] {
            guard let cand = calendar.date(from: DateComponents(year: y, month: month, day: day)) else { continue }
            // Reject rolled-over dates (Feb 30 becomes Mar 2).
            guard calendar.component(.month, from: cand) == month,
                  calendar.component(.day, from: cand) == day else { continue }
            let delta = cand.timeIntervalSince(today) / 86400.0
            let score = delta >= -3 ? abs(delta) : abs(delta) * 3
            if score < bestScore { bestScore = score; best = cand }
        }
        return best
    }

    /// Monday-based week start, matching the PowerShell oracle.
    func weekStart(_ d: Date) -> Date {
        let dow = calendar.component(.weekday, from: d) - 1   // Sunday = 0
        let back = dow == 0 ? 6 : dow - 1
        return calendar.date(byAdding: .day, value: -back, to: calendar.startOfDay(for: d))!
    }

    func nextWeekday(from: Date, weekday: Int, strictlyAfter: Bool) -> Date {
        let start = strictlyAfter ? calendar.date(byAdding: .day, value: 1, to: from)! : from
        for i in 0..<8 {
            let d = calendar.date(byAdding: .day, value: i, to: start)!
            if calendar.component(.weekday, from: d) - 1 == weekday { return calendar.startOfDay(for: d) }
        }
        return from
    }

    // MARK: - Other slots

    func resolveSchool(_ norm: String) -> School? {
        var best: School? = nil
        var bestLen = 0
        for s in pack.schools {
            for term in s.matchTerms where term.count > bestLen {
                if Self.containsPhrase(norm, term) { best = s; bestLen = term.count }
            }
        }
        return best
    }

    /// Like containsPhrase, but lets the last word be plural. "How many late
    /// starts this year" was finding no schedule kind at all, because the
    /// list holds "late start" and the whole-word match stopped at the "s".
    /// Listing every plural by hand is the treadmill; allowing one is not.
    static func containsPhrasePlural(_ hay: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: needle)
            .replacingOccurrences(of: "\\ ", with: "\\s+")
        return matches(hay, "(?:^|[^a-z0-9])\(escaped)(?:es|s)?(?:[^a-z0-9]|$)")
    }

    /// Squash repeated letters: "dissmisal" and "dismissal" both become
    /// "dismisal". Doubled or dropped double letters are far and away the
    /// commonest typo in these particular words, and a parent typing
    /// "dissmisal" means exactly what a parent typing "dismissal" means.
    static func squashDoubles(_ s: String) -> String {
        s.replacingOccurrences(of: "([a-z])\\1+", with: "$1", options: .regularExpression)
    }

    /// The longest matching word wins, so "early dismissal" beats "early".
    /// Exact matches are tried across the whole list first; only if nothing
    /// matches at all is the typo-tolerant pass used, and then only on words
    /// of six letters or more - on short words squashing destroys meaning,
    /// and a day "off" is not a day "of".
    static func longestMapMatch(_ norm: String, _ map: [String: [String]]) -> String? {
        // In a fixed order: a dictionary's own changes from one launch to the
        // next, and "single session" is listed under two kinds of day.
        var best: String? = nil
        var bestLen = 0
        for (key, words) in map.sorted(by: { $0.key < $1.key }) {
            for w in words where w.count > bestLen && containsPhrasePlural(norm, w) {
                best = key; bestLen = w.count
            }
        }
        if best != nil { return best }

        let squashed = squashDoubles(norm)
        for (key, words) in map.sorted(by: { $0.key < $1.key }) {
            for w in words where w.count > bestLen {
                guard w.filter({ $0.isLetter }).count >= 6 else { continue }
                if containsPhrasePlural(squashed, squashDoubles(w)) {
                    best = key; bestLen = w.count
                }
            }
        }
        return best
    }

    func resolveLevel(_ norm: String) -> String? {
        Self.longestMapMatch(norm, rules.levelWords)
    }

    func resolveScheduleKind(_ norm: String) -> String? {
        Self.longestMapMatch(norm, rules.scheduleWords)
    }

    func resolveBreak(_ norm: String) -> String? {
        Self.longestMapMatch(norm, rules.breaks)
    }

    // MARK: - Intent scoring

    struct ScoredIntent {
        var id: String
        var resolver: String
        var priority: Double
        var score: Double
    }

    func intentScores(_ norm: String) -> [ScoredIntent] {
        let toks = Set(Self.tokens(norm))
        var out: [ScoredIntent] = []

        for intent in rules.intents {
            // requireAny is a hard gate for intents whose patterns must be
            // broad: without it, "who do I contact about bullying" matches
            // absence_report's who/contact shape.
            if let req = intent.requireAny, !req.isEmpty {
                if !req.contains(where: { Self.containsPhrase(norm, $0) }) {
                    out.append(.init(id: intent.id, resolver: intent.resolver,
                                     priority: intent.priority, score: 0))
                    continue
                }
            }

            var score = 0.0
            for (k, w) in intent.keywords {
                if k.contains(" ") {
                    if Self.containsPhrase(norm, k) { score += w }
                } else if toks.contains(k) {
                    score += w
                }
            }
            for p in intent.patterns where Self.matches(norm, p) {
                score += 8.0
            }
            out.append(.init(id: intent.id, resolver: intent.resolver,
                             priority: intent.priority, score: score))
        }

        return out.sorted {
            $0.score != $1.score ? $0.score > $1.score : $0.priority > $1.priority
        }
    }

    // MARK: - Calendar lookup

    static func iso(_ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "America/New_York")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    func parsePackDate(_ s: String) -> Date? {
        guard s.count == 10 else { return nil }
        let p = s.split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        return calendar.date(from: DateComponents(year: y, month: m, day: d))
    }

    func entries(on date: Date, school: School?) -> [CalendarEntry] {
        // Dates written yyyy-MM-dd sort as text, which is far quicker than
        // reading each one.
        let key = Self.iso(calendar.startOfDay(for: date))
        return pack.calendar.filter { e in
            guard e.date <= key, (e.endDate.isEmpty ? e.date : e.endDate) >= key else { return false }
            if e.scope == "district" { return true }
            guard let sid = school?.id else { return false }
            return e.schoolIds.contains(sid)
        }
    }

    var schoolYearEnd: Date? {
        pack.calendar
            .filter { $0.scope == "district" }
            .compactMap { parsePackDate($0.endDate) ?? parsePackDate($0.date) }
            .max()
    }

    /// The first day this calendar can speak for. A district read live has
    /// nothing from before the day it was read, and "yes, open" about a
    /// holiday last month is as wrong as one about next month.
    var calendarStart: String {
        guard let first = pack.calendar.filter({ $0.scope == "district" }).map(\.date).min() else { return "" }
        guard let made = pack.generatedDate else { return first }
        return min(first, Self.iso(made))
    }

    struct DayInfo {
        var kind: DayKind
        var reason: String
        var entry: CalendarEntry?
        var alert: ClosingAlert? = nil
    }

    /// The live alert that decides `date`, if there is one: highest rank
    /// first, then the most recently posted.
    ///
    /// A district alert applies to everyone; a school's own alert applies only
    /// to that school, so a water main break at Lincoln never answers "is
    /// there school tomorrow" for a Woodbrook parent.
    func alert(on date: Date, school: School?) -> ClosingAlert? {
        let key = Self.iso(calendar.startOfDay(for: date))
        let sid = school?.id
        let mine = (pack.alerts ?? [])
            .filter { a in
                guard a.date == key, a.rank > 0 else { return false }
                guard let asid = a.schoolId, !asid.isEmpty else { return true }
                return asid == sid
            }
        func posted(_ a: ClosingAlert) -> Date { a.postedDate ?? .distantPast }
        let best = mine.max { lhs, rhs in
            lhs.rank != rhs.rank ? lhs.rank < rhs.rank : posted(lhs) < posted(rhs)
        }

        // Closed at two o'clock, "two-hour delay" at seven, and not a word
        // about the closing. The later post is probably the right one, but
        // "probably" is not enough to send a child out of the door.
        if let best, best.kind == "closed",
           var later = mine.first(where: {
               ($0.kind == "delayed_opening" || $0.kind == "early_dismissal")
                   && ($0.schoolId ?? "") == (best.schoolId ?? "") && posted($0) > posted(best)
           }) {
            later.kind = "check"
            return later
        }
        return best
    }

    func dayInfo(_ date: Date, school: School?) -> DayInfo {
        let wd = calendar.component(.weekday, from: date)   // 1 = Sunday
        if wd == 1 || wd == 7 { return DayInfo(kind: .weekend, reason: "", entry: nil) }

        // A live alert outranks the published calendar: a snow closing is
        // exactly the case where the calendar says "normal full day" and is
        // wrong.
        if let a = alert(on: date, school: school) {
            var reason = a.text
            if reason.count > 160 { reason = String(reason.prefix(157)) + "..." }
            if a.kind != "open" {
                return DayInfo(kind: DayKind(rawValue: a.kind) ?? .check, reason: reason, entry: nil, alert: a)
            }

            // "Schools will be open Monday" on a Monday the calendar has off:
            // a make-up day, or a post about something else. Not the app's to
            // settle.
            let published = calendarInfo(date, school: school).kind
            return published == .regular || published == .unknown
                ? DayInfo(kind: .regular, reason: "", entry: nil, alert: a)
                : DayInfo(kind: .check, reason: reason, entry: nil, alert: a)
        }
        return calendarInfo(date, school: school)
    }

    /// What the published calendar alone says about a weekday.
    func calendarInfo(_ date: Date, school: School?) -> DayInfo {
        let es = entries(on: date, school: school)

        // A closure beats a shortened day: if both are listed there is no school.
        if let e = es.first(where: { $0.kind == "closed" || $0.kind == "break" }) {
            return DayInfo(kind: .closed, reason: e.title, entry: e)
        }
        if let e = es.first(where: { $0.kind == "no_school_students" }) {
            return DayInfo(kind: .closed, reason: e.title, entry: e)
        }
        if let e = es.first(where: { $0.kind == "early_dismissal" || $0.kind == "single_session" }) {
            return DayInfo(kind: .earlyDismissal, reason: e.title, entry: e)
        }
        if let e = es.first(where: { $0.kind == "delayed_opening" }) {
            return DayInfo(kind: .delayedOpening, reason: e.title, entry: e)
        }
        if let e = es.first(where: { $0.kind == "check" }) {
            return DayInfo(kind: .check, reason: e.title, entry: e)
        }

        // Past the published year (summer), say so rather than claim "open".
        if let end = schoolYearEnd, date > end {
            return DayInfo(kind: .unknown, reason: "after the published school year", entry: nil)
        }
        if Self.iso(date) < calendarStart {
            return DayInfo(kind: .unknown, reason: "before my calendar starts", entry: nil)
        }
        return DayInfo(kind: .regular, reason: "", entry: nil)
    }

    /// The next day students are in school, from `from` on, and the weekdays
    /// off that were passed over on the way. Nil when the calendar runs out.
    func nextOpenDay(_ from: Date, school: School?) -> (date: Date, info: DayInfo, off: [(Date, DayInfo)])? {
        var off: [(Date, DayInfo)] = []
        for i in 0..<150 {
            let d = day(from, i)
            let info = dayInfo(d, school: school)
            switch info.kind {
            case .unknown: return nil
            case .regular, .earlyDismissal, .delayedOpening: return (d, info, off)
            case .weekend: continue
            default: off.append((d, info))
            }
        }
        return nil
    }

    struct SomeSchools {
        var info: DayInfo? = nil
        var note = "", lines = ""
    }

    /// A question that names no school, on a day that is different at some of
    /// them. Conference half days are the usual one: every elementary school
    /// goes home early and the high schools do not.
    ///
    /// `info` when the question names a level and the whole of it agrees;
    /// `note` and `lines` when only some schools differ.
    func someSchools(_ date: Date, _ ctx: Context) -> SomeSchools {
        let none = SomeSchools()
        guard ctx.school == nil else { return none }
        let odd = pack.schools.map { ($0, dayInfo(date, school: $0)) }
            .filter { [.closed, .earlyDismissal, .delayedOpening].contains($0.1.kind) }
        guard !odd.isEmpty else { return none }
        if let level = ctx.level {
            let mine = pack.schools.filter { $0.level == level }
            let hit = odd.filter { $0.0.level == level }
            guard let first = hit.first else { return none }
            if hit.count == mine.count, hit.allSatisfy({ $0.1.kind == first.1.kind }) { return SomeSchools(info: first.1) }
        }
        var lines: [String] = []
        for (kind, word) in [(DayKind.closed, "Closed"), (.delayedOpening, "Delayed opening"), (.earlyDismissal, "Early dismissal")] {
            let those = odd.filter { $0.1.kind == kind }.map { $0.0 }
            if those.isEmpty { continue }
            var names: [String] = [], seen: Set<String> = []
            for s in those where seen.insert(s.level).inserted {
                let here = those.filter { $0.level == s.level }
                if here.count == pack.schools.filter({ $0.level == s.level }).count { names.append(levelLabel(s.level)) }
                else { names += here.map(\.shortName) }
            }
            lines.append("\(word): \(names.joined(separator: ", ")).")
        }
        let joined = lines.joined(separator: " ")
        return SomeSchools(note: "\nNot every school is the same that day. " + joined, lines: joined)
    }

    /// "Is school closed tomorrow?" is the same question the other way up, and
    /// "Yes - schools are open" is read as a yes by somebody in a hurry.
    private static func asksIfClosed(_ n: String) -> Bool {
        matches(n, #"\b(closed|closing|cancel+ed|snow day|day off|school off|have off|off (today|tomorrow|from|on|for)|a holiday|no school)\b"#) &&
            (matches(n, #"\bno school\b"#) || !matches(n, #"\bopen\b|\b(there|have|be) school\b"#))
    }

    /// The same for a screen, which has no question to go with the day:
    /// "Early dismissal: Elementary schools (K-5)." Empty when every school
    /// has the same day.
    func notEverySchool(on date: Date) -> String {
        someSchools(date, Context(query: "", norm: "", today: date)).lines
    }

    // MARK: - Bells

    static func format12(_ hhmm: String) -> String {
        let p = hhmm.split(separator: ":")
        guard p.count == 2, let h = Int(p[0]), let m = Int(p[1]) else { return hhmm }
        let ap = h >= 12 ? "PM" : "AM"
        var h12 = h % 12
        if h12 == 0 { h12 = 12 }
        return String(format: "%d:%02d %@", h12, m, ap)
    }

    /// The three levels nearly every district has. Anything beyond them -
    /// an academy, a preschool, a career centre - is named by the district
    /// itself in its own file, because "Edison Success Academy" is not a
    /// thing any other district has.
    static let genericLevelLabels: [String: String] = [
        "elementary": "Elementary schools",
        "middle": "Middle schools",
        "high": "High schools"
    ]

    static func titleCase(_ s: String) -> String {
        let spaced = s.replacingOccurrences(of: "[_-]+", with: " ", options: .regularExpression)
        return spaced.split(separator: " ", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// Static form, for views that hold a pack but not an engine.
    static func levelLabel(_ level: String, labels: [String: String]?) -> String {
        if let own = labels?[level], !own.isEmpty { return own }
        return genericLevelLabels[level] ?? titleCase(level)
    }

    func levelLabel(_ level: String) -> String {
        Self.levelLabel(level, labels: pack.district.levelLabels)
    }

    func bellLines(_ ctx: Context, dayKind: DayKind) -> String {
        var levels: [String]
        if let l = ctx.level { levels = [l] }
        else if let s = ctx.school { levels = [s.level] }
        else { levels = ["elementary", "middle", "high"] }

        var lines: [String] = []
        for lvl in levels {
            for b in pack.bells where b.level == lvl {
                guard let span = b.span(for: dayKind), !span.start.isEmpty else { continue }
                let line = "\(levelLabel(lvl)): \(Self.format12(span.start)) to \(Self.format12(span.end))"
                if !lines.contains(line) { lines.append(line) }
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Formatting

    private func fmt(_ pattern: String, _ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = pattern
        return f.string(from: d)
    }

    /// Alert text is quoted verbatim from the district and often already ends
    /// in punctuation; don't produce "December 10..".
    static func terminated(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let last = t.last else { return "" }
        return ".!?".contains(last) ? t : t + "."
    }

    func dateLong(_ d: Date) -> String  { fmt("EEEE, MMMM d, yyyy", d) }
    func dateShort(_ d: Date) -> String { fmt("EEE, MMM d", d) }
    func weekdayName(_ d: Date) -> String { fmt("EEEE", d) }

    func dateRange(_ s: Date, _ e: Date) -> String {
        if calendar.isDate(s, inSameDayAs: e) { return dateLong(s) }
        let sy = calendar.component(.year, from: s), ey = calendar.component(.year, from: e)
        let sm = calendar.component(.month, from: s), em = calendar.component(.month, from: e)
        if sy == ey && sm == em {
            return "\(fmt("MMMM", s)) \(calendar.component(.day, from: s))-\(calendar.component(.day, from: e)), \(sy)"
        }
        if sy == ey { return "\(fmt("MMMM d", s)) - \(fmt("MMMM d", e)), \(sy)" }
        return "\(fmt("MMMM d, yyyy", s)) - \(fmt("MMMM d, yyyy", e))"
    }

    func make(_ text: String, intent: String, kind: String, sources: [String] = [],
              confidence: Double = 0.8, schoolId: String = "",
              debug: Answer.Debug = .init(resolver: "", topIntent: "", topScore: 0, dateSlot: "",
                                          schoolSlot: "", levelSlot: "", scheduleSlot: "", breakSlot: "")) -> Answer {
        var seen = Set<String>()
        let uniq = sources.filter { !$0.isEmpty && seen.insert($0).inserted }
        return Answer(text: text, intent: intent, kind: kind, sources: uniq,
                      confidence: confidence, schoolId: schoolId, debug: debug)
    }

    // MARK: - Resolver: school status

    /// The question points at some particular day - "on", "the day of", a
    /// holiday, a break - but no date could be worked out of it.
    func asksAboutSomeOtherDay(_ norm: String) -> Bool {
        (rules.dayHints ?? []).contains { norm.contains($0) }
    }

    /// For a day that may be off: what was found, and where to make sure.
    func checkAnswer(_ info: DayInfo, date: Date, ctx: Context, intent: String, sources: [String]) -> Answer {
        let label = ctx.school?.name ?? allSchoolsLabel
        let isAre = ctx.school != nil ? "is" : "are"
        let found = info.alert != nil
            ? "This announcement may be about that day: \"\(Self.terminated(info.reason))\" Check with the district to be sure."
            : "The calendar lists \"\(info.reason)\", which may be a day off. Check the district calendar to be sure."
        return make("I can't tell whether \(label) \(isAre) open on \(dateLong(date)). " + found,
                    intent: intent, kind: "check", sources: sources, confidence: 0.4)
    }

    func resolveSchoolStatus(_ ctx: Context) -> Answer {
        // Falling back to today here is how "is there school on some random
        // day" got answered "Yes - schools are open on Monday, November 23."
        // Confident, specific, and about a day nobody asked about. Saying
        // plainly that the day was not understood is worth more.
        if ctx.date == nil, asksAboutSomeOtherDay(ctx.norm) {
            return make("I'm not sure which day you mean. Try naming the date - "
                        + "\"is there school on December 24\" - or ask about today or tomorrow.",
                        intent: "school_status", kind: "unclear_date",
                        sources: [links.calendar], confidence: 0.2)
        }

        // Without a published schedule, every weekday looks like a normal
        // school day, so this would answer "yes, open" on Thanksgiving.
        guard publishesSchoolSchedule else { return noScheduleAnswer("school_status") }

        let slot = ctx.date ?? DateSlot(start: ctx.today, end: ctx.today, isRange: false, phrase: "today")
        let label = ctx.school?.name ?? allSchoolsLabel
        let isAre = ctx.school != nil ? "is" : "are"

        if slot.isRange {
            var lines: [String] = []
            var d = slot.start
            while d <= slot.end {
                let info = dayInfo(d, school: ctx.school)
                if info.kind != .weekend {
                    let desc: String
                    switch info.kind {
                    case .closed:         desc = "closed - \(info.reason)"
                    case .earlyDismissal: desc = "early dismissal - \(info.reason)"
                    case .delayedOpening: desc = "delayed opening - \(info.reason)"
                    case .check:          desc = "check the \(info.alert != nil ? "announcement" : "calendar") - \(info.reason)"
                    case .regular:        desc = "normal full day"
                    default:              desc = "no calendar entry"
                    }
                    lines.append("\(dateShort(d)): \(desc)")
                }
                d = calendar.date(byAdding: .day, value: 1, to: d)!
            }
            if lines.isEmpty {
                return make("There is no school \(slot.phrase.contains("weekend") ? slot.phrase : "on a weekend").",
                            intent: "school_status", kind: "weekend", sources: [links.calendar], confidence: 0.95)
            }
            return make("\(label) for \(slot.phrase):\n" + lines.joined(separator: "\n"),
                        intent: "school_status", kind: "range",
                        sources: [links.events],
                        schoolId: ctx.school?.id ?? "")
        }

        let date = slot.start
        var info = dayInfo(date, school: ctx.school)
        let some = info.kind == .regular ? someSchools(date, ctx) : SomeSchools()
        if let i = some.info { info = i }
        var src: [String] = []
        if let e = info.entry { src.append(e.url) }
        if info.alert != nil { src.append(links.feed) }
        src.append(links.calendar)

        // An announcement is worth marking as one - a parent should see that
        // this came from the district saying so today, not from the calendar.
        var alertNote = ""
        if let a = info.alert {
            if let p = a.postedDate {
                alertNote = "\nDistrict announcement posted \(fmt("EEE MMM d, h:mm a", p))."
            } else {
                alertNote = "\nFrom a district announcement."
            }
        }

        let yes = Self.asksIfClosed(ctx.norm) ? "No" : "Yes", no = yes == "Yes" ? "No" : "Yes"
        switch info.kind {
        case .weekend:
            return make("\(dateLong(date)) is a \(weekdayName(date)), so there is no school.",
                        intent: "school_status", kind: "weekend", sources: src, confidence: 0.95)
        case .closed:
            var t = "\(no) - \(label) \(isAre) closed on \(dateLong(date))."
            if !info.reason.isEmpty { t += " Reason: " + Self.terminated(info.reason) }
            // Days kept back in case a snow day has to be made up.
            if info.entry != nil, Self.matches(info.reason.lowercased(), "\\bmake[- ]?up\\b") {
                t += " The district may hold school that day to make up for an emergency closing, so check closer to it."
            }
            t += alertNote
            return make(t, intent: "school_status", kind: "closed", sources: src, confidence: 0.95)
        case .earlyDismissal:
            var t = "\(yes) - \(label) \(isAre) open on \(dateLong(date)), but it is an early dismissal day (\(info.reason))."
            let bl = bellLines(ctx, dayKind: .earlyDismissal)
            if !bl.isEmpty { t += "\n" + bl }
            return make(t, intent: "school_status", kind: "early_dismissal", sources: src, confidence: 0.9)
        case .delayedOpening:
            var t = "\(yes) - \(label) \(isAre) open on \(dateLong(date)), on a delayed opening (\(info.reason))."
            let bl = bellLines(ctx, dayKind: .delayedOpening)
            if !bl.isEmpty { t += "\n" + bl }
            t += alertNote
            return make(t, intent: "school_status", kind: "delayed_opening", sources: src, confidence: 0.9)
        case .regular:
            return make("\(yes) - \(label) \(isAre) open on \(dateLong(date)), a normal full day." + some.note + alertNote,
                        intent: "school_status", kind: "open", sources: src, confidence: 0.85)
        case .check:
            return checkAnswer(info, date: date, ctx: ctx, intent: "school_status", sources: src)
        case .unknown:
            return unknownDay(info, date, intent: "school_status", sources: src)
        }
    }

    /// For a day outside the calendar the app has.
    func unknownDay(_ info: DayInfo, _ date: Date, intent: String, sources: [String]) -> Answer {
        make("I don't have a calendar entry for \(dateLong(date)) (\(info.reason)). Check the district calendar to be sure.",
             intent: intent, kind: "unknown", sources: sources, confidence: 0.4)
    }

    // MARK: - Resolver: day schedule

    func resolveDaySchedule(_ ctx: Context) -> Answer {
        let asked = ctx.scheduleKind
        guard publishesSchoolSchedule else { return noScheduleAnswer("day_schedule") }
        let slot = ctx.date ?? DateSlot(start: ctx.today, end: ctx.today, isRange: false, phrase: "today")

        if slot.isRange {
            var hits: [(Date, String)] = []
            var d = slot.start
            while d <= slot.end {
                let info = dayInfo(d, school: ctx.school)
                if let a = asked, info.kind.rawValue == a {
                    hits.append((d, info.reason))
                } else if asked == nil, [.earlyDismissal, .delayedOpening, .closed].contains(info.kind) {
                    hits.append((d, "\(info.kind.rawValue): \(info.reason)"))
                } else if info.kind == .check {
                    hits.append((d, "check the calendar: \(info.reason)"))
                }
                d = calendar.date(byAdding: .day, value: 1, to: d)!
            }
            if hits.isEmpty {
                let what = asked?.replacingOccurrences(of: "_", with: " ") ?? "schedule change"
                return make("No \(what) is listed for \(slot.phrase).",
                            intent: "day_schedule", kind: "none",
                            sources: [links.events], confidence: 0.85)
            }
            let lines = hits.map { "\(dateShort($0.0)) - \($0.1)" }
            return make("For \(slot.phrase):\n" + lines.joined(separator: "\n"),
                        intent: "day_schedule", kind: "range",
                        sources: [links.events], confidence: 0.9)
        }

        let date = slot.start
        var info = dayInfo(date, school: ctx.school)
        let some = info.kind == .regular ? someSchools(date, ctx) : SomeSchools()
        if let i = some.info { info = i }
        if info.kind == .unknown { return unknownDay(info, date, intent: "day_schedule", sources: [links.calendar]) }
        var src: [String] = []
        if let e = info.entry { src.append(e.url) }
        src.append(links.hours)

        if info.kind == .weekend {
            return make("\(dateLong(date)) is a \(weekdayName(date)) - no school.",
                        intent: "day_schedule", kind: "weekend", sources: src, confidence: 0.95)
        }
        if info.kind == .closed {
            let why = info.reason.isEmpty ? "" : " (\(info.reason))"
            return make("Schools are closed on \(dateLong(date))\(why), so there is no dismissal.",
                        intent: "day_schedule", kind: "closed", sources: src, confidence: 0.92)
        }
        if info.kind == .check {
            return checkAnswer(info, date: date, ctx: ctx, intent: "day_schedule", sources: src)
        }

        // The district runs "Single Session Day" and "Early Dismissal" on the
        // same shortened bell schedule, and dayInfo folds both into
        // .earlyDismissal. Fold the question the same way, or asking about a
        // single session day on a single session day answers "no". The
        // calendar's own title is echoed back, so the reply still names it.
        var effective = asked ?? "early_dismissal"
        if effective == "single_session" { effective = "early_dismissal" }
        let what = effective.replacingOccurrences(of: "_", with: " ")
        let article = "aeiou".contains(what.first ?? "x") ? "an" : "a"

        if info.kind.rawValue == effective {
            var t = "Yes - \(dateLong(date)) is \(article) \(what) (\(info.reason))."
            let bl = bellLines(ctx, dayKind: DayKind(rawValue: effective) ?? .regular)
            if !bl.isEmpty { t += "\n" + bl }
            return make(t, intent: "day_schedule", kind: effective, sources: src, confidence: 0.92)
        }

        var t = "No - \(dateLong(date)) is not \(article) \(what)."
        if !some.note.isEmpty {
            t = some.lines.lowercased().contains(what)
                ? "\(dateLong(date)) is \(article) \(what) at some schools only. \(some.lines)" : t + some.note
        } else if info.kind == .regular {
            t += " It is a normal full day."
            let bl = bellLines(ctx, dayKind: .regular)
            if !bl.isEmpty { t += "\n" + bl }
        } else if info.kind == .earlyDismissal || info.kind == .delayedOpening {
            t += " It is listed as \(info.kind.rawValue.replacingOccurrences(of: "_", with: " ")) (\(info.reason))."
        }
        return make(t, intent: "day_schedule", kind: "no", sources: src, confidence: 0.88)
    }

    // MARK: - Resolver: bell times

    func resolveBellTimes(_ ctx: Context) -> Answer {
        let date: Date? = (ctx.date?.isRange == false) ? ctx.date?.start : nil
        var dayKind = DayKind.regular
        var reason = "", note = ""

        // "what time does school start on a delayed opening" names a day type
        // rather than a date - answer for that schedule.
        if date == nil, let sk = ctx.scheduleKind {
            switch sk {
            case "delayed_opening": dayKind = .delayedOpening
            case "early_dismissal", "single_session": dayKind = .earlyDismissal
            default: break
            }
        }

        if let d = date {
            var info = dayInfo(d, school: ctx.school)
            if info.kind == .regular {
                let some = someSchools(d, ctx)
                if let i = some.info { info = i }
                note = some.note
            }
            if info.kind == .unknown { return unknownDay(info, d, intent: "bell_times", sources: [links.calendar]) }
            if info.kind == .weekend {
                return make("\(dateLong(d)) is a \(weekdayName(d)) - no school.",
                            intent: "bell_times", kind: "weekend",
                            sources: [links.hours], confidence: 0.95)
            }
            if info.kind == .closed {
                let why = info.reason.isEmpty ? "" : " (\(info.reason))"
                return make("Schools are closed on \(dateLong(d))\(why).",
                            intent: "bell_times", kind: "closed",
                            sources: [links.calendar], confidence: 0.92)
            }
            if info.kind == .check {
                return checkAnswer(info, date: d, ctx: ctx, intent: "bell_times", sources: [links.calendar])
            }
            if info.kind == .earlyDismissal || info.kind == .delayedOpening {
                dayKind = info.kind
                reason = info.reason
            }
        }

        let bl = bellLines(ctx, dayKind: dayKind)
        if bl.isEmpty {
            return make("I don't have published hours for that.", intent: "bell_times",
                        kind: "none", confidence: 0.3)
        }

        let head: String
        if let d = date {
            head = dayKind == .regular
                ? "Hours for \(dateLong(d)):"
                : "\(dateLong(d)) is \(dayKind.rawValue.replacingOccurrences(of: "_", with: " ")) (\(reason)). Hours:"
        } else if dayKind == .delayedOpening {
            head = "Delayed opening hours:"
        } else if dayKind == .earlyDismissal {
            head = "Early dismissal / single session hours:"
        } else {
            head = "Regular school hours:"
        }

        var t = "\(head)\n\(bl)\(note)"
        if dayKind == .regular && date == nil {
            t += "\nDelayed opening starts 2 hours later; early dismissal/single session ends early."
        }
        return make(t, intent: "bell_times", kind: dayKind.rawValue,
                    sources: [links.hours],
                    confidence: 0.9, schoolId: ctx.school?.id ?? "")
    }

    // MARK: - Resolver: next occurrence

    func resolveNextOccurrence(_ ctx: Context) -> Answer {
        let wanted: [String]
        switch ctx.scheduleKind {
        case "early_dismissal": wanted = ["early_dismissal", "single_session"]
        case "single_session":  wanted = ["single_session"]
        case "delayed_opening": wanted = ["delayed_opening"]
        case "closed":          wanted = ["closed", "break", "no_school_students"]
        default:                wanted = ["closed", "break", "no_school_students", "early_dismissal", "single_session", "delayed_opening"]
        }

        let sid = ctx.school?.id
        var best: CalendarEntry? = nil
        var bestDate: Date? = nil

        for e in pack.calendar where wanted.contains(e.kind) {
            if e.scope != "district" {
                guard let sid, e.schoolIds.contains(sid) else { continue }
            }
            guard let s = parsePackDate(e.date), s >= ctx.today else { continue }
            if bestDate == nil || s < bestDate! { bestDate = s; best = e }
        }

        guard let pick = best, let s = bestDate else {
            let what = ctx.scheduleKind?.replacingOccurrences(of: "_", with: " ") ?? "schedule change"
            return make("Nothing further is published for a \(what) this school year.",
                        intent: "next_occurrence", kind: "none",
                        sources: [links.events], confidence: 0.6)
        }

        let e2 = parsePackDate(pick.endDate) ?? s
        let days = calendar.dateComponents([.day], from: ctx.today, to: s).day ?? 0
        let when = days == 0 ? "today" : (days == 1 ? "tomorrow" : "in \(days) days")
        var t = "The next one is \(dateRange(s, e2)) - \(pick.title) (\(when))."
        if ["early_dismissal", "single_session", "delayed_opening"].contains(pick.kind) {
            let bl = bellLines(ctx, dayKind: pick.kind == "delayed_opening" ? .delayedOpening : .earlyDismissal)
            if !bl.isEmpty { t += "\n" + bl }
        }
        return make(t, intent: "next_occurrence", kind: pick.kind, sources: [pick.url], confidence: 0.9)
    }

    // MARK: - Resolver: break dates

    func resolveBreakDates(_ ctx: Context) -> Answer {
        var brk = ctx.breakName
        if brk == nil {
            if Self.matches(ctx.norm, "last day") { brk = "summer break" }
            else if Self.matches(ctx.norm, "first day|when does school start|when does school begin") { brk = "__first__" }
        }

        var cands: [CalendarEntry] = []
        if brk == "__first__" {
            cands = pack.calendar.filter { $0.kind == "first_day" }
        } else {
            let syn = brk.flatMap { rules.breaks[$0] } ?? ["recess", "break"]
            cands = pack.calendar.filter { e in
                let t = e.title.lowercased()
                return syn.contains { t.contains($0.lowercased()) }
            }
        }

        guard !cands.isEmpty else {
            if !publishesSchoolSchedule { return noScheduleAnswer("break_dates") }
            if let name = brk, let month = rules.breakMonths?[name] { return daysOff(inMonth: month, name: name, ctx) }
            return make("I couldn't find \(brk ?? "that break") on the published calendar.",
                        intent: "break_dates", kind: "none",
                        sources: [links.calendar], confidence: 0.4)
        }

        // A break closes the whole district, so the district's own entry is
        // the answer. Without this, one school's "FDR Thanksgiving Feast" or
        // "Single Session Day- Spring Break" outranks the actual recess and
        // the parent is told the wrong week.
        let districtOnly = cands.filter { $0.scope == "district" }
        if !districtOnly.isEmpty { cands = districtOnly }

        // Prefer the next upcoming one; fall back to the most recent.
        let future = cands
            .compactMap { e -> (CalendarEntry, Date)? in
                guard let d = parsePackDate(e.date), (parsePackDate(e.endDate) ?? d) >= ctx.today else { return nil }
                return (e, d)
            }
            .sorted { $0.1 < $1.1 }

        // Fall back to the most recent past one. Not force-unwrapped: every
        // candidate could have an unparseable date.
        let past = cands
            .compactMap { e -> (CalendarEntry, Date)? in
                guard let d = parsePackDate(e.date) else { return nil }
                return (e, d)
            }
            .sorted { $0.1 > $1.1 }

        guard let pick = future.first?.0 ?? past.first?.0 else {
            return make("I couldn't read the dates for \(brk ?? "that break").",
                        intent: "break_dates", kind: "none",
                        sources: [links.calendar],
                        confidence: 0.2)
        }

        guard let s = parsePackDate(pick.date) else {
            return make("I couldn't read that calendar entry.", intent: "break_dates", kind: "none", confidence: 0.2)
        }
        let e2 = parsePackDate(pick.endDate) ?? s
        let nDays = (calendar.dateComponents([.day], from: s, to: e2).day ?? 0) + 1

        var t = "\(pick.title): \(dateRange(s, e2))"
        if nDays > 1 { t += " (\(nDays) days)" }
        t += "."

        if e2 >= ctx.today {
            let away = calendar.dateComponents([.day], from: ctx.today, to: s).day ?? 0
            let verb = nDays > 1 ? "starts" : "is"
            t += away < 0 ? " It is on now." : away == 0 ? " That \(verb) today."
                : away == 1 ? " That \(verb) tomorrow." : " That \(verb) in \(away) days."
            // Nobody returns the day after the last day of school.
            if pick.kind != "last_day", pick.kind != "first_day" { t += returnLine(day(e2, 1), school: ctx.school) }
        } else if pick.kind == "first_day" {
            t += " The next school year's first day isn't on the calendar yet."
        }

        return make(t, intent: "break_dates", kind: "break",
                    sources: [pick.url, links.calendar],
                    confidence: 0.92)
    }

    /// " Students return Tue, Mar 30." and any day off still in the way.
    func returnLine(_ from: Date, school: School?) -> String {
        guard let back = nextOpenDay(from, school: school) else { return "" }
        let extra = back.off.map { "\(dateShort($0.0)) (\($0.1.reason))" }
        return (extra.isEmpty ? "" : " Schools are also closed \(extra.joined(separator: ", ")).")
            + " Students return \(dateShort(back.date))."
    }

    /// No such break on the calendar: the days off that month instead.
    func daysOff(inMonth month: Int, name: String, _ ctx: Context) -> Answer {
        let monthName = calendar.monthSymbols[month - 1]
        var lines: [String] = []
        if let slot = resolveDate(monthName.lowercased(), today: ctx.today) {
            var d = slot.start
            while d <= slot.end {
                let info = dayInfo(d, school: ctx.school)
                if info.kind == .closed { lines.append("\(dateShort(d)) - \(info.reason)") }
                d = day(d, 1)
            }
        }
        let t = "There is no \(Self.titleCase(name)) on the published calendar. "
            + (lines.isEmpty ? "It lists no days off in \(monthName)."
                             : "Days off in \(monthName):\n" + lines.joined(separator: "\n"))
        return make(t, intent: "break_dates", kind: "none", sources: [links.calendar], confidence: 0.7)
    }

    // MARK: - Resolver: back to school

    /// "When do we go back to school?"
    func resolveBackToSchool(_ ctx: Context) -> Answer {
        guard publishesSchoolSchedule else { return noScheduleAnswer("back_to_school") }
        var src = [links.calendar]
        let from = ctx.date.flatMap { $0.isRange ? nil : $0.start } ?? ctx.today
        let info = dayInfo(from, school: ctx.school)
        let key = Self.iso(from)
        func ahead(_ kind: String) -> CalendarEntry? {
            pack.calendar.filter { $0.kind == kind && $0.scope == "district" && $0.date > key }.min { $0.date < $1.date }
        }
        guard let back = nextOpenDay(from, school: ctx.school) else {
            if let first = ahead("first_day"), let d = parsePackDate(first.date) {
                return make("\(first.title): \(dateLong(d)).", intent: "back_to_school", kind: "first_day",
                            sources: [first.url], confidence: 0.9)
            }
            return make("The calendar I have doesn't show when school starts again. Check the district calendar.",
                        intent: "back_to_school", kind: "unknown", sources: src, confidence: 0.4)
        }
        if calendar.isDate(back.date, inSameDayAs: from) {
            // Already in school: they mean after the next break.
            var t = "There is school \(calendar.isDate(from, inSameDayAs: ctx.today) ? "today" : "on " + dateLong(from))."
            if let next = ahead("break"), let s = parsePackDate(next.date) {
                let e = parsePackDate(next.endDate) ?? s
                t += " The next break is \(next.title), \(dateRange(s, e))." + returnLine(day(e, 1), school: ctx.school)
                src.insert(next.url, at: 0)
            }
            return make(t, intent: "back_to_school", kind: "open", sources: src, confidence: 0.85)
        }
        var t = "School is back on \(dateLong(back.date))."
        if back.info.kind != .regular {
            t += " That is \(back.info.kind == .earlyDismissal ? "an early dismissal day" : "a delayed opening") (\(back.info.reason))."
        }
        var seen: Set<String> = []
        let why = back.off.map { $0.1.reason }.filter { !$0.isEmpty && seen.insert($0).inserted }
        if !why.isEmpty { t += " Until then: \(why.joined(separator: "; "))." }
        if let e = info.entry { src.insert(e.url, at: 0) }
        return make(t, intent: "back_to_school", kind: "back", sources: src, confidence: 0.9, schoolId: ctx.school?.id ?? "")
    }

    // MARK: - Resolver: which schools there are

    /// "How many middle schools are there?"
    func resolveSchoolList(_ ctx: Context) -> Answer {
        let all = pack.schools.filter { ctx.level == nil || $0.level == ctx.level }
        guard !all.isEmpty else { return resolveFactSearch(ctx) }
        let order = ["elementary", "middle", "high"]
        var found: [String] = []
        for s in all where !found.contains(s.level) { found.append(s.level) }
        let levels = order.filter { found.contains($0) } + found.filter { !order.contains($0) }
        let lines = levels.map { l -> String in
            let here = all.filter { $0.level == l }
            return here.count == 1 ? here[0].name
                : "\(levelLabel(l)): \(here.count) (\(here.map(\.shortName).joined(separator: ", ")))"
        }
        let head = ctx.level == nil ? "\(districtShort) lists \(all.count) schools:\n" : ""
        return make(head + lines.joined(separator: "\n"), intent: "school_list", kind: "list",
                    sources: [links.site], confidence: 0.9)
    }

    // MARK: - Resolver: one named event

    /// The meeting this question names, from eventSubjects in the rules.
    func eventSubject(_ norm: String) -> Rules.EventSubject? {
        let q = norm.replacingOccurrences(of: "'", with: "")
        return (rules.eventSubjects ?? []).first { Self.matches(q, $0.ask) }
    }

    /// Words of a "when is the next X" question that say what X is.
    func eventWords(_ norm: String) -> [String] {
        let skip: Set<String> = ["next", "upcoming", "time", "day", "date", "start", "starts", "begin", "begins",
                                 "event", "events", "any", "happening"]
        return Self.tokens(norm).filter { $0.count > 2 && !stop.contains($0) && !skip.contains($0) }
    }

    /// Calendar entries a question about one event could mean, in date order.
    func eventEntries(_ ctx: Context) -> [CalendarEntry] {
        let stems = ctx.eventWords.map { Self.staffStem($0) }
        if ctx.subject == nil, stems.isEmpty { return [] }
        let every = ctx.subject?.everySchool == true
        let rows = pack.calendar.enumerated().filter { _, e in
            let title = e.title.lowercased()
            if let s = ctx.subject {
                guard s.titles.contains(where: { Self.containsPhrase(title, $0) }) else { return false }
            } else {
                guard !Self.scheduleKinds.contains(e.kind), stems.allSatisfy({ title.contains($0) }) else { return false }
            }
            if e.scope == "district" || every { return true }
            guard let sid = ctx.school?.id else { return false }
            return e.schoolIds.contains(sid)
        }.sorted { a, b in
            if a.element.date != b.element.date { return a.element.date < b.element.date }
            let x = a.element.scope == "district", y = b.element.scope == "district"
            return x != y ? x : a.offset < b.offset
        }.map(\.element)
        // Several schools list the same meeting.
        var seen: Set<String> = []
        return rows.filter { seen.insert(every ? $0.date : $0.date + $0.title).inserted }
    }

    func resolveNextEvent(_ ctx: Context) -> Answer {
        let today = Self.iso(ctx.today)
        let rows = eventEntries(ctx)
        func ends(_ e: CalendarEntry) -> String { e.endDate.isEmpty ? e.date : e.endDate }
        func when(_ e: CalendarEntry) -> String {
            guard let s = parsePackDate(e.date) else { return e.date }
            let at = (e.startTime ?? "").isEmpty ? "" : " at " + Self.format12(e.startTime!)
            return dateRange(s, parsePackDate(e.endDate) ?? s) + at
        }
        let name = ctx.subject?.name ?? "\"\(ctx.eventWords.joined(separator: " "))\""
        var t = ""
        var pick: CalendarEntry? = nil
        if let slot = ctx.date {
            let a = Self.iso(slot.start), b = Self.iso(slot.end)
            let on = rows.filter { $0.date <= b && ends($0) >= a }
            pick = on.first
            t = on.isEmpty ? "No \(name) is on the calendar for \(slot.isRange ? slot.phrase : dateLong(slot.start))."
                : on.prefix(5).map { "\($0.title): \(when($0))." }.joined(separator: "\n")
        }
        if pick == nil, let next = rows.first(where: { ends($0) >= today }) {
            pick = next
            if !t.isEmpty { t += " " }
            t += ctx.subject != nil ? "The next \(name) on the calendar is \(when(next))." : "\(next.title): \(when(next))."
            if let s = ctx.subject, s.everySchool != true { t += " It is listed as \"\(next.title)\"." }
        } else if pick == nil {
            if t.isEmpty { t = "No \(name) is coming up on the calendar." }
            t += rows.last.map { " The last one was \(when($0))." } ?? " The school's own calendar or main office may know more."
        }
        var src = [pick?.url ?? links.events]
        if pick == nil, ctx.subject == nil, !ctx.eventWords.isEmpty,
           let page = factMatches(terms: ctx.eventWords, school: ctx.school, top: 1).first?.fact,
           Self.containsPhrase((page.title + " " + page.text).lowercased(), ctx.eventWords.joined(separator: " ")) {
            t += " The \"\(page.title)\" page mentions it."
            src.insert(page.url, at: 0)
        }

        // A meeting that moved is announced, and the calendar is often not
        // changed.
        let terms = Self.tokens(ctx.norm).filter { $0.count > 2 && !stop.contains($0) && $0 != "next" }
        if let p = announcementMatches(terms: terms, school: ctx.school, top: 1).first {
            let hay = (p.title + " " + p.text).lowercased()
            if terms.filter({ Self.containsPhrase(hay, $0) }).count >= 2 {
                t += "\n\nMore recently, on \(announcementDate(p.date)), \(districtShort) announced:\n\(p.text)"
                src.append(links.feed)
            }
        }
        return make(t, intent: "next_event", kind: pick == nil ? "none" : "event", sources: src,
                    confidence: pick == nil ? 0.5 : 0.88, schoolId: ctx.school?.id ?? "")
    }

    // MARK: - Resolver: calendar list

    // MARK: - Resolver: every occurrence, for the whole year

    /// "List every early dismissal", "what are all the days off this year",
    /// "how many half days are there".
    ///
    /// Shows the whole school year rather than the next fortnight: someone
    /// asking for the list is planning, not checking today. Without this,
    /// "list early dismissal days" matched on the words "early dismissal" and
    /// was answered as "is TODAY an early dismissal" - a flat, useless no.
    func resolveListOccurrences(_ ctx: Context) -> Answer {
        let wanted: [String]
        let label: String
        switch ctx.scheduleKind {
        case "early_dismissal":
            wanted = ["early_dismissal", "single_session"]
            label = "Early dismissal and single session days"
        case "single_session":
            wanted = ["single_session"]
            label = "Single session days"
        case "delayed_opening":
            wanted = ["delayed_opening"]
            label = "Delayed openings"
        case "closed":
            wanted = ["closed", "break", "no_school_students"]
            label = "Days schools are closed"
        default:
            wanted = ["closed", "break", "no_school_students", "early_dismissal", "single_session", "delayed_opening"]
            label = "Days that are not a normal full day"
        }

        let sid = ctx.school?.id
        let todayKey = Self.iso(ctx.today)

        // Schools republish the district's own dates on their own calendars,
        // so one districtwide early dismissal appears once for the district
        // and again for each of your children's schools. Collapse by date and
        // title, and let the district's copy win.
        var byKey: [String: CalendarEntry] = [:]
        for e in pack.calendar {
            guard wanted.contains(e.kind) else { continue }
            if e.scope != "district" {
                guard let sid, e.schoolIds.contains(sid) else { continue }
            }
            let key = e.date + "|" + e.title.lowercased()
            if let prev = byKey[key] {
                if prev.scope != "district", e.scope == "district" { byKey[key] = e }
            } else {
                byKey[key] = e
            }
        }
        let rows = byKey.values.sorted { $0.date < $1.date }

        guard !rows.isEmpty else {
            if !publishesSchoolSchedule { return noScheduleAnswer("list_occurrences") }
            return make("Nothing like that is on the published calendar.",
                        intent: "list_occurrences", kind: "none",
                        sources: [links.calendar], confidence: 0.5)
        }

        let upcoming = rows.filter { (($0.endDate.isEmpty ? $0.date : $0.endDate)) >= todayKey }
        let past = rows.count - upcoming.count

        let lines = upcoming.map { r -> String in
            guard let s = parsePackDate(r.date) else { return r.title }
            let e = parsePackDate(r.endDate) ?? s
            let d = calendar.isDate(s, inSameDayAs: e)
                ? dateShort(s)
                : "\(dateShort(s))-\(dateShort(e))"
            return "\(d) - \(r.title)"
        }

        var t: String
        if ctx.counting {
            // They asked for a number, so lead with the number - for the
            // whole year, which is what "in this school year" means, not just
            // what is left. The list that follows is the part they can still
            // plan around.
            t = "\(label): \(rows.count) on this school year's calendar."
            t += upcoming.isEmpty
                ? " None left."
                : " \(upcoming.count) still to come:\n" + lines.joined(separator: "\n")
            if past > 0 { t += "\n\n(\(past) already passed.)" }
            let y = calendar.component(.year, from: ctx.today) - (calendar.component(.month, from: ctx.today) >= 7 ? 0 : 1)
            if calendarStart > "\(y)-10-01", let from = parsePackDate(calendarStart) {
                t += "\n\nMy calendar only starts on \(dateLong(from)), so earlier days are not counted."
            }
        } else if upcoming.isEmpty {
            t = "\(label): none left this school year."
            if past > 0 { t += "\n\n(\(past) already passed this school year.)" }
        } else {
            t = "\(label) still to come (\(upcoming.count)):\n" + lines.joined(separator: "\n")
            if past > 0 { t += "\n\n(\(past) already passed this school year.)" }
        }

        return make(t, intent: "list_occurrences", kind: "list",
                    sources: [links.calendar], confidence: 0.92, schoolId: sid ?? "")
    }

    func resolveCalendarList(_ ctx: Context) -> Answer {
        let slot = ctx.date ?? DateSlot(start: ctx.today,
                                        end: calendar.date(byAdding: .day, value: 13, to: ctx.today)!,
                                        isRange: true, phrase: "the next two weeks")
        let sid = ctx.school?.id

        var rows: [(Date, Date, String)] = []
        for e in pack.calendar {
            guard let s = parsePackDate(e.date) else { continue }
            let en = parsePackDate(e.endDate) ?? s
            guard en >= slot.start, s <= slot.end else { continue }
            if e.scope != "district" {
                guard let sid, e.schoolIds.contains(sid) else { continue }
            }
            rows.append((s, en, e.title))
        }

        guard !rows.isEmpty else {
            return make("Nothing is listed for \(slot.phrase).", intent: "calendar_list",
                        kind: "none", sources: [links.events], confidence: 0.7)
        }

        let lines = rows.sorted { $0.0 < $1.0 }.prefix(12).map { r -> String in
            let d = calendar.isDate(r.0, inSameDayAs: r.1)
                ? dateShort(r.0)
                : "\(dateShort(r.0))-\(dateShort(r.1))"
            return "\(d): \(r.2)"
        }
        return make("\(slot.phrase):\n" + lines.joined(separator: "\n"),
                    intent: "calendar_list", kind: "list",
                    sources: [links.events], confidence: 0.85)
    }

    // MARK: - Resolver: absence

    func resolveAbsenceReport(_ ctx: Context) -> Answer {
        let terms = ["absent", "absence", "attendance", "report", "phone", "call", "secretary", "email", "sick"]

        var hits = factMatches(terms: terms, school: ctx.school,
                               requireTags: ["absent", "attendance", "absence"], top: 2)

        if let s = ctx.school {
            // Absence procedure is per school, so only that school's own page
            // will do. A district page that merely mentions "call" or "email"
            // - the parent help desk, say - is not an answer to "who do I call
            // about Lincoln", and neither is another school's attendance page.
            hits = hits.filter { $0.fact.schoolId == s.id }

            if hits.isEmpty,
               let c = pack.contacts.first(where: { $0.schoolId == s.id }), !c.phone.isEmpty {
                var t = "Call the \(s.name) office to report an absence: \(c.phone)."
                if let email = c.emails.first { t += " You can also email \(email)." }
                t += "\nThis is the main office line. Schoolo has no attendance page on file for \(s.shortName), though the school may have one."
                return make(t, intent: "absence_report", kind: "contact",
                            sources: [c.url], confidence: 0.7, schoolId: s.id)
            }
        } else if hits.isEmpty {
            hits = factMatches(terms: terms, school: ctx.school, top: 2)
        }

        guard let f = hits.first?.fact else {
            // A district read on the phone has no office number to give.
            return make(pack.district.phone.isEmpty
                        ? "Report an absence by calling your child's school office. I don't have the office numbers for this district yet - they are on the school's own page."
                        : "Report an absence by calling your child's school office. \(districtShort)'s main number is \(pack.district.phone).",
                        intent: "absence_report", kind: "fallback",
                        sources: [links.site], confidence: 0.35)
        }

        let excerpt = factExcerpt(f, terms: terms)
        var t: String
        if let s = ctx.school {
            t = "To report an absence at \(s.name):\n\(excerpt)"
            // A page about attendance that gives no number still leaves a
            // parent with nobody to call.
            if let c = pack.contacts.first(where: { $0.schoolId == s.id }), !c.phone.isEmpty,
               !Self.matches(excerpt.lowercased(), "\\d{3}[-.\\s)]+\\d{3}[-.\\s]\\d{4}|@[a-z0-9]") {
                t += "\nThe main office is \(c.phone)."
            }
        } else {
            t = "Absences are reported to your child's own school office. From \(f.title):\n\(excerpt)"
            t += "\n\nTell me which school and I'll give you that office's number."
        }
        return make(t, intent: "absence_report", kind: "fact", sources: [f.url],
                    confidence: 0.85, schoolId: ctx.school?.id ?? "")
    }

    // MARK: - Resolver: contact info

    func resolveContactInfo(_ ctx: Context) -> Answer {
        if let s = ctx.school {
            let rec = pack.contacts.first { $0.schoolId == s.id }
            var lines = [s.name]
            if let r = rec {
                if !r.address.isEmpty { lines.append("Address: \(r.address)") }
                if !r.phone.isEmpty   { lines.append("Phone: \(r.phone)") }
                if !r.fax.isEmpty     { lines.append("Fax: \(r.fax)") }
                let extra = r.phones.filter { $0 != r.phone }.prefix(2)
                if !extra.isEmpty { lines.append("Also: " + extra.joined(separator: ", ")) }
                let em = r.emails.prefix(2)
                if !em.isEmpty { lines.append("Email: " + em.joined(separator: ", ")) }
            }
            // Only lines that say something. For a district read live there is
            // no address, no phone and no school website.
            if !s.url.isEmpty { lines.append("Website: \(s.url)") }

            if lines.count > 1 {
                return make(lines.joined(separator: "\n"), intent: "contact_info", kind: "school",
                            sources: [s.url], confidence: 0.88, schoolId: s.id)
            }
            var t = lines.joined(separator: "\n")
            t += pack.district.phone.isEmpty
                ? "\n\nI don't have the office numbers for this district - they are on the school's own page."
                : "\n\n\(districtShort)'s main line: \(pack.district.phone)"
            return make(t, intent: "contact_info", kind: "school_partial",
                        sources: [s.url], confidence: 0.6, schoolId: s.id)
        }

        var lines = [pack.district.name]
        if !pack.district.phone.isEmpty   { lines.append("Phone: \(pack.district.phone)") }
        if !pack.district.address.isEmpty { lines.append("Address: \(pack.district.address)") }
        if !pack.district.url.isEmpty     { lines.append("Website: \(pack.district.url)") }
        var t = lines.joined(separator: "\n")
        t += "\n\nFor a specific school, name it and I'll give you that office."
        return make(t, intent: "contact_info", kind: "district",
                    sources: [pack.district.url], confidence: 0.85)
    }

    // MARK: - Resolver: announcements

    /// What two posts have to share before they count as the same news.
    static func announcementKey(_ a: Announcement) -> String {
        let t = a.text.lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(t.prefix(120))
    }

    /// Of two copies of the same announcement, the one worth keeping.
    ///
    /// The district's own copy wins, because it is the original and it
    /// applies to every school. Between two of equal standing, the one
    /// posted later - a repost is usually a correction.
    static func announcementBeats(_ a: Announcement, _ b: Announcement) -> Bool {
        let aDistrict = a.schoolId.isEmpty, bDistrict = b.schoolId.isEmpty
        if aDistrict != bDistrict { return aDistrict }
        if a.date != b.date { return a.date > b.date }
        return a.id < b.id
    }

    /// The posts that could answer this question: one school's, or everybody's.
    ///
    /// Deduplicated, because every school reposts the district's
    /// announcements under its own feed. Asked what was going on, the app
    /// listed the December board meeting twice - once from the district and
    /// once from Woodrow Wilson - which is the same thing the alert layer
    /// already learned the hard way about snow days.
    func announcementsFor(_ school: School?) -> [Announcement] {
        let all = pack.announcements ?? []
        // A district post applies to every school, so it is never filtered
        // out - the alternative is a parent at one school being told there is
        // no news when the district announced something that morning.
        let mine = school.map { s in all.filter { $0.schoolId.isEmpty || $0.schoolId == s.id } } ?? all

        var best: [String: Announcement] = [:]
        for a in mine {
            let key = Self.announcementKey(a)
            if key.isEmpty { continue }
            if let prev = best[key] {
                if Self.announcementBeats(a, prev) { best[key] = a }
            } else {
                best[key] = a
            }
        }
        // Sorted here rather than left in whatever order the dictionary
        // produced, so the three engines agree on which post is "first" -
        // announcement matching uses position as its last tiebreaker.
        return best.values.sorted { $0.date != $1.date ? $0.date > $1.date : $0.id < $1.id }
    }

    /// "December 16", matching fmtDate(d, {month:'long', day:'numeric'}) in
    /// web/engine.js and Format-AnnouncementDate in the PowerShell engine.
    func announcementDate(_ iso: String) -> String {
        guard let d = parsePackDate(iso) else { return iso }
        return "\(fmt("MMMM", d)) \(calendar.component(.day, from: d))"
    }

    func resolveAnnouncements(_ ctx: Context) -> Answer {
        let posts = announcementsFor(ctx.school)
            .sorted { $0.date != $1.date ? $0.date > $1.date : $0.id < $1.id }
        let where_ = ctx.school?.name ?? districtShort
        let sid = ctx.school?.id ?? ""

        if posts.isEmpty {
            return make("I haven't got any recent announcements for \(where_). They come from the school's own feed, which needs a connection - and some weeks there simply are none.",
                        intent: "announcements", kind: "none",
                        sources: [links.feed], confidence: 0.4, schoolId: sid)
        }

        let shown = Array(posts.prefix(4))
        var lines = [shown.count == 1
                     ? "The latest for \(where_):"
                     : "The latest \(shown.count) for \(where_):"]
        for p in shown {
            lines.append("")
            lines.append("\(announcementDate(p.date)) - \(p.title)" + (ctx.school != nil && p.schoolId.isEmpty ? " (districtwide)" : ""))
        }
        if posts.count > shown.count {
            lines.append("")
            lines.append("\(posts.count - shown.count) older ones as well.")
        }
        var a = make(lines.joined(separator: "\n"), intent: "announcements", kind: "list",
                     sources: [links.feed], confidence: 0.8, schoolId: sid)
        a.posts = shown
        return a
    }

    /// Announcements that mention what was asked about.
    ///
    /// The retrieval half, and the more useful one. "When is the board
    /// meeting" is not a calendar question - the calendar has no board
    /// meetings in it - and it is not a page question either. It is in a post
    /// from last Tuesday, which the app was throwing away.
    func announcementMatches(terms: [String], school: School?, top: Int = 2) -> [Announcement] {
        let posts = announcementsFor(school)
        if posts.isEmpty || terms.isEmpty { return [] }
        struct Scored { var p: Announcement; var score: Int; var idx: Int }
        var scored: [Scored] = []
        for (i, p) in posts.enumerated() {
            let hay = (p.title + " " + p.text).lowercased()
            var score = 0
            for t in terms {
                if Self.containsPhrase(hay, t) { score += 3 }
                else if hay.contains(t) { score += 1 }
            }
            if score > 0 { scored.append(Scored(p: p, score: score, idx: i)) }
        }
        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.p.date != $1.p.date { return $0.p.date > $1.p.date }
            return $0.idx < $1.idx
        }
        return scored.prefix(top).map(\.p)
    }

    // MARK: - Resolver: staff lookup

    /// Words in front of a name that are not part of it. A parent asks about
    /// "Mrs Abrams"; the roster says "Brooke Abrams".
    static let staffHonorifics: Set<String> = [
        "mr", "mrs", "ms", "miss", "mx", "dr", "doctor", "prof", "professor",
        "sir", "madam", "maam", "coach", "nurse", "principal", "teacher"
    ]

    /// Role words that say "a person who works here" and nothing more.
    ///
    /// These cannot carry a match on their own. "Who teaches science" at a
    /// school with no science teacher was answering "Alan Reyes is Teacher -
    /// Math", because "teach" is in every teacher's title and "science" was
    /// simply ignored once something had matched. Where the question names a
    /// subject or a job, that is the part that has to be found; these only
    /// help rank, and only answer by themselves when they are all the
    /// question gave ("who are the teachers").
    static let staffGeneric: Set<String> = [
        "teach", "teacher", "staff", "work", "faculty", "employee", "member",
        "people", "person", "someone", "anybody", "anyone"
    ]

    /// How far apart two words are: the number of single-letter insertions,
    /// deletions or substitutions that turn one into the other.
    ///
    /// Here because of one letter. A parent asked after "Maria Ramsey"; the
    /// roster says "Maria Ramsay". Searching 2,105 names found nothing,
    /// twice, and the honest answer - "no one by that name works here" - was
    /// wrong about a teacher two corridors away. Exact matching cannot tell a
    /// name that is absent from a name that is misremembered, and those need
    /// different answers.
    ///
    /// Gives up as soon as the lengths alone put the words further apart than
    /// `max`, which is most of the 2,105 comparisons.
    static func editDistance(_ a: String, _ b: String, max: Int) -> Int {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > max { return max + 1 }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        if x.isEmpty { return y.count }
        for i in 1...x.count {
            cur[0] = i
            if !y.isEmpty {
                for j in 1...y.count {
                    let cost = x[i - 1] == y[j - 1] ? 0 : 1
                    cur[j] = Swift.min(cur[j - 1] + 1, prev[j] + 1, prev[j - 1] + cost)
                }
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }

    /// How wrong a word is allowed to be before it stops being the same name.
    ///
    /// One letter in a short name, two in a long one. Tight on purpose: at
    /// two letters out of five, "Marsh" would reach "Marsha", "Marsa" and
    /// "Harsh", and a suggestion that is wrong is worse than no suggestion -
    /// the parent goes and emails the wrong teacher.
    static func staffNearLimit(_ len: Int) -> Int { len >= 8 ? 2 : 1 }

    /// People whose name is nearly, but not quite, one of the words asked
    /// about.
    ///
    /// Only ever consulted once the ordinary match has found nobody, so a
    /// suggestion cannot displace a real answer - at worst it turns a flat
    /// "no" into a question. At most three, best first, because a list of six
    /// possible spellings is no more use than none.
    func staffNearMisses(_ norm: String, school: School?) -> [StaffMember] {
        let people = staffFor(school)
        if people.isEmpty { return [] }
        let toks = Self.tokens(norm).filter {
            $0.count >= 4 && !Self.staffHonorifics.contains($0)
                && !stop.contains($0) && !Self.staffGeneric.contains($0)
        }
        if toks.isEmpty { return [] }

        struct Near { var p: StaffMember; var d: Int; var idx: Int }
        var out: [Near] = []
        for (i, p) in people.enumerated() {
            // Surnames only. First names are interchangeable in a way
            // surnames are not: "Maria" is one letter from "Marta", so asking
            // after Maria Ramsey suggested Marta Villa, a science teacher
            // with nothing to do with anything. A surname one letter out is a
            // misspelling; a first name one letter out is usually a different
            // person.
            let last = p.last.lowercased()
            if last.count < 4 { continue }
            var best = 99
            for t in toks {
                let lim = Self.staffNearLimit(t.count)
                let d = Self.editDistance(t, last, max: lim)
                if d <= lim, d < best { best = d }
            }
            if best <= 2 { out.append(Near(p: p, d: best, idx: i)) }
        }
        if out.isEmpty { return [] }
        return out
            .sorted { $0.d != $1.d ? $0.d < $1.d : $0.idx < $1.idx }
            .prefix(3)
            .map(\.p)
    }

    /// Enough of a word to match a job title with.
    ///
    /// "Who teaches science" has to reach a title that reads "Teacher -
    /// Science", and "teaches" shares no whole word with it. Cutting the
    /// question's word back to its stem gets there without a list of every
    /// verb form. Deliberately crude, and deliberately the same crude rule in
    /// engine/Answer-Query.ps1 and web/engine.js.
    static func staffStem(_ t: String) -> String {
        let s = t
        if s.count > 4, s.hasSuffix("ies") { return String(s.dropLast(3)) + "y" }
        if s.count > 5, s.hasSuffix("ing") { return String(s.dropLast(3)) }
        if s.count > 4, s.hasSuffix("es")  { return String(s.dropLast(2)) }
        if s.count > 3, s.hasSuffix("s"), !s.hasSuffix("ss") { return String(s.dropLast(1)) }
        return s
    }

    /// The people the question could be about: one school's, or everybody's.
    func staffFor(_ school: School?) -> [StaffMember] {
        let all = pack.staff ?? []
        guard let s = school else { return all }
        let mine = all.filter { $0.schoolId == s.id }
        if !mine.isEmpty { return mine }
        // A roster loaded for a district nobody has crawled carries no school
        // id, because a districtwide directory does not say which school
        // anyone is at. Better to search all of it than to answer "nobody
        // works there".
        return all.filter { $0.schoolId.isEmpty }
    }

    struct StaffHit {
        var people: [StaffMember]
        var byName: Bool
    }

    /// Who in this list the question is about.
    ///
    /// Two quite different questions arrive here. "Who is Mrs Abrams" names a
    /// person; "who teaches science" names a job. Both are answered from the
    /// same rows, so both are scored and the stronger one wins, rather than
    /// the engine deciding which kind of question it is first and getting it
    /// wrong on "who is the science teacher".
    func staffMatches(_ norm: String, school: School?) -> StaffHit {
        let people = staffFor(school)
        if people.isEmpty { return StaffHit(people: [], byName: false) }

        let toks = Self.tokens(norm).filter { $0.count > 1 }
        // Honorifics are dropped from the name side only. They are also job
        // titles: "nurse", "principal" and "teacher" are how a parent asks
        // about somebody whose name they do not know, and stripping them from
        // both sides left "who is the school nurse" matching nothing at all.
        let nameToks = Set(toks.filter { !Self.staffHonorifics.contains($0) })
        let roleToks = toks
            .filter { $0.count > 2 && !stop.contains($0) }
            .map { Self.staffStem($0) }
            .filter { $0.count > 2 }
        let specificToks = roleToks.filter { !Self.staffGeneric.contains($0) }

        // idx keeps the roster position as a tiebreaker. Two people can score
        // identically - "who is mr tate" finds both Tates with nothing to
        // separate them - and Swift's sort is not stable, so without this the
        // three engines would disagree about the order.
        struct Scored { var p: StaffMember; var name: Int; var role: Int; var idx: Int }
        var scored: [Scored] = []

        for p in people {
            let first = p.first.lowercased()
            let last = p.last.lowercased()
            let full = p.name.lowercased()
            var name = 0

            if !full.isEmpty, Self.containsPhrase(norm, full) {
                name = 100
            } else if last.count > 2, nameToks.contains(last) {
                name = (first.count > 2 && nameToks.contains(first)) ? 90 : 60
            } else if first.count > 2, nameToks.contains(first) {
                name = 25
            }

            var role = 0
            var specificHits = 0
            let title = p.title.lowercased()
            let dept = p.department.lowercased()
            for t in roleToks {
                var add = 0
                if title.contains(t) { add = 10 } else if dept.contains(t) { add = 8 }
                if add == 0 { continue }
                role += add
                if !Self.staffGeneric.contains(t) { specificHits += 1 }
            }
            // The question named a subject or a job: that is the part that has
            // to have been found.
            if !specificToks.isEmpty, specificHits == 0 { role = 0 }

            if name != 0 || role != 0 {
                scored.append(Scored(p: p, name: name, role: role, idx: scored.count))
            }
        }
        if scored.isEmpty { return StaffHit(people: [], byName: false) }

        let bestName = scored.map(\.name).max() ?? 0
        // A name is only a name if it is a surname or better. One shared first
        // name is not enough to answer about a person.
        if bestName >= 60 {
            let hits = scored.filter { $0.name == bestName }
                .sorted { $0.role != $1.role ? $0.role > $1.role : $0.idx < $1.idx }
            return StaffHit(people: hits.map(\.p), byName: true)
        }

        let bestRole = scored.map(\.role).max() ?? 0
        if bestRole == 0 { return StaffHit(people: [], byName: false) }
        // "Who is the principal" means the principal, not the first of four
        // assistant principals in the alphabet.
        let deputyRe = "\\b(assistant|asst|vice|deputy)\\b"
        let asked = Self.matches(norm, deputyRe)
        let deputies = Set(scored.filter { !asked && Self.matches($0.p.title.lowercased(), deputyRe) }.map(\.idx))
        let hits = scored.filter { $0.role == bestRole }
            .sorted {
                let x = deputies.contains($0.idx), y = deputies.contains($1.idx)
                if x != y { return y }
                return $0.p.name != $1.p.name ? $0.p.name < $1.p.name : $0.idx < $1.idx
            }
        return StaffHit(people: hits.map(\.p), byName: false)
    }

    /// Does the question name a particular person on the roster, first name
    /// and surname both?
    ///
    /// The routing guard's test, and stricter than the resolver's on purpose.
    /// A surname by itself is an ordinary word: Edison's staff include a Day,
    /// a Marsh, a Winter and a Church, so "is there school on a snow day"
    /// would be dragged off to the staff list by a surname match alone.
    /// Requiring both halves of a name removes the whole class of accident.
    func staffNamesSomeone(_ norm: String, school: School?) -> Bool {
        let people = staffFor(school)
        if people.isEmpty { return false }
        let toks = Set(Self.tokens(norm).filter { $0.count > 1 && !Self.staffHonorifics.contains($0) })
        for p in people {
            let full = p.name.lowercased()
            if !full.isEmpty, Self.containsPhrase(norm, full) { return true }
            let first = p.first.lowercased()
            let last = p.last.lowercased()
            if first.count > 2, last.count > 2, toks.contains(first), toks.contains(last) { return true }
        }
        return false
    }

    /// How a person reads on one line: "Brooke Abrams - Teacher - English".
    static func staffLine(_ p: StaffMember) -> String {
        var bits = [p.name]
        if !p.title.isEmpty { bits.append(p.title) } else if !p.department.isEmpty { bits.append(p.department) }
        return bits.joined(separator: " - ")
    }

    /// Where to go for a staff member's email address, and why the app has
    /// not got it.
    ///
    /// Edison publishes an address for 156 of its 2,105 staff: two elementary
    /// schools fill the field in, and its high school has set all 275 of its
    /// entries to "hidden". Carrying the few that exist would mean answering
    /// for some teachers and not others with no way for a parent to tell
    /// which, and would mean shipping a list of educators' addresses the
    /// district could no longer change.
    func staffContactTail(_ school: School?) -> String {
        var lines = ["I don't carry staff email addresses - most \(districtShort) schools do not publish them, and the ones that do keep them on their own page, where they stay current."]
        let rec = school.flatMap { s in pack.contacts.first { $0.schoolId == s.id } }
        if let r = rec, !r.phone.isEmpty, let s = school {
            lines.append("The \(s.name) office is \(r.phone) and will pass on a message.")
        } else if !pack.district.phone.isEmpty {
            lines.append("\(districtShort)'s main line is \(pack.district.phone).")
        }
        if let s = school, !s.url.isEmpty { lines.append("Staff list: \(s.url)") }
        return lines.joined(separator: "\n")
    }

    func resolveStaffLookup(_ ctx: Context) -> Answer {
        let school = ctx.school
        let people = staffFor(school)
        let where_ = school?.name ?? pack.district.name
        let sid = school?.id ?? ""
        let sources = school.map { [$0.url] } ?? []
        let asksContact = Self.matches(ctx.norm, #"\b(e-?mail|email|phone|number|contact|reach|call)\b"#)

        // Nothing loaded. Said plainly, because it fixes itself: the roster is
        // fetched for the saved school and then answers offline.
        if people.isEmpty {
            let t = school != nil
                ? "I haven't got \(where_)'s staff list yet. It comes from the school's own directory and needs a connection the first time; after that I can answer from it with no signal."
                : "Tell me which school and I'll look up who works there."
            return make(t, intent: "staff_lookup", kind: "no_roster",
                        sources: sources, confidence: 0.4, schoolId: sid)
        }

        let hit = staffMatches(ctx.norm, school: school)

        if hit.people.isEmpty {
            let near = staffNearMisses(ctx.norm, school: school)
            let head = "No one matching that is in \(where_)'s staff list, and I have all \(people.count) people on it."
            var lines = [head]
            if near.count == 1 {
                lines.append("")
                lines.append("Did you mean \(Self.staffLine(near[0]))?")
            } else if near.count > 1 {
                lines.append("")
                lines.append("Did you mean one of these?")
                for q in near { lines.append("- " + Self.staffLine(q)) }
            } else {
                // Nothing close either. Then the two things that are actually
                // likely.
                lines[0] = head + " The name may be spelt differently, or they may be at another school."
            }
            if asksContact { lines.append(""); lines.append(staffContactTail(school)) }
            return make(lines.joined(separator: "\n"), intent: "staff_lookup",
                        kind: near.isEmpty ? "not_found" : "did_you_mean",
                        sources: sources, confidence: near.isEmpty ? 0.55 : 0.6, schoolId: sid)
        }

        if hit.byName {
            let p = hit.people[0]
            let role = p.title.isEmpty ? p.department : p.title
            var lines = [role.isEmpty ? "\(p.name) is on \(where_)'s staff list."
                                      : "\(p.name) is \(role) at \(where_)."]
            if !p.title.isEmpty, !p.department.isEmpty,
               !p.title.lowercased().contains(p.department.lowercased()) {
                lines.append("Department: \(p.department)")
            }
            // Two people can share a surname: both get named rather than the
            // app picking one and sounding certain.
            if hit.people.count > 1 {
                lines.append("")
                lines.append("\(hit.people.count) people there match that name:")
                for q in hit.people.prefix(6) { lines.append("- " + Self.staffLine(q)) }
            }
            if asksContact { lines.append(""); lines.append(staffContactTail(school)) }
            return make(lines.joined(separator: "\n"), intent: "staff_lookup", kind: "person",
                        sources: sources, confidence: 0.85, schoolId: sid)
        }

        // "Who is the school nurse" has one answer, and a list of one reads
        // like the app could not quite manage a sentence.
        if hit.people.count == 1 {
            let p = hit.people[0]
            let role = p.title.isEmpty ? p.department : p.title
            var lines = [role.isEmpty ? "\(p.name) is on \(where_)'s staff list."
                                      : "\(p.name) is \(role) at \(where_)."]
            if asksContact { lines.append(""); lines.append(staffContactTail(school)) }
            return make(lines.joined(separator: "\n"), intent: "staff_lookup", kind: "role",
                        sources: sources, confidence: 0.85, schoolId: sid)
        }

        let shown = Array(hit.people.prefix(8))
        var lines = ["\(hit.people.count) people at \(where_) match:"]
        for p in shown { lines.append("- " + Self.staffLine(p)) }
        if hit.people.count > shown.count {
            lines.append("...and \(hit.people.count - shown.count) more.")
        }
        if asksContact { lines.append(""); lines.append(staffContactTail(school)) }
        return make(lines.joined(separator: "\n"), intent: "staff_lookup", kind: "role",
                    sources: sources, confidence: 0.8, schoolId: sid)
    }

    // MARK: - What parents ask

    struct ParentPick {
        var topic: Rules.ParentAnswers.Topic
        var reply: Rules.ParentAnswers.Reply
    }

    /// The answer from the rules file's `parentAnswers`, or nil.
    ///
    /// These are questions the monthly collection cannot answer, because the
    /// answer sits in a handbook or a fold-out section it does not read. They
    /// go first: before them, "when does the late bus leave" was answered
    /// "Saturday is a Saturday, so there is no school". Mirrors
    /// pickParentAnswer in web/engine.js and Find-ParentAnswer in the
    /// PowerShell engine.
    func pickParentAnswer(_ ctx: Context) -> ParentPick? {
        guard let cfg = rules.parentAnswers, let org = pack.district.orgId, cfg.districtId == org else { return nil }
        let q = ctx.norm.replacingOccurrences(of: "'", with: "")
        let level = ctx.school?.level ?? ctx.level ?? ""
        // "Is there school the day after the dance" is about the calendar.
        let ordinary = (cfg.ordinary ?? []).contains { Self.matches(q, $0) }
        for t in cfg.topics {
            if ordinary, t.always != true { continue }
            guard t.patterns.contains(where: { Self.matches(q, $0) }) else { continue }
            if (t.not ?? []).contains(where: { Self.matches(q, $0) }) { continue }
            let reply = t.answers.first { a in
                if let only = a.schools, !only.contains(ctx.school?.id ?? "") { return false }
                if let only = a.levels, !only.contains(level) { return false }
                return ctx.school != nil || !(a.text.contains("{school}") || a.text.contains("{phone}"))
            }
            // Nothing for this school: a later, more general topic may have it.
            if let reply { return ParentPick(topic: t, reply: reply) }
        }
        return nil
    }

    /// The next calendar entries whose title has one of these words.
    func parentDates(_ words: [String], _ ctx: Context) -> String {
        let today = Self.iso(ctx.today)
        let mine = pack.calendar.enumerated().filter { _, e in
            let title = e.title.lowercased()
            guard words.contains(where: { title.contains($0) }) else { return false }
            if e.scope == "district" { return true }
            guard let sid = ctx.school?.id else { return false }
            return e.schoolIds.contains(sid)
        }.sorted { a, b in
            a.element.date != b.element.date ? a.element.date < b.element.date : a.offset < b.offset
        }.map { $0.element }

        func line(_ e: CalendarEntry) -> String {
            let day = parsePackDate(e.date).map { dateLong($0) } ?? e.date
            guard let at = e.startTime, !at.isEmpty else { return "\(e.title): \(day)." }
            return "\(e.title): \(day), \(Self.format12(at))."
        }
        let next = mine.filter { ($0.endDate.isEmpty ? $0.date : $0.endDate) >= today }.prefix(4)
        if !next.isEmpty { return next.map(line).joined(separator: "\n") }
        guard let last = mine.last else { return "" }
        return "Nothing more is on the calendar right now. The last one was " + line(last)
    }

    func resolveParentAnswer(_ ctx: Context, _ pick: ParentPick) -> Answer {
        let a = pick.reply
        let contact = pack.contacts.first { $0.schoolId == ctx.school?.id }
        let phone = (contact?.phone).flatMap { $0.isEmpty ? nil : $0 } ?? pack.district.phone
        var text = a.text
            .replacingOccurrences(of: "{school}", with: ctx.school?.shortName ?? "")
            .replacingOccurrences(of: "{phone}", with: phone)

        if let words = pick.topic.calendar, a.until == nil {
            let dates = parentDates(words, ctx)
            if !dates.isEmpty { text = dates + "\n" + text }
        }
        if let until = a.until, Self.iso(ctx.today) > until {
            text = "This was true for the 2026-27 school year and may have changed since.\n" + text
        }

        var sources = [a.url ?? ""] + (a.more ?? [])
        if let source = a.source {
            let read = (a.read).flatMap { parsePackDate($0) }.map { fmt("MMMM d, yyyy", $0) } ?? ""
            text += "\nFrom \(source), read \(read)."
        } else {
            sources.append(contact?.url ?? pack.district.url)
        }

        // Something the school posted since beats a page read weeks ago.
        let terms = Self.tokens(ctx.norm).filter { $0.count > 2 && !stop.contains($0) }
        if let p = announcementMatches(terms: terms, school: ctx.school, top: 1).first {
            let hay = (p.title + " " + p.text).lowercased()
            let strong = terms.filter { Self.containsPhrase(hay, $0) }.count
            if strong >= 2 || strong == terms.count {
                text += "\n\nMore recently, on \(announcementDate(p.date)), \(districtShort) announced:\n\(p.text)"
                sources.append(links.feed)
            }
        }

        return make(text, intent: "parent_answer", kind: "fact", sources: sources,
                    confidence: a.notPublished == true ? 0.6 : 0.9, schoolId: ctx.school?.id ?? "")
    }

    // MARK: - Resolver: fact search

    static let stopWords: Set<String> = [
        "what", "when", "where", "who", "how", "why", "is", "are", "do", "does", "did", "the", "a", "an",
        "my", "our", "i", "we", "you", "to", "for", "of", "in", "on", "at", "it", "its", "be", "can", "could",
        "should", "would", "will", "there", "their", "and", "or", "if", "about", "from", "me", "kid", "kids",
        "child", "children", "son", "daughter", "school", "schools", "district", "please", "tell"
    ]

    func resolveFactSearch(_ ctx: Context) -> Answer {
        let all = Self.tokens(ctx.norm).filter { $0.count > 2 }
        var terms = all.filter { !stop.contains($0) && $0 != "next" && $0 != "upcoming" }
        if terms.isEmpty { terms = all }

        guard !terms.isEmpty else {
            return make("Ask me about school hours, closings, the calendar, absences, buses, meals or policies.",
                        intent: "fact_search", kind: "empty", confidence: 0.1)
        }

        let hits = factMatches(terms: terms, school: ctx.school, top: 3)
        guard let first = hits.first else {
            // Before giving up, the announcements. "When is the board
            // meeting" is in a post from last Tuesday and on no page
            // anywhere - the district's own site does not list board
            // meetings, it announces them. A crawl of pages can never answer
            // it; the feed can, and the app is already reading it.
            let news = announcementMatches(terms: terms, school: ctx.school, top: 2)
            if !news.isEmpty {
                var lines: [String] = []
                for p in news {
                    if !lines.isEmpty { lines.append("") }
                    lines.append("\(districtShort) announced this on \(announcementDate(p.date)):")
                    lines.append(p.text)
                }
                return make(lines.joined(separator: "\n"), intent: "announcements", kind: "match",
                            sources: [links.feed], confidence: 0.7, schoolId: ctx.school?.id ?? "")
            }
            // "I looked and it isn't there" and "nobody has read this
            // district's pages" are different, and only one is worth
            // rewording for.
            let where_ = links.site.isEmpty ? "the district's website" : links.site
            return make(pack.facts.isEmpty
                        ? "I don't have \(districtShort)'s pages - only its calendar and its closings. For policies, school hours and office numbers, check \(where_)."
                        : "I couldn't find that in the district's published pages. Try rewording, or check \(where_)",
                        intent: "fact_search", kind: "none",
                        sources: [links.site], confidence: 0.15)
        }

        var t = "\(first.fact.title):\n" + factExcerpt(first.fact, terms: terms)
        var srcs = [first.fact.url]
        if hits.count > 1 {
            let rest = hits.dropFirst()
            t += "\n\nAlso relevant: " + rest.map(\.fact.title).joined(separator: "; ") + "."
            srcs.append(contentsOf: rest.map(\.fact.url))
        }

        // A page can be right when it was crawled and wrong this morning.
        // Asked when the board meeting is, the app found the page listing the
        // year's meeting dates - correct, published, and overtaken four days
        // ago by an announcement moving December's. The page answer stays,
        // because it is usually the fuller one, and the newer thing is added
        // underneath rather than silently replacing it.
        //
        // Two matched words at least: one is a coincidence, and an unrelated
        // announcement bolted onto a good answer is worse than none.
        let newer = announcementMatches(terms: terms, school: ctx.school, top: 1)
        if let p = newer.first {
            let hay = (p.title + " " + p.text).lowercased()
            let strong = terms.filter { Self.containsPhrase(hay, $0) }.count
            if strong >= 2 {
                t += "\n\nMore recently, on \(announcementDate(p.date)), \(districtShort) announced:\n\(p.text)"
                srcs.append(links.feed)
            }
        }

        return make(t, intent: "fact_search", kind: "fact", sources: srcs,
                    confidence: min(0.8, 0.35 + 0.1 * first.score))
    }

    // MARK: - Retrieval

    struct FactHit { var fact: Fact; var score: Double }

    /// BM25-flavoured scoring. Title and tags are boosted because district
    /// page bodies are short and the page NAME usually carries the topic.
    func factMatches(terms: [String], school: School?, requireTags: [String] = [], top: Int = 3) -> [FactHit] {
        guard !pack.facts.isEmpty, !terms.isEmpty else { return [] }

        struct Doc { var fact: Fact; var title: String; var tags: String; var bag: [String: Double] }
        var df: [String: Double] = [:]
        var docs: [Doc] = []
        docs.reserveCapacity(pack.facts.count)

        for f in pack.facts {
            let title = f.title.lowercased()
            let tags = f.tags.joined(separator: " ").lowercased()
            var bag: [String: Double] = [:]
            for t in Self.tokens("\(title) \(f.text.lowercased()) \(tags)") {
                bag[t, default: 0] += 1
            }
            for k in bag.keys { df[k, default: 0] += 1 }
            docs.append(Doc(fact: f, title: title, tags: tags, bag: bag))
        }
        let n = Double(docs.count)

        var scored: [FactHit] = []
        for d in docs {
            if !requireTags.isEmpty, !requireTags.contains(where: { d.tags.contains($0) }) { continue }

            var score = 0.0
            for t in terms {
                let tf = d.bag[t] ?? 0
                guard tf > 0 else { continue }
                let dfv = df[t] ?? 1
                let idf = log(1.0 + (n - dfv + 0.5) / (dfv + 0.5))
                score += idf * (tf / (tf + 1.5))
                if Self.containsPhrase(d.title, t) { score += idf * 1.2 }
                if Self.containsPhrase(d.tags, t)  { score += idf * 1.0 }
            }
            guard score > 0 else { continue }

            // A question about one school is answered from that school's page
            // or a district-wide one, never from a different school's. Lincoln
            // has no attendance page, and a mere score penalty let JMI's page
            // win, handing a Lincoln parent JMI's attendance email.
            if let sid = school?.id {
                if d.fact.schoolId == sid { score *= 2.2 }
                else if !d.fact.schoolId.isEmpty { continue }
            } else if !d.fact.schoolId.isEmpty {
                score *= 0.7
            }

            // Staff pages (payroll, certification, tuition reimbursement) are
            // in the pack so the app covers everything the district
            // publishes, but a parent's question should not be answered from
            // one unless they clearly asked about it. If the query terms
            // overlap the page's own title, the penalty lifts.
            if d.fact.audience == "staff" {
                let deliberate = terms.contains { Self.containsPhrase(d.title, $0) }
                if !deliberate { score *= 0.2 }
            }

            scored.append(FactHit(fact: d.fact, score: score))
        }
        return Array(scored.sorted { $0.score > $1.score }.prefix(top))
    }

    /// Pulls the lines that mention the query terms, so an answer is a few
    /// relevant lines rather than a whole page.
    func factExcerpt(_ fact: Fact, terms: [String], maxChars: Int = 420) -> String {
        let lines = fact.text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }

        var scored: [(Int, Int, String)] = []
        for (i, line) in lines.enumerated() {
            let l = line.lowercased()
            var hits = terms.reduce(0) { $0 + (Self.containsPhrase(l, $1) ? 1 : 0) }
            if Self.matches(l, "\\d{3}[-.\\s]\\d{3}[-.\\s]\\d{4}") { hits += 2 }
            if Self.matches(l, "@[a-z0-9.\\-]+\\.[a-z]{2,}")       { hits += 1 }
            scored.append((i, hits, line))
        }

        var keep = scored.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.prefix(6).map { $0 }
        if keep.isEmpty { keep = Array(scored.prefix(4)) }
        let ordered = keep.sorted { $0.0 < $1.0 }

        var out = ""
        for k in ordered {
            if !out.isEmpty { out += "\n" }
            if out.count + k.2.count > maxChars { break }
            out += k.2
        }
        return out.isEmpty ? lines[0] : out
    }
}
