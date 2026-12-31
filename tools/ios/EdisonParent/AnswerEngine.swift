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
    private let openDay: NSRegularExpression?

    /// Whether the district itself lists days off, and so speaks for every
    /// school; and the schools that list their own, each for itself and for no
    /// other.
    let districtSchedule: Bool
    let schoolsWithSchedule: Set<String>

    /// What has been worked out about this calendar so far. A screen asks
    /// about ninety days at a time.
    private final class Found {
        var starts: [String: String] = [:], ends: [String: String] = [:]
        var seasons: [String: Season] = [:]
        var own: Rules.ParentAnswers?
        var words: Set<String>?
    }
    private let found = Found()
    /// `some` is the first day that is anybody's, `sure` the last one in spring
    /// that the calendar says anything about.
    struct Season { var first = "", some = "", last = "", sure = "", begun = "" }

    /// The kinds of entry that make a calendar a school calendar rather than
    /// a list of events.
    static let scheduleKinds: Set<String> = [
        "closed", "break", "early_dismissal", "single_session",
        "delayed_opening", "no_school_students", "first_day", "last_day"
    ]

    /// The kinds that say there is no school. A calendar without one of them
    /// has not said which days are off, so it cannot say that the others are
    /// not.
    static let offKinds: Set<String> = ["closed", "break", "no_school_students"]

    /// The other districts this app carries in full, so that a question naming
    /// one of their schools is answered from their calendar and never from
    /// this one. See `elsewhere`.
    let others: [KnowledgePack]

    /// Whether each school keeps its own hours, rather than each level.
    let schoolBells: Bool

    /// Set when nobody can see this district's emergency closings from here.
    /// The calendar still says which days are off, but "open" then only means
    /// "planned to be open", and every such answer says so.
    let blind: KnowledgePack.Closings?

    /// Every district the app can be pointed at, by its short name, to know
    /// another town's name when it hears one. See `stranger`.
    let places: [String: [DistrictRef]]

    init(pack: KnowledgePack, rules: Rules, others: [KnowledgePack] = [], places: [String: [DistrictRef]] = [:]) {
        self.pack = pack
        self.places = places
        self.others = others.filter { ($0.district.orgId ?? 0) != (pack.district.orgId ?? 0) }
        self.schoolBells = pack.bells.contains { !($0.schoolId ?? "").isEmpty }
        self.blind = pack.blind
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

        let short = pack.district.short
        self.districtShort = short.isEmpty ? "the district" : short
        self.allSchoolsLabel = short.isEmpty ? "schools in the district" : short + " schools"

        var words = Self.stopWords
        for w in pack.district.name.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted) where w.count > 2 {
            words.insert(w)
        }
        self.stop = words

        var district = false, own: Set<String> = []
        for e in pack.calendar where Self.offKinds.contains(e.kind) {
            if e.scope != "district" { own.formUnion(e.schoolIds) }
            else if pack.perSchool != true { district = true }
            else { own.formUnion(pack.schools.map(\.id)) }
        }
        self.districtSchedule = district
        self.schoolsWithSchedule = own
        self.publishesSchoolSchedule = district || !own.isEmpty
        self.openDay = rules.openDay.flatMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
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

    // MARK: - A school somewhere else

    /// What a question has to say to be about `p`, a district other than this
    /// one.
    private func namesOf(_ p: KnowledgePack) -> [String] {
        let here = pack.district.orgId ?? 0
        var say = p.names ?? []
        if (p.near ?? []).contains(here) { say += p.nearNames ?? [] }
        if let next = (pack.neighbours ?? []).first(where: { $0.orgId == p.district.orgId }) {
            say += next.say ?? []
            // Their schools' names in full. A short one on its own - "Lincoln",
            // "Washington" - may be a birthday, or somebody's name.
            for s in p.schools {
                say += [s.name, s.shortName].filter { $0.trimmingCharacters(in: .whitespaces).contains(" ") }
            }
        }
        return say
    }

    private static let join = "(?:,|&|/|and|or|nor|plus|vs|versus)"
    private static let lead = "(?:(?:at|in|for|to|the|is|are|does|do|about|both|either)\\s+)*"

    private static func phrase(_ n: String) -> String {
        n.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
    }

    /// The question without these names, and without the "and" that held them.
    static func cutNames(_ norm: String, _ names: [String]) -> String {
        var t = norm
        func swap(_ pattern: String, _ with: String) { t = t.replacingOccurrences(of: pattern, with: with, options: .regularExpression) }
        for n in names.filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            swap("(^|[^a-z0-9])\(phrase(n))(?:'s|s')?(?=[^a-z0-9]|$)", "$1\u{1}")
        }
        swap("\u{1}(?:\\s*\u{1})+", "\u{1}")
        swap("\u{1}\\s*\(join)(?![a-z])\\s*\(lead)", " ")
        swap("\\s*(?:,|&|/|\\s(?:and|or|nor|plus|vs|versus))\\s*\(lead)\u{1}", " ")
        swap("\u{1}", " ")
        swap("\\s+", " ")
        return t.trimmingCharacters(in: .whitespaces)
    }

    struct NamedSchool { var school: School, by: String, at: Int }

    /// Every school of this district that a question names, in the order
    /// named.
    func schoolsNamed(_ norm: String) -> [NamedSchool] {
        var out: [NamedSchool] = []
        // "Closed for Lincoln's birthday", "for MLK day": the day, not the
        // school.
        var t = norm.replacingOccurrences(of: "(^|[^a-z])(for|on) mlk day(?![a-z])", with: "$1$2 the holiday", options: .regularExpression)
            .replacingOccurrences(of: #"\b(washington|lincoln|franklin|jefferson|martin luther king(?: jr)?|mlk)(?:'?s)? (?:day|birthday|holiday)\b"#, with: "the holiday", options: .regularExpression)
        for _ in 0..<12 {
            let m = matchSchool(t)
            guard let s = m.school,
                  let r = t.range(of: "(?<![a-z0-9])\(Self.phrase(m.by))(?=[^a-z0-9]|$)", options: .regularExpression) else { break }
            let at = t.distance(from: t.startIndex, to: r.lowerBound)
            t.replaceSubrange(r, with: String(repeating: "#", count: t.distance(from: r.lowerBound, to: r.upperBound)))
            if !out.contains(where: { $0.school.id == s.id }) { out.append(.init(school: s, by: m.by, at: at)) }
        }
        return out.sorted { $0.at < $1.at }
    }

    /// The names of this district itself that a question has in it.
    func namesHere(_ norm: String) -> [String] {
        let name = pack.district.name
        let town = Self.shortDistrictName(name).replacingOccurrences(of: "(?i) (township|twp|boro|borough)$", with: "", options: .regularExpression)
        var say = [name, pack.district.shortName ?? "", town, "our district", "my district", "our schools"] + (pack.names ?? []) + (pack.nearNames ?? [])
        if Self.matches(name.lowercased(), #"\btownship\b"#) { say += ["the township", "township schools", "\(town) township"] }
        for o in others { for n in o.neighbours ?? [] where n.orgId == pack.district.orgId { say += n.say ?? [] } }
        var seen: Set<String> = []
        return say.map(Self.normalize).filter { !$0.isEmpty && seen.insert($0).inserted && Self.containsPhrase(norm, $0) }.filter { n in
            // "Edison Academy in Edison" is an address.
            guard let r = norm.range(of: "(?<![a-z0-9])\(NSRegularExpression.escapedPattern(for: n))(?![a-z0-9]|,?\\s+n\\.?j\\b)", options: .regularExpression) else { return false }
            return n.contains(" ") || !Self.matches(norm[..<r.lowerBound].trimmingCharacters(in: .whitespaces), #"\b(?:in|near|of)$"#)
        }
    }

    struct Elsewhere {
        var pack: KnowledgePack
        /// The question is about this district too. `here` and `there` are
        /// then the question as each of the two is to be asked it.
        var both = false
        var here = "", there = ""
    }

    /// The other district this question is about, or nil.
    ///
    /// "When is spring break at Edison Academy", from a family whose district
    /// is Edison Township, was answered with the township's spring break. The
    /// academy is in the same town and belongs to somebody else, with another
    /// calendar, and a parent has no reason to know that the app does not.
    /// Mirrors `elsewhere` in web/engine.js, but for what the question before
    /// this one was about: here each question is answered by itself.
    func elsewhere(_ norm: String) -> Elsewhere? {
        let own = matchSchool(norm)
        for p in others {
            let names = namesOf(p).map(Self.normalize)
                .filter { !$0.isEmpty && Self.containsPhrase(norm, $0) }
                .sorted { $0.count > $1.count }
            guard let by = names.first else { continue }
            if own.school != nil, own.by.contains(by) { continue }   // this district has one of that name too
            let here = Self.cutNames(norm, names + p.schools.map { $0.name.lowercased() })
            let mine = schoolsNamed(here), town = namesHere(here)
            if mine.isEmpty && town.isEmpty { return Elsewhere(pack: p) }
            let there = Self.cutNames(norm, mine.map(\.by) + town.filter { n in !names.contains { Self.containsPhrase($0, n) } })
            return Elsewhere(pack: p, both: true, here: here, there: there)
        }
        return nil
    }

    private func answerFrom(_ there: KnowledgePack, _ query: String, today: Date) -> Answer {
        var p = there
        if p.closings == nil, !(p.alertFeedUrl ?? "").isEmpty {
            // Its announcements can be read, but nobody has read them just now.
            p.closings = .init(
                seen: false,
                where: p.district.url.replacingOccurrences(of: "^https?://(www\\.)?|/+$", with: "", options: .regularExpression),
                unread: true, choose: p.district.shortName ?? p.district.name)
        }
        var a = AnswerEngine(pack: p, rules: rules).answer(query, today: today)
        if a.intent == "safety" || a.intent == "language" { return a }
        let s = p.schools.first { $0.id == a.debug.schoolSlot }
        a.text = "\(s.map { $0.name + " is" } ?? "Those schools are") in \(p.district.name), a separate district from \(districtShort).\n\(a.text)"
        return a
    }

    /// Said with anything that calls a day open, for a district whose closings
    /// cannot be seen from here.
    var blindNote: String {
        guard let blind else { return "" }
        return blind.unread == true
            ? "This doesn't include emergency closings. On a bad-weather day, check \(blind.where), or choose \(blind.choose ?? districtShort) in Settings."
            : "Schoolo can't see emergency closings for these schools. On a bad-weather day, check \(blind.where)."
    }

    private func withBlindNote(_ said: Answer, _ ctx: Context) -> Answer {
        guard blind != nil, !["closed", "weekend", "unclear_date", "no_schedule", "check", "in_session"].contains(said.kind),
              ["school_status", "day_schedule", "bell_times"].contains(said.intent)
                || (said.intent == "next_occurrence" && said.kind == "open") else { return said }
        // Nobody announces a snow day two weeks ahead.
        func ahead(_ d: Date) -> Int { calendar.dateComponents([.day], from: ctx.today, to: d).day ?? 0 }
        guard ctx.date.map({ ahead($0.start) <= 7 && ahead($0.end) >= 0 }) ?? (said.intent != "bell_times") else { return said }
        var a = said
        // "Is there a snow day tomorrow" is the one question the calendar has
        // no say in, and "No" would be a guess.
        if a.intent != "bell_times",
           Self.matches(ctx.norm, #"\b(snow\w*|weather|storm|ice|closings?|closures?|cancel\w*|called off|delay\w*)\b"#) {
            let plain = a.text.replacingOccurrences(of: "^(?:Yes|No) - ", with: "", options: .regularExpression)
            a.text = "I can't tell. \(blindNote)\nWhat the calendar says: \(plain)"
            a.kind = "check"
            a.confidence = 0.4
            return a
        }
        a.text += "\n" + blindNote
        return a
    }

    // MARK: - A town or a school this app knows nothing about

    /// Words that stand before "school" without being the name of one. The
    /// same list as NOT_A_NAME in web/engine.js.
    static let notAName = Set("""
        a an the my our your their his her its this that these those any all every each both some other
        another different one two three same whole entire which what whose when where who how why no
        not if whether is are was were be been am do does did will would can could should has have had
        going get gets got go goes let lets start starts end ends open opens close closes closed cancel
        cancelled canceled in on at to for from of off out by with about after before during until till
        between near around into over under up down and or but so then than as there here it they we i
        you he she me us them kid kids child children son sons daughter daughters boy girl twins
        student students parent parents teacher teachers staff district districts township town city
        county state local area nearby neighborhood home public private charter catholic magnet virtual
        online remote person regular normal usual full half early late delayed special ed next last
        first second third final new old current previous best good summer winter spring fall autumn
        snow rain bad weather day days night morning afternoon evening noon week weekend month year
        today tomorrow tonight yesterday now still monday tuesday wednesday thursday friday saturday
        sunday january february march april may june july august september october november december
        christmas thanksgiving easter holiday holidays break recess school schools high middle
        elementary primary intermediate junior senior upper lower grade grades preschool pre k
        kindergarten nursery hs ms es lunch bus buses sports football basketball soccer band drama art
        music science math reading history language spanish english driver drivers driving dance test
        testing exam field trip trips spirit picture photo board meeting office time times hours bell
        schedule calendar supply supplies uniform dress code nurse health medical attendance absence
        absent report number phone address email website list back towards per please think know tell
        me does session class classes effect general total progress place nj jersey states usa america
        uk canada
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Places that are also ordinary words. "In spring" is not a town in Texas.
    static let plainWords = Set("""
        spring liberty hope person reading independence winters north south noon early central union
        fall columbus ball bath cook core crisp drew flint grove hardy hart lake manor mason noble
        ocean page perry pike pine queen rapid royal rush star tea wise wood worth 7 54 104 168 214 309
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let kindOfSchool = "(?:high|middle|elementary|intermediate|primary|junior high)"

    /// Every district the app can be pointed at, by the short name a parent
    /// uses.
    static func placeNames(_ directory: [DistrictRef]) -> [String: [DistrictRef]] {
        var out: [String: [DistrictRef]] = [:]
        for d in directory {
            let n = tokens(shortDistrictName(d.n).lowercased()).joined(separator: " ")
            if n.count >= 4 { out[n, default: []].append(d) }
        }
        return out
    }

    struct Stranger { var name: String; var found: [DistrictRef] }

    /// The words this district and its schools go by.
    private var ownWords: Set<String> {
        if let w = found.words { return w }
        var w = Set(Self.tokens(pack.district.name.lowercased()))
        for s in pack.schools {
            for t in [s.name, s.shortName] + s.aliases {
                w.formUnion(Self.tokens(t.lowercased().filter { $0 != "." && $0 != "'" }))
            }
        }
        w.subtract(Self.notAName)
        found.words = w
        return w
    }

    /// A school or a town in the question that is none of this district's, or
    /// nil.
    ///
    /// "Is there school at East Brunswick High tomorrow", asked with Edison
    /// chosen, was answered "Yes - Edison schools are open". True, and about
    /// somebody else's children. The app has one district's calendar in front
    /// of it, and nothing to say about any other. Mirrors `stranger` in
    /// web/engine.js.
    func stranger(_ norm: String) -> Stranger? {
        guard !pack.schools.isEmpty, matchSchool(norm).school == nil,
              !Self.matches(norm, #"\b(transfer\w*|mov(e|ed|ing)|regist\w*|enrol\w*|liv(e|es|ing)|resid\w*|tuition|vs|versus|against|games?|play(s|ing)?|away)\b"#) else { return nil }
        let words = Self.tokens(norm.filter { $0 != "." && $0 != "'" }), q = words.joined(separator: " ")
        let mine = ownWords
        // Somebody's own school, spelled a letter or two out, is still theirs.
        func own(_ name: String) -> Bool {
            Self.tokens(name).contains { w in
                if mine.contains(w) { return true }
                let most = w.count >= 7 ? 2 : 1
                return w.count >= 4 && mine.contains { $0.count >= 4 && Self.editDistance(w, $0, max: most) <= most }
            }
        }
        func isName(_ name: String) -> Bool {
            let w = Self.tokens(name)
            return !w.isEmpty && !w.contains { Self.notAName.contains($0) || $0.first!.isNumber }
        }

        // A town: "in Metuchen", "Metuchen schools".
        let area = "(?:township|twp|boro|borough|county|city|area|regional|independent|unified|public|community)"
        let small = "(?:(?:township|boro|borough|county|city) )?"
        if !places.isEmpty {
            for i in words.indices {
                for n in [2, 1] where i + n <= words.count {
                    let these = Array(words[i..<(i + n)]), name = these.joined(separator: " ")
                    guard let found = places[name], !own(name), !these.allSatisfy(Self.notAName.contains) else { continue }
                    let before = i > 0 ? words[i - 1] : "", after = words[(i + n)...].joined(separator: " ")
                    let asSchool = Self.matches(after, "^(?:\(area) )*(?:schools?|isd|usd|cisd|cusd|school district|district|academy|\(Self.kindOfSchool))(?: |$)")
                    let asPlace = ["in", "at", "for"].contains(before)
                        && Self.matches(after, "^(?:$|(?:nj|on|for|today|tonight|tomorrow|this|next|is|are|open|closed|schools?|during|over|township|boro|borough|mon|tues|wednes|thurs|fri)(?: |day|$))")
                    let asked = (["is", "are", "will", "was", "were", "did", "does"].contains(before)
                                 && Self.matches(after, "^\(small)(?:open|closed|closing|close|off|out|in|having|have|on|delayed|be)(?: |$)"))
                        || Self.matches(after, "^\(small)(?:hours|calendar|schedule|closings?|closures?|delays?|spring break|winter break|snow days?|bell times?)(?: |$)")
                    guard asSchool || asPlace || asked else { continue }
                    if Self.plainWords.contains(name), !Self.matches(after, "^(?:isd|usd|cisd|cusd|public schools|school district|independent school)") { continue }
                    return Stranger(name: name, found: found)
                }
            }
        }
        // A school by name that this district does not have.
        if let m = Self.capture(q, "\\b(?:at|in|for|does|do|is|are|will|did|when|the|of) ((?:[a-z]+ ){1,3})(?:\(Self.kindOfSchool)(?: school)?|academy)(?: |$)"), let said = m[1] {
            let name = Self.tokens(said).drop { Self.notAName.contains($0) }.joined(separator: " ")
            if isName(name), !own(name) { return Stranger(name: name, found: []) }
        }
        // A town that is in no list at all.
        if let m = Self.capture(q, #"\b(?:school|schools|classes|closings?|closed|open|delay|snow day|off) in ((?:[a-z]+ ){0,2}?[a-z]+)(?: (?:isd|usd|township|twp|boro|borough|county|schools?|district))*(?= (?:today|tonight|tomorrow|on|this|next|for|over|during|mon|tue|wed|thu|fri)|$)"#), let said = m[1] {
            let name = said.replacingOccurrences(of: " (?:isd|usd|township|twp|boro|borough)$", with: "", options: .regularExpression)
            if isName(name), !own(name) { return Stranger(name: name, found: []) }
        }
        return nil
    }

    func strangerAnswer(_ who: Stranger) -> Answer {
        let name = who.name.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        let only = "I only have the calendar for \(pack.district.name), so I'd be guessing."
        let t = who.found.isEmpty
            ? "\(name) isn't one of the schools or towns I have for \(districtShort). \(only)\nIf it's in another district, you can look for that district in Settings."
            : who.found.count == 1
            ? "\(name) is a different district from \(districtShort). \(only)\nYou can choose \(who.found[0].n) in Settings."
            : "\(name) is a different district from \(districtShort). \(only)\nMore than one district has that name. You can look for yours in Settings."
        var a = make(t, intent: "other_district", kind: "not_here", confidence: 0.5)
        a.debug.resolver = "other_district"
        return a
    }

    // MARK: - Entry point

    func answer(_ query: String, today: Date = Date(), defaultSchoolId: String = "") -> Answer {
        // Said the same whoever it is about, and read from the words as typed.
        if safetyAnswer(query) != nil || !languageOf(query).isEmpty {
            return answerHere(query, today: today, defaultSchoolId: defaultSchoolId)
        }
        guard !others.isEmpty, let there = elsewhere(Self.normalize(query)) else {
            return answerEach(query, today: today, defaultSchoolId: defaultSchoolId)
        }
        let a = answerFrom(there.pack, there.both ? there.there : query, today: today)
        if !there.both { return a }
        // "Is there school at Edison High and Edison Academy": one of each.
        var b = answerEach(there.here, today: today, defaultSchoolId: defaultSchoolId)
        b.text += "\n\n" + a.text
        b.intent = "two_districts"
        b.kind = "both"
        b.sources += a.sources.filter { !b.sources.contains($0) }
        b.confidence = min(a.confidence, b.confidence)
        return b
    }

    /// "Are JPS and Edison High open on Friday" was answered for one of them,
    /// and nothing said that the other had been left out. Each school that a
    /// question names gets its own answer.
    private func answerEach(_ query: String, today: Date, defaultSchoolId: String) -> Answer {
        let norm = Self.normalize(query), named = schoolsNamed(norm)
        guard named.count > 1, Self.joined(norm, named) else {
            return answerHere(query, today: today, defaultSchoolId: defaultSchoolId)
        }
        let asked = named.prefix(4)
        var said: [(a: Answer, who: [School])] = []
        for n in asked {
            let q = Self.cutNames(norm, named.filter { $0.school.id != n.school.id }.map(\.by))
            let a = answerHere(q, today: today, defaultSchoolId: n.school.id)
            if let i = said.firstIndex(where: { $0.a.text == a.text }) { said[i].who.append(n.school) } else { said.append((a, [n.school])) }
        }
        var out = said[0].a
        out.text = said.map { x in
            let itself = x.who.contains { s in [s.name, s.shortName].contains { !$0.isEmpty && x.a.text.contains($0) } }
            return said.count > 1 && !itself ? "\(x.who.map(\.shortName).joined(separator: " and ")): \(x.a.text)" : x.a.text
        }.joined(separator: "\n\n")
        if named.count > asked.count {
            out.text += "\n\nThat is \(asked.count) of the \(named.count) schools you named. Ask again about \(Self.list(named.dropFirst(4).map(\.school.shortName)))."
        }
        if said.contains(where: { $0.a.kind != out.kind }) { out.kind = "both" }
        for x in said.dropFirst() { out.sources += x.a.sources.filter { !out.sources.contains($0) } }
        out.confidence = said.map(\.a.confidence).min() ?? out.confidence
        return out
    }

    /// "JPS and Edison High", not "transfer from JPS to Edison High" or "the
    /// JPS game at Edison High".
    private static func joined(_ norm: String, _ named: [NamedSchool]) -> Bool {
        if matches(norm, #"\b(transfer\w*|games?|play(?:s|ing)?|against|versus|vs|from .* to|between|move|moving|far|distance|directions?|walk)\b"#) { return false }
        let c = Array(norm)
        for i in 1..<named.count {
            let from = min(named[i - 1].at + named[i - 1].by.count, c.count), to = min(named[i].at, c.count)
            let between = from < to ? String(c[from..<to]) + " " : " "
            if !matches(between, #"(^|[^a-z])(and|or|nor|plus|but|than|what about|how about)(?![a-z])|[,&/]"#),
               matches(between.replacingOccurrences(of: #"\b(high|middle|elementary|primary|intermediate)?\s*schools?\b"#, with: "", options: .regularExpression), "[a-z]") { return false }
        }
        return true
    }

    private func answerHere(_ query: String, today: Date, defaultSchoolId: String) -> Answer {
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

        if let slip = noSuchDate(norm, today: todayStart) {
            var a = make(slip, intent: "no_such_date", kind: "none", confidence: 0.9)
            a.debug.resolver = "no_such_date"
            return a
        }

        if let other = stranger(norm) { return strangerAnswer(other) }

        // The day first: "MLK Day" is a holiday, not a question about MLK
        // school.
        let usual = pack.schools.first { $0.id == defaultSchoolId }
        var date = resolveDate(norm, today: todayStart, school: resolveSchool(norm) ?? usual)
        let rest = date.map { Self.withoutPhrase(norm, $0.phrase) } ?? norm
        if date == nil, let was = resolveDay(norm, today: todayStart, school: resolveSchool(norm) ?? usual), gone(was, norm, todayStart),
           Self.matches(was.phrase, "^(?:the )?day (?:before|after) ") || resolveBreak(norm) == nil {
            let edge = Self.matches(was.phrase, "^(?:the )?day (?:before|after) ")
            var a = make("\(edge ? "That day" : "The next \(Self.titleCase(was.phrase))") isn't on the calendar yet. The last one was \(dateLong(was.start)).",
                         intent: "school_status", kind: "none", sources: [links.calendar], confidence: 0.7)
            a.debug.resolver = "school_status"
            return a
        }

        // "When do middle schools get out", from a parent whose saved school
        // is an elementary: the question is about the middle schools, and the
        // saved school's half day is not theirs.
        let level = resolveLevel(norm)
        let fits = level == nil || usual?.level.isEmpty != false || usual?.level == level
        let school = resolveSchool(date?.holiday == true ? rest : norm) ?? (fits ? usual : nil)

        if date == nil, let g = Self.capture(norm, #"(?:^|[^a-z0-9])the (\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])(?!\s+(?:grade|grader|period|street|st|ave|avenue|quarter|marking|day|week|time|floor|annual)s?(?![a-z]))"#),
           let dom = Int(g[1] ?? ""), let d = nextDayOfMonth(dom, todayStart) {
            date = DateSlot(start: d, end: d, isRange: false, phrase: "the \(dom)")
        }

        // The Early Learning Center is not "early" anything.
        let plainNorm = norm.replacingOccurrences(of: "(^|[^a-z])early (learning|childhood)(?![a-z])", with: "$1$2", options: .regularExpression)
        var ctx = Context(
            query: query,
            norm: norm,
            today: todayStart,
            school: school,
            level: level,
            date: date,
            scheduleKind: resolveScheduleKind(plainNorm),
            breakName: resolveBreak(norm),
            counting: Self.asksForCount(norm),
            subject: eventSubject(norm),
            eventWords: eventWords(rest)
        )

        let scores = intentScores(plainNorm)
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
        // "Thanksgiving next year" is not the next thing on the calendar.
        let upNext = norm.replacingOccurrences(of: "(?<![a-z])next (school )?(year|month|week|(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|satur|sun)(?:day)?)(?![a-z])", with: "", options: .regularExpression)
        if ctx.breakName != nil, !Self.containsPhrase(upNext, "next") {
            resolver = "break_dates"
        } else if resolver == "next_occurrence", ctx.date != nil, upNext != norm, !Self.containsPhrase(upNext, "next") {
            if ctx.date?.isRange == false {
                resolver = Self.matches(norm, #"\bwhat time\b|\bhow (early|late)\b|\bwhen (do|does|will|is|are)\b.*\b(out|start|begin|end|over|open|dismiss\w*|finish)\b"#) ? "bell_times"
                    : ctx.scheduleKind != nil && ctx.scheduleKind != "closed" ? "day_schedule" : "school_status"
            }
            // "Next month", and nothing else, is every date in it.
            else if !rest.trimmingCharacters(in: .whitespaces).isEmpty { resolver = "day_schedule" }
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
            if Self.asksForAll(norm) || namedYear(norm, todayStart) != nil || namedSchoolYear(norm, todayStart) != nil,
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
        } else if Self.matches(norm, #"\b(first|last) day of (school|classes|the school year)\b|\bwhen (does|do|will) (school|classes) (start|begin|open)\b.*\b(august|september|next (school )?year)\b"#) {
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
        // "Do we have Monday off", "is Monday a holiday"
        if resolver == "fact_search", let d = ctx.date, !d.holiday, Self.matches(norm, #"\boff\b|\bholiday\b|\bhave (any )?(school|classes)\b"#) { resolver = "school_status" }
        // "Is there a delay today", "any closings", "did they cancel school"
        if ["fact_search", "school_status", "day_schedule", "calendar_list"].contains(resolver), ctx.date?.isRange != true,
           Self.matches(norm, #"\b(delays?|delayed|closings?|closures?|(cancel|cancelled|canceled|call off|called off|calling off) (school|class|classes)|(school|classes) (\w+ )?(cancelled|canceled|called off))\b"#),
           !Self.matches(norm, #"\b(how|why|who|where|when|what|list|next|last|policy|policies|procedures?|notif\w*|find out|number|hotline|text|alerts?|times?|hours|roads?|streets?|bus|buses|library|office|offices|permanent\w*|disabilit\w*|speech|development\w*|learning|ever|usually|many)\b"#) {
            let late = Self.matches(norm, #"\bdelay"#)
            if late { ctx.scheduleKind = "delayed_opening" }
            resolver = late ? "day_schedule" : "school_status"
        }
        if resolver == "day_schedule", ctx.date == nil, Self.matches(norm, #"\bwhat happens\b|\bwhat time\b|^when (?:do|does)\b"#) { resolver = "bell_times" }
        if Self.matches(norm, #"\blast (?:school |full )?day\b.*\b(?:before|until)\b"#) { resolver = "break_dates" }
        else if Self.matches(norm, #"^(?:what|which) day (?:does|do|will|is) (?:the )?(?:school|classes|school year)(?: year)? (?:end|over|let out|get out|finish)"#) {
            ctx.breakName = "summer break"; resolver = "break_dates"
        }
        // "Is the day before Thanksgiving a half day" is about that day.
        else if resolver == "break_dates", let d = ctx.date, !d.isRange, Self.matches(d.phrase, "^day (?:before|after) "), !Self.matches(norm, #"^when\b"#) {
            resolver = ctx.scheduleKind != nil && ctx.scheduleKind != "closed" ? "day_schedule" : Self.matches(norm, #"\bwhat time\b"#) ? "bell_times" : "school_status"
        }
        if ["school_status", "day_schedule", "fact_search"].contains(resolver), ctx.date == nil, Self.matches(norm, #"\b(?:during|in|over) (?:the )?summer\b"#),
           Self.matches(norm, #"\bschool\b"#), Self.matches(norm, #"^(?:is|do|does|are|will)\b"#) {
            ctx.breakName = "summer break"; resolver = "break_dates"
        }
        if resolver == "fact_search", ctx.date?.holiday == true, Self.matches(norm, #"\boff\b|\bholiday\b"#) { resolver = "school_status" }
        if resolver == "fact_search", ctx.date?.isRange == true, Self.matches(norm, #"\bfull week\b"#) { resolver = "school_status" }
        // "When does JPS get out", "what time is early release today"
        var plainly = false
        if let p = rules.shapes?.dayTimes, Self.matches(bare, p), !Self.matches(bare, rules.shapes?.notDayTimes ?? "$^"),
           !Self.matches(bare, rules.shapes?.notHours ?? "$^"), ctx.breakName == nil, ctx.subject == nil,
           school != nil || level != nil || Self.matches(norm, #"\b(schools?|kids?|son|daughter|child|children|students?|they|he|she|classes|elementary|early (release|dismissal))\b"#),
           ctx.date?.isRange != true {
            resolver = "bell_times"; plainly = true
        } else if ["fact_search", "school_status", "day_schedule"].contains(resolver),
                  Self.matches(norm, #"^(is|will) there\b.{0,20}\bearly (release|dismissal)\b"#) {
            resolver = "day_schedule"; plainly = true
        }
        // "What time does preschool start": the schools that are one.
        if resolver == "bell_times", Self.matches(norm, #"\b(pre-?k|pre school|preschool)\b"#) {
            func isOne(_ s: School) -> Bool { Self.matches(s.name.lowercased(), #"\b(preschool|early (learning|childhood))\b"#) }
            let own = pack.schools.filter(isOne)
            if !own.isEmpty, ctx.school.map(isOne) != true { ctx.school = nil; ctx.levels = own.map(\.level) }
        }
        // "Do I need to send my kid on Monday"
        if Self.matches(norm, #"^(?:do|does|should|can|am) i (?:(?:need|have|supposed) to |still )*(?:send|bring|take|drop off) (?:my |the |our )?(?:kids?|child|children|son|daughter)(?: (?:in|to school|off))*(?: (?:on|for|this|next|today|tomorrow|(?:mon|tues|wednes|thurs|fri)day))*$"#) { resolver = "school_status"; plainly = true }
        if Self.matches(norm, Self.nextSchoolDay + #"|\bnext long weekend\b"#) { resolver = "next_occurrence" }
        if resolver == "fact_search" || resolver == "contact_info",
           staffNamesSomeone(norm, school: ctx.school) {
            resolver = "staff_lookup"
        }

        // What parents ask and the collection misses.
        let parent = plainly || staffNamesSomeone(norm, school: ctx.school) ? nil : pickParentAnswer(ctx)
        if let parent { resolver = "parent_answer:" + parent.topic.id }

        let debug = Answer.Debug(
            resolver: resolver,
            topIntent: top?.id ?? "",
            topScore: top?.score ?? 0,
            dateSlot: ctx.date.map { "\(iso($0.start))..\(iso($0.end)) (\($0.phrase))" } ?? "",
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
        result = withBlindNote(result, ctx)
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
        /// For a question about a kind of school that has no level of its own.
        var levels: [String]? = nil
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
        // "2028-01-04" is one date with its year first. Left as it is, the end
        // of it reads as January 4 of no particular year.
        s = s.replacingOccurrences(of: "(^|[^0-9])(20\\d{2})([-/.])(\\d{1,2})\\3(\\d{1,2})(?![0-9])", with: "$1$4/$5/$2",
                                   options: .regularExpression)
        // "jan 4 '28", "feb 15 28"
        s = s.replacingOccurrences(of: #"(\d(?:st|nd|rd|th)?,?\s+)'(\d{2})(?![0-9])"#, with: "$1\\20$2", options: .regularExpression)
        s = s.replacingOccurrences(of: #"((?:^|[^a-z])(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+)(2[7-9]|3\d)(?![0-9a-z:/-]|\s*(?:am|pm|min|hour|day|and|to|or)(?![a-z]))"#,
                                   with: "$1\\20$2", options: .regularExpression)
        // "What are todays hours", "thursdays dismissal time"
        s = s.replacingOccurrences(of: "(^|[^a-z])(today|tomorrow|tonight|yesterday)s(?![a-z])", with: "$1$2's", options: .regularExpression)
            .replacingOccurrences(of: "(^|[^a-z])((?:mon|tues|wednes|thurs|fri)day)s(?= (?:school |early |half |single |delayed |late )*(?:dismissal|schedule|hours|times?|start|opening|session|bells?)(?![a-z]))",
                                  with: "$1$2's", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        // "Closed for MLK" is about the holiday. "Is MLK closed" is about the
        // school.
        return s.replacingOccurrences(of: #"(^|[^a-z])(for|on) (?:mlk|martin luther king)(?: jr)?(?: day)?(?! ?[a-z]*(?: ?(?:school|elementary)))(?![a-z])"#,
                                      with: "$1$2 mlk day", options: .regularExpression)
    }

    /// The year a question names on its own: "christmas 2028", "january 4 next
    /// year". Not the two halves of a school year, "2026-27". An answer about
    /// another year than the one asked for is a wrong answer, however right it
    /// is about its own.
    func namedYear(_ norm: String, _ today: Date) -> Int? {
        if let g = Self.capture(norm, "(?<![0-9])(?<!20\\d{2}[-/])(?<!20\\d{2} [-/] )(20\\d{2})(?!\\s*[-/]\\s*(?:20)?\\d{2}(?![0-9]))(?![0-9])"),
           let y = Int(g[1] ?? "") { return y }
        let now = calendar.component(.year, from: today)
        if Self.matches(norm, "(?<![a-z])next year(?![a-z])") { return now + 1 }
        if Self.matches(norm, "(?<![a-z])last year(?![a-z])") { return now - 1 }
        return nil
    }

    /// The school year a question names, by the year it starts in:
    /// "2027-2028", "2027-28", "next school year".
    func namedSchoolYear(_ norm: String, _ today: Date) -> Int? {
        if let g = Self.capture(norm, #"(?:^|[^0-9])20(\d{2})\s*[-/]\s*(?:20)?(\d{2})(?![0-9])"#),
           let a = Int(g[1] ?? ""), let b = Int(g[2] ?? ""), b == (a + 1) % 100 { return 2000 + a }
        let now = schoolYear(of: today)
        if Self.matches(norm, "(?<![a-z])next school year(?![a-z])") { return now + 1 }
        if Self.matches(norm, "(?<![a-z])last school year(?![a-z])") { return now - 1 }
        return nil
    }

    func schoolYear(of d: Date) -> Int {
        calendar.component(.year, from: d) - (calendar.component(.month, from: d) >= 7 ? 0 : 1)
    }

    static func tokens(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Whole-word phrase containment, so "sun" does not match "sunday".
    static func containsPhrase(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty, holdsWords(haystack, needle) else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: needle)
            .replacingOccurrences(of: "\\ ", with: "\\s+")
        return matches(haystack, "(?<![a-z0-9])\(escaped)(?![a-z0-9])")
    }

    /// Whether every word of the phrase is in there at all. A plain look, done
    /// before the careful one: each question is held against every name of
    /// every school several times over, and nearly none of them are in it.
    private static func holdsWords(_ haystack: String, _ needle: String) -> Bool {
        let hay = haystack as NSString
        return needle.split(separator: " ").allSatisfy {
            hay.range(of: String($0), options: .literal).location != NSNotFound
        }
    }

    /// Patterns are worked out once and kept. A question asks a few hundred of
    /// them, the same ones every time, and working them out was most of the
    /// wait for an answer. NSCache may be used from any thread, and lets go
    /// of them when the phone needs the room.
    private static let patterns = NSCache<NSString, NSRegularExpression>()

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        let key = pattern as NSString
        if let kept = patterns.object(forKey: key) { return kept }
        guard let made = try? NSRegularExpression(pattern: pattern) else { return nil }
        patterns.setObject(made, forKey: key)
        return made
    }

    static func matches(_ s: String, _ pattern: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)) != nil
    }

    static func capture(_ s: String, _ pattern: String) -> [String?]? {
        guard let re = regex(pattern) else { return nil }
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
        // The district's own name is not a topic.
        known.formUnion(Self.tokens(pack.district.name.lowercased()))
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
        var year = namedYear(norm, today)
        let sy = year == nil ? namedSchoolYear(norm, today) : nil
        if let rule = moving[n] {
            let y = calendar.component(.year, from: today)
            // Easter and the rest fall in the same half of the year whatever
            // the year.
            if let sy { year = sy + (calendar.component(.month, from: movingHoliday(rule, y)) >= 7 ? 0 : 1) }
            dates = (year.map { [$0] } ?? [y - 1, y, y + 1]).map { movingHoliday(rule, $0) }
        } else {
            dates = pack.calendar.filter { e in
                guard Self.scheduleKinds.contains(e.kind) || e.kind == "check" else { return false }
                guard e.scope == "district" || (school.map { e.schoolIds.contains($0.id) } ?? false) else { return false }
                let title = e.title.lowercased()
                return listed[n]!.contains { title.contains($0) }
            }.compactMap { parsePackDate($0.date) }
                .filter { (year == nil || calendar.component(.year, from: $0) == year) && (sy == nil || schoolYear(of: $0) == sy) }
        }
        guard let d = likeliest(dates, today) else { return nil }
        return DateSlot(start: d, end: d, isRange: false, phrase: n, holiday: true)
    }

    /// The first or the last day of the break a question names, or of
    /// Thanksgiving.
    private func breakEdge(_ rest: String, before: Bool, today: Date, school: School?) -> Date? {
        if Self.matches(rest, "^(?:the )?thanksgiving(?! (?:break|recess|vacation|holiday))") { return holidayDate("thanksgiving day", today: today, school: school)?.start }
        // "The break": the next one.
        let next = Self.matches(rest, "^(?:the |our )?(?:break|recess|vacation)(?![a-z])"), now = iso(today)
        guard let syn = next ? ["break", "recess", "vacation"] : resolveBreak(rest).flatMap({ rules.breaks[$0] }) else { return nil }
        let own = pack.calendar.filter { e in
            if next, e.kind != "break" || (before || e.endDate.isEmpty ? e.date : e.endDate) < now { return false }
            return Self.offKinds.contains(e.kind) && (e.scope == "district" || (school.map { e.schoolIds.contains($0.id) } ?? false))
                && syn.contains { e.title.lowercased().contains($0) }
        }
        let days = own.compactMap { parsePackDate(before || $0.endDate.isEmpty ? $0.date : $0.endDate) }
        return next ? days.min() : likeliest(days, today)
    }

    /// The likeliest of them: a past one costs three times as much.
    private func likeliest(_ dates: [Date], _ today: Date) -> Date? {
        func score(_ d: Date) -> Double {
            // Whole days: the clocks changing in between is not part of a day.
            let delta = (d.timeIntervalSince(today) / 86400.0).rounded()
            return delta >= -3 ? abs(delta) : abs(delta) * 3
        }
        return dates.min(by: { score($0) < score($1) })
    }

    /// A day named inside a week or a month: "Friday of next week", "next week
    /// Friday", "Thursday or Friday next week", "the first Friday of March".
    /// The week was found and the day in it lost, so one day was answered with
    /// five, or a month. Mirrors dayWithin in web/engine.js.
    private func dayWithin(_ norm: String, today: Date, school: School?) -> DateSlot? {
        func alt(_ words: [String]) -> String {
            words.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        let names = alt(Array(rules.weekdays.keys)), months = alt(Array(rules.months.keys)), edge = "(?<![a-z0-9])"
        guard !names.isEmpty, !months.isEmpty else { return nil }
        func at(_ w: String?) -> Int { ((rules.weekdays[w ?? ""] ?? 0) + 6) % 7 }       // Monday is 0
        let monday = weekStart(today)
        func week(_ w: String?) -> Date {
            let w = w ?? ""
            if w.contains("after") { return day(monday, 14) }
            if w.hasPrefix("last") || w.hasPrefix("past") { return day(monday, -7) }
            if w.hasPrefix("this") { return day(monday, calendar.component(.weekday, from: today) == 1 ? 7 : 0) }
            return day(monday, 7)
        }
        let notThat = "(?! (?:\(names)|week|month|year|school|holiday|break|recess|vacation|day)(?![a-z]))"
        let aWeek = "(week after next\(notThat)|(?:next|this|last|past|coming|following) week)(?:'s)?"
        let join = #"\s*(-|to|through|thru|until|till|and|or|/)\s*"#
        func one(_ d: Date, _ g: [String?]) -> DateSlot { DateSlot(start: d, end: d, isRange: false, phrase: g[0] ?? "") }
        func days(_ s: Date, _ a: String?, _ j: String?, _ b: String?) -> DateSlot? {
            var x = at(a), y = at(b)
            if x > y, ["and", "or", "/"].contains(j ?? "") { swap(&x, &y) }
            guard x < y else { return nil }
            let from = day(s, x), to = day(s, y)
            return DateSlot(start: from, end: to, isRange: true, phrase: "\(dateShort(from)) to \(dateShort(to))")
        }

        if let g = Self.capture(norm, "\(edge)(\(names))\(join)(\(names)),? (?:(?:of|in|during|on) )?(?:the )?\(aWeek)(?![a-z])") {
            return days(week(g[4]), g[1], g[2], g[3])
        }
        if let g = Self.capture(norm, "\(edge)(?:the )?\(aWeek),? (?:on )?(\(names))\(join)(\(names))(?![a-z])") {
            return days(week(g[1]), g[2], g[3], g[4])
        }
        if let g = Self.capture(norm, "\(edge)(\(names)),? (?:(?:of|in|during|on) )?(?:the )?\(aWeek)(?![a-z])") {
            return one(day(week(g[2]), at(g[1])), g)
        }
        if let g = Self.capture(norm, "\(edge)(?:the )?\(aWeek),? (?:on )?(?:the )?(\(names))(?![a-z])") {
            return one(day(week(g[1]), at(g[2])), g)
        }
        if let g = Self.capture(norm, "\(edge)(\(names)) in \(Self.countRe) weeks?(?![a-z])") {
            return one(day(monday, 7 * (Self.countWords[g[2] ?? ""] ?? Int(g[2] ?? "") ?? 0) + at(g[1])), g)
        }

        // "Friday of the first week of March", "the Friday of the week of
        // April 5"
        func length(_ r: DateSlot) -> Int { calendar.dateComponents([.day], from: r.start, to: r.end).day ?? 0 }
        if let g = Self.capture(norm, "\(edge)(\(names)) (?:of|in|during) (?:the )?((?:(?:first|second|third|last) )?week (?:of|in|before|after) .+)$"),
           let r = resolveDate(g[2] ?? "", today: today, school: school), r.isRange, length(r) == 6 {
            return one(day(r.start, at(g[1])), g)
        }
        if let g = Self.capture(norm, "\(edge)(first|1st|second|2nd|third|3rd|fourth|4th|last) (\(names)) (?:of|in) (?=(.+)$)(?:next month|this month|last month|\(months))(?![a-z])"),
           let r = resolveDate(g[3] ?? "", today: today, school: school), r.isRange, calendar.component(.day, from: r.start) == 1, length(r) >= 27 {
            func ahead(_ from: Date, _ to: Int) -> Int { (to - (calendar.component(.weekday, from: from) - 1) + 7) % 7 }
            let w = rules.weekdays[g[2] ?? ""] ?? 0
            if g[1] == "last" { return one(day(r.end, -((7 - ahead(r.end, w)) % 7)), g) }
            let nth = ["first": 0, "1st": 0, "second": 1, "2nd": 1, "third": 2, "3rd": 2, "fourth": 3, "4th": 3][g[1] ?? ""] ?? 0
            return one(day(r.start, ahead(r.start, w) + 7 * nth), g)
        }
        if Self.matches(norm, "\(edge)(?:the )?week after next\(notThat)(?![a-z])") {
            let s = day(monday, 14)
            return DateSlot(start: s, end: day(s, 6), isRange: true, phrase: "week after next")
        }
        return nil
    }

    /// What to say about a date there is no such day as, or nil: "February
    /// 30", "2/30/2027". It was answered with the whole of February, or with
    /// today.
    func noSuchDate(_ norm: String, today: Date) -> String? {
        let named = namedYear(norm, today), sy = named == nil ? namedSchoolYear(norm, today) : nil
        let alt = rules.months.keys.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        guard !alt.isEmpty else { return nil }
        let not = #"(?![0-9/:]|\s*(?:am|pm|a\.m|p\.m|minutes?|mins?|hours?|days?|weeks?|students?|kids?|percent)(?![a-z]))"#
        let aYear = #"(?:\s*,?\s*(20\d{2})(?!\s*[-/]\s*(?:20)?\d{2}(?![0-9])))?"#
        let now = calendar.dateComponents([.year, .month], from: today)
        func bad(_ mo: Int, _ d: Int, _ said: Int?) -> String? {
            let y = said ?? named ?? sy.map { mo >= 7 ? $0 : $0 + 1 }
            guard d >= 1, resolveMonthDay(month: mo, day: d, year: y, today: today) == nil else { return nil }
            let yr = y ?? (now.year ?? 2000) + (mo < (now.month ?? 1) - 6 ? 1 : 0)
            guard let first = calendar.date(from: DateComponents(year: yr, month: mo, day: 1)),
                  let has = calendar.range(of: .day, in: .month, for: first)?.count else { return nil }
            let name = fmt("MMMM", first)
            return "There is no \(name) \(d)\(y.map { ", \($0)" } ?? ""). \(name)\(mo == 2 ? " \(yr)" : "") has \(has) days. Which day did you mean?"
        }
        func number(_ s: String?) -> Int? { s.flatMap { Int($0) } }
        // The end of "February 25 to 30" as well.
        if let g = Self.capture(norm, #"(?<![a-z])("# + alt + #")\.?\s+(\d{1,2})(?:st|nd|rd|th)?\s*(?:-|to|through|thru|until|till|and|or)\s*(?:("# + alt + #")\.?\s+)?(\d{1,2})(?:st|nd|rd|th)?"# + aYear + not),
           let m1 = rules.months[g[1] ?? ""], let d1 = number(g[2]), let d2 = number(g[4]) {
            if let t = bad(m1, d1, number(g[5])) { return t }
            if d2 <= 31, let t = bad(g[3].flatMap { rules.months[$0] } ?? m1, d2, number(g[5])) { return t }
        }
        if let g = Self.capture(norm, #"(?<![a-z])("# + alt + #")\.?\s+(\d{1,2})(?:st|nd|rd|th)?"# + aYear + not),
           let mo = rules.months[g[1] ?? ""], let d = number(g[2]) {
            // "March 45" is a slip. "The May 90 day review" is not a date.
            return d <= 31 || g[3] != nil || Self.matches(norm, "[0-9]$") ? bad(mo, d, number(g[3])) : nil
        }
        if let g = Self.capture(norm, #"(?<![0-9:./-])(\d{1,2})(?:st|nd|rd|th)?\s+(?:day\s+)?(?:of\s+)?("# + alt + #")\.?"# + aYear + "(?![0-9a-z])"),
           let d = number(g[1]), let mo = rules.months[g[2] ?? ""] {
            return d <= 31 ? bad(mo, d, number(g[3])) : nil
        }

        guard let g = Self.capture(norm, #"(?<![0-9/.:-])(\d{1,2})([/-])(\d{1,2})(?:\2(\d{4}|\d{2}))?(?![0-9/-])"#),
              let mo = number(g[1]), let d = number(g[3]) else { return nil }
        let y = number(g[4]).map { $0 < 100 ? $0 + 2000 : $0 }
        if (1...12).contains(mo), (1...31).contains(d) { return y != nil || g[2] == "/" ? bad(mo, d, y) : nil }
        guard let said = g[4] else { return nil }                // "24/7", "50/50"
        if (1...12).contains(d), mo >= 1, let turned = resolveMonthDay(month: d, day: mo, year: y, today: today) {
            return "I can't read \(mo)/\(d)/\(said) as a date. If you mean \(dateLong(turned)), ask with the month first: \(d)/\(mo)/\(said)."
        }
        return "I can't read \(mo)/\(d)/\(said) as a date. Put the month first, like 1/15/\(said)."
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
            // "Friday in two weeks" is a Friday.
            if g[3] == "week", let r = dayWithin(norm, today: today, school: school) { return r }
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
        if let g = Self.capture(norm, edge + "day (before|after) (.+)$"), !Self.matches(norm, #"(?:^|[^a-z])last (?:\w+ )?day before(?![a-z])"#) {
            let step = g[1] == "before" ? -1 : 1
            // "Christmas break" is not Christmas.
            let named = Self.matches(g[2] ?? "", "(?:^|[^a-z])(?:break|recess|vacation)(?![a-z])") ? nil : from(g[2])
            if let named { return one(day(named, step), g, holiday) }
            if let edge = breakEdge(g[2] ?? "", before: step < 0, today: today, school: school) {
                // The day before spring break is the Friday, though it starts
                // on Monday.
                var d = day(edge, step)
                while [1, 7].contains(calendar.component(.weekday, from: d)) { d = day(d, step) }
                return one(d, g, true)
            }
            if let r = from(g[2]) { return one(day(r, step), g, holiday) }
        }
        if let r = dayWithin(norm, today: today, school: school) { return r }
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

    /// "The next one": not "next week", and not "the next day off after
    /// Christmas".
    static func wantsNext(_ norm: String) -> Bool {
        let t = norm.replacingOccurrences(of: "(^|[^a-z])next (school )?(year|month|week|(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|satur|sun)(?:day)?)(?![a-z])", with: "$1", options: .regularExpression)
        return matches(t, #"\b(next|upcoming|coming)\b"#) && !matches(t, #"\b(?:next|upcoming|coming)\b.*\b(after|before|until|since)\b"#)
    }
    static let looksBack = #"\b(was|were|did|had|previous|ago|last(?! (?:full |school )*day))\b"#

    /// The day a question names. "When is the next Veterans Day", on December
    /// 30, was answered with the one in November.
    func resolveDate(_ norm: String, today: Date, school: School? = nil) -> DateSlot? {
        guard let r = resolveDay(norm, today: today, school: school) else { return nil }
        guard gone(r, norm, today) else { return r }
        let y = calendar.component(.year, from: r.start)
        for ahead in y...(y + 2) {
            if var n = resolveDay("\(norm) \(ahead)", today: today, school: school), n.end >= today {
                n.phrase = r.phrase
                return n
            }
        }
        return nil
    }

    /// Whether that day has been, for a question about the next one.
    private func gone(_ r: DateSlot, _ norm: String, _ today: Date) -> Bool {
        guard r.end < today, namedYear(norm, today) == nil, namedSchoolYear(norm, today) == nil, !Self.matches(norm, Self.looksBack) else { return false }
        return Self.wantsNext(norm) || (r.holiday && !Self.matches(r.phrase, "^day (?:before|after) ")
            && Self.matches(norm, #"^(?:(?:so|and|hi|hey) )*when(?:'s|s)?\b(?!.*\b(?:out|dismiss\w*|close|start|open)\b)"#))
    }

    private func resolveDay(_ norm: String, today: Date, school: School? = nil) -> DateSlot? {
        let named = namedYear(norm, today), sy = named == nil ? namedSchoolYear(norm, today) : nil
        // The year a month falls in, when the question names one.
        func yearOf(_ mo: Int) -> Int? { named ?? sy.map { mo >= 7 ? $0 : $0 + 1 } }

        // "How many days off in three weeks" counts; it does not name a day.
        if !Self.asksForCount(norm), let rel = relativeDate(norm, today: today, school: school) { return rel }

        // "The last week of March" is not last week.
        let monthAlt = rules.months.keys.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        if let g = Self.capture(norm, "(?:^|[^a-z])(first|second|third|last) week (?:of|in) (\(monthAlt))(?![a-z])"),
           let which = g[1], let name = g[2], let mo = rules.months[name] {
            let now = calendar.dateComponents([.year, .month], from: today)
            let y = yearOf(mo) ?? (now.year ?? 2000) + (mo < (now.month ?? 1) - 6 ? 1 : 0)
            if let s = calendar.date(from: DateComponents(year: y, month: mo, day: 1)) {
                let wd = calendar.component(.weekday, from: s)
                let start = which == "last"
                    ? weekStart(day(calendar.date(byAdding: .month, value: 1, to: s) ?? s, -1))
                    : day(weekStart(day(s, wd == 7 ? 2 : wd == 1 ? 1 : 0)), ["first": 0, "second": 7, "third": 14][which] ?? 0)
                return DateSlot(start: start, end: day(start, 6), isRange: true, phrase: "the \(which) week of \(name)")
            }
        }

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
            // Asked on a Sunday, it is the week that starts tomorrow.
            let s = day(weekStart(today), calendar.component(.weekday, from: today) == 1 ? 7 : 0)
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

        // "Tomorrow and Friday": all of it. A time of day is asked of one day.
        let dayNames = rules.weekdays.keys.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        if !dayNames.isEmpty, !Self.matches(norm, #"\btime\b|^when\b"#),
           let g = Self.capture(norm, "(?:^|[^a-z])(today|tomorrow)\\s*(?:and|or|through|thru|to|until)\\s*(tomorrow|\(dayNames))(?![a-z])"),
           let first = g[1], let second = g[2], first != second {
            let a = day(today, first == "tomorrow" ? 1 : 0)
            let z = second == "tomorrow" ? day(today, 1) : nextWeekday(from: a, weekday: rules.weekdays[second] ?? 0, strictlyAfter: true)
            return DateSlot(start: a, end: z, isRange: true, phrase: "\(dateShort(a)) to \(dateShort(z))")
        }

        // 2. relative day words, longest first so "day after tomorrow" wins
        for key in rules.dateWords.keys.sorted(by: { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }) {
            if Self.containsPhrase(norm, key) {
                let d = calendar.date(byAdding: .day, value: rules.dateWords[key]!.offsetDays, to: today)!
                return DateSlot(start: d, end: d, isRange: false, phrase: key)
            }
        }

        // 3. month + day, either order
        let monthNames = rules.months.keys.sorted { $0.count != $1.count ? $0.count > $1.count : rules.months[$0]! < rules.months[$1]! }
        let alt = monthNames.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")

        // "Jan 15-18", "January 15 to January 19", "march 22 and 26": all of
        // it.
        if let g = Self.capture(norm, "(?:^|[^a-z])(\(alt))\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\s*(?:-|to|through|thru|until|till|and|or)\\s*(?:(\(alt))\\.?\\s+)?(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?(?![0-9/:]|\\s*(?:am|pm|hours?|minutes?|days?|weeks?)(?![a-z]))"),
           let m1 = rules.months[g[1] ?? ""], let d1 = Int(g[2] ?? ""), let d2 = Int(g[4] ?? "") {
            let m2 = g[3].flatMap { rules.months[$0] } ?? m1, over = m2 < m1 ? 1 : 0
            let y1 = g[5].flatMap { Int($0) }.map { $0 - over } ?? yearOf(m1)
            if let a = resolveMonthDay(month: m1, day: d1, year: y1, today: today),
               let z = resolveMonthDay(month: m2, day: d2, year: calendar.component(.year, from: a) + over, today: today),
               z > a, (calendar.dateComponents([.day], from: a, to: z).day ?? 99) <= 45 {
                return DateSlot(start: a, end: z, isRange: true, phrase: "\(dateShort(a)) to \(dateShort(z))")
            }
        }

        if let g = Self.capture(norm, "(?<![a-z])(\(alt))\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4})(?!\\s*[-/]\\s*(?:20)?\\d{2}(?![0-9])))?(?![0-9])"),
           let mName = g[1], let dStr = g[2], let mo = rules.months[mName], let day = Int(dStr) {
            if let d = resolveMonthDay(month: mo, day: day, year: (g.count > 3 ? Int(g[3] ?? "") : nil) ?? yearOf(mo), today: today) {
                return DateSlot(start: d, end: d, isRange: false, phrase: "\(mName) \(dStr)")
            }
        }
        if let g = Self.capture(norm, "(?<![0-9])(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:of\\s+)?(\(alt))\\.?(?:\\s*,?\\s*(\\d{4})(?!\\s*[-/]\\s*(?:20)?\\d{2}(?![0-9])))?(?![0-9])"),
           let dStr = g[1], let mName = g[2], let mo = rules.months[mName], let day = Int(dStr) {
            if let d = resolveMonthDay(month: mo, day: day, year: (g.count > 3 ? Int(g[3] ?? "") : nil) ?? yearOf(mo), today: today) {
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
            if let y = yearOf(mo) { year = y } else if mo < comps.month! - 6 { year += 1 }
            comps = DateComponents(year: year, month: mo, day: 1)
            guard let s = calendar.date(from: comps) else { continue }
            let e = calendar.date(byAdding: .day, value: -1, to: calendar.date(byAdding: .month, value: 1, to: s)!)!
            return DateSlot(start: s, end: e, isRange: true, phrase: yearOf(mo) == nil ? n : "\(n) \(year)")
        }

        // 5. numeric M/D, M/D/YY
        if let g = Self.capture(norm, "(?<![0-9])(\\d{1,2})[/\\-](\\d{1,2})(?:[/\\-](\\d{2,4}))?(?![0-9])"),
           let mStr = g[1], let dStr = g[2], let mo = Int(mStr), let day = Int(dStr) {
            var year = yearOf(mo)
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
        for n in (rules.holidays ?? [:]).keys.sorted(by: { $0.count != $1.count ? $0.count > $1.count : $0 < $1 })
        where Self.containsPhrase(norm, n) {
            guard let md = rules.holidays?[n], md.count >= 2 else { continue }
            if let d = resolveMonthDay(month: md[0], day: md[1], year: yearOf(md[0]), today: today) {
                return DateSlot(start: d, end: d, isRange: false, phrase: n, holiday: true)
            }
        }
        if let moved = holidayDate(norm, today: today, school: school) { return moved }

        // 6. weekday names. "next friday" = first Friday strictly after today;
        //    bare / "this" friday = first Friday from today onward.
        let wdNames = rules.weekdays.keys.sorted {
            $0.count != $1.count ? $0.count > $1.count : rules.weekdays[$0]! < rules.weekdays[$1]!
        }
        let anyDay = wdNames.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        // "Monday the 18th" is the 18th. The Monday that is nearest may not be.
        if let g = Self.capture(norm, "(?:^|[^a-z])(\(anyDay))\\s*,?\\s+(?:the\\s+)?(\\d{1,2})(?:st|nd|rd|th)(?![a-z0-9])"),
           let name = g[1], let dom = Int(g[2] ?? ""), let d = nextDayOfMonth(dom, today, weekday: rules.weekdays[name]) {
            return DateSlot(start: d, end: d, isRange: false, phrase: "\(name) the \(dom)")
        }
        // "Friday and Monday", "Monday through Thursday": all of it.
        if let g = Self.capture(norm, "(?:^|[^a-z])(?:(next|last|past)\\s+)?(\(anyDay))\\s*(?:-|to|through|thru|until|till|and|or|/)\\s*(\(anyDay))(?![a-z])"),
           g[1] != "last", g[1] != "past", let w1 = rules.weekdays[g[2] ?? ""], let w2 = rules.weekdays[g[3] ?? ""], w1 != w2 {
            let a = nextWeekday(from: today, weekday: w1, strictlyAfter: g[1] == "next")
            let z = nextWeekday(from: a, weekday: w2, strictlyAfter: true)
            return DateSlot(start: a, end: z, isRange: true, phrase: "\(dateShort(a)) to \(dateShort(z))")
        }
        for n in wdNames where Self.containsPhrase(norm, n) {
            let target = rules.weekdays[n]!     // Sunday = 0, matching .weekday - 1
            let isNext = Self.matches(norm, "(?<![a-z])(?:next|coming)\\s+\(NSRegularExpression.escapedPattern(for: n))")
            if Self.matches(norm, "(?<![a-z])(last|past)\\s+\(NSRegularExpression.escapedPattern(for: n))") {
                let gap = (calendar.component(.weekday, from: today) - 1 - target + 7) % 7
                let p = day(today, -(gap == 0 ? 7 : gap))
                return DateSlot(start: p, end: p, isRange: false, phrase: "last \(n)")
            }
            // "Was school closed on Monday" is about the one that has been.
            if !isNext, Self.matches(norm, #"^(?:(?:so|and|but|why|how come)\s+)*(?:was|were|did|had)(?:n't)?\b"#) {
                let p = day(today, -((calendar.component(.weekday, from: today) - 1 - target + 7) % 7))
                return DateSlot(start: p, end: p, isRange: false, phrase: n)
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
            guard let d = calendar.date(from: DateComponents(year: y, month: month, day: day)),
                  calendar.component(.month, from: d) == month else { return nil }   // February 30
            return d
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

    /// "The 18th": the next one, or the next that is the weekday they said.
    func nextDayOfMonth(_ dom: Int, _ today: Date, weekday: Int? = nil) -> Date? {
        guard dom >= 1, let month = calendar.date(from: calendar.dateComponents([.year, .month], from: today)) else { return nil }
        var first: Date?
        for i in 0..<4 {
            guard let s = calendar.date(byAdding: .month, value: i, to: month) else { continue }
            let d = day(s, dom - 1)
            if calendar.component(.month, from: d) != calendar.component(.month, from: s) || d < today { continue }
            if weekday == nil || calendar.component(.weekday, from: d) - 1 == weekday { return d }
            first = first ?? d
        }
        return first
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

    func resolveSchool(_ said: String) -> School? { matchSchool(said).school }

    /// The school a question names, and the words that named it.
    func matchSchool(_ said: String) -> (school: School?, by: String) {
        let norm = said.replacingOccurrences(of: "(^|[^a-z])(for|on) mlk day(?![a-z])", with: "$1$2 the holiday", options: .regularExpression)
        var best: School? = nil
        var by = ""
        for s in pack.schools {
            for term in s.matchTerms where term.count > by.count {
                if Self.containsPhrase(norm, term) { best = s; by = term }
            }
        }
        return (best, by)
    }

    /// Like containsPhrase, but lets the last word be plural. "How many late
    /// starts this year" was finding no schedule kind at all, because the
    /// list holds "late start" and the whole-word match stopped at the "s".
    /// Listing every plural by hand is the treadmill; allowing one is not.
    static func containsPhrasePlural(_ hay: String, _ needle: String) -> Bool {
        guard !needle.isEmpty, holdsWords(hay, needle) else { return false }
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

    /// yyyy-MM-dd, in the district's own time zone. Which day it is depends on
    /// where it is asked: at ten at night in California it is already tomorrow
    /// in New York.
    static func iso(_ d: Date, in zone: TimeZone) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    func iso(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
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
        let key = iso(calendar.startOfDay(for: date))
        return pack.calendar.filter { e in
            guard e.date <= key, (e.endDate.isEmpty ? e.date : e.endDate) >= key else { return false }
            if e.scope == "district" { return true }
            guard let sid = school?.id else { return false }
            return e.schoolIds.contains(sid)
        }
    }

    /// Whether an entry counts for this school, or for the district when none
    /// is named.
    private func speaks(_ e: CalendarEntry, for school: School?) -> Bool {
        if e.scope == "district" { return true }
        // Published school by school: with no school named, every one of them.
        guard let school else { return !districtSchedule }
        return e.schoolIds.contains(school.id)
    }

    /// The last day the calendar can speak for. An event counts up to the day
    /// it starts: "online registration" listed until 2099 says nothing about
    /// 2099.
    func schoolYearEnd(_ school: School? = nil) -> String {
        let who = districtSchedule ? nil : school, key = who?.id ?? ""
        if let e = found.ends[key] { return e }
        let end = pack.calendar.filter { $0.unlisted != true && speaks($0, for: who) }
            .map { Self.scheduleKinds.contains($0.kind) && !$0.endDate.isEmpty ? $0.endDate : $0.date }.max() ?? ""
        found.ends[key] = end
        return end
    }

    /// The first day this calendar can speak for. A district read live has
    /// nothing from before the day it was read, and "yes, open" about a
    /// holiday last month is as wrong as one about next month.
    func calendarStart(_ school: School? = nil) -> String {
        let who = districtSchedule ? nil : school, key = who?.id ?? ""
        if let s = found.starts[key] { return s }
        var start = pack.calendar.filter { $0.unlisted != true && speaks($0, for: who) }.map(\.date).min() ?? ""
        if !start.isEmpty, let made = pack.generatedDate { start = min(start, iso(made)) }
        // What a feed read for the first time could not know: see DistrictBuilder.
        if let since = pack.since { start = max(start, since) }
        found.starts[key] = start
        return start
    }

    private static let few = #"(?:seniors?|juniors?|freshm[ae]n|sophomores?|grades?\s+(?:pre-?k|k|\d+)(?!\s*(?:-|\u2013|to|through)\s*\d)|\d+(?:st|nd|rd|th)|kindergarten\w*|pre-?k\w*|preschool\w*|new\s+students?|elementary|middle|high)"#
    /// "Last Day of School for Seniors" is not the last day of school. "Last
    /// Day of School - 8th Grade Graduation" is, and so is "First Day of School
    /// for Grades 1-12".
    private static let fewLast = #"\b"# + few + #"\b.*\blast\b|\b(?:for|only)\b.*\b"# + few + #"\b|\b"# + few + #"\s+only\b"#
    private static let notTheYear = #"\b(before|after|until|camp|program|summer (school|session|program|classes)|esy|extended|adult|evening|night|dance|music|religious|driver\w*|ged|esl)\b|\b(school|classes) (lunch(es)?|pictures?|photos?|library|store|spirit|supplies)\b"#

    /// An entry that is one end of the school year: "first" or "last", with
    /// "-some" when it is only for some of the students, or "". By its title:
    /// "Last Day of School - Early Dismissal" is an early dismissal by kind,
    /// and still the last day. And only at the time of year for it.
    static func yearEdge(_ e: CalendarEntry) -> String {
        let m = Int(e.date.dropFirst(5).prefix(2)) ?? 0
        guard (4...10).contains(m) else { return "" }
        let t = e.title.lowercased()
        if matches(t, notTheYear) { return "" }
        if m >= 7, e.kind == "first_day"
            || matches(t, #"\bfirst\s+(student\s+)?day\s+(of\s+(the\s+)?(school|classes)|for\s+(all\s+)?students)\b|^\W*schools?\s+opens?\W*$"#) {
            return matches(t, #"\b"# + few + #"\b"#) ? "first-some" : "first"
        }
        if m <= 7, e.kind == "last_day"
            || matches(t, #"\blast\s+(student\s+)?day\s+(of\s+(the\s+)?(school|classes)|for\s+(all\s+)?students)\b|\bsummer\s+(break|vacation|recess)\b"#) {
            return matches(t, fewLast) ? "last-some" : "last"
        }
        return ""
    }

    /// Why a weekday falls outside the school year, or "". A board meeting in
    /// July does not make July a month with school in it, and one in late June
    /// does not say that school is still in.
    private func outOfSeason(_ date: Date, _ school: School?) -> String {
        let month = calendar.component(.month, from: date), key = iso(date), y = schoolYear(of: date)
        let id = "\(y)|\(school?.id ?? "")", to = "\(y + 1)-06-30"
        if found.seasons[id] == nil {
            var s = Season(sure: "\(y + 1)-05-25")
            for e in pack.calendar where e.date >= "\(y)-07-01" && e.date <= to && speaks(e, for: school) {
                let end = e.endDate.isEmpty ? e.date : e.endDate
                if Self.scheduleKinds.contains(e.kind), end > s.sure, end <= to { s.sure = end }
                // A half day is a day with school. Labor Day says nothing.
                if ["early_dismissal", "single_session", "delayed_opening"].contains(e.kind), s.begun.isEmpty || e.date < s.begun { s.begun = e.date }
                let edge = Self.yearEdge(e)
                if edge == "first", s.first.isEmpty || e.date < s.first { s.first = e.date }
                if edge.hasPrefix("first"), s.some.isEmpty || e.date < s.some { s.some = e.date }
                if edge == "last", end > s.last { s.last = Self.matches(e.title.lowercased(), #"\bsummer\b"#) ? e.date : end }
            }
            found.seasons[id] = s
        }
        let s = found.seasons[id]!
        if !s.last.isEmpty, key > s.last { return "after the last day of school" }
        if !s.some.isEmpty, key < s.some { return "before the first day of school" }
        if !s.first.isEmpty, key < s.first { return "before the first day of school for everybody" }
        if s.some.isEmpty, month == 9, key <= "\(y)-09-10", s.begun.isEmpty || key < s.begun {
            return "early in September, and the calendar lists no first day of school"
        }
        if s.some.isEmpty, month == 7 || month == 8 { return "in the summer, and the calendar lists no first day of school yet" }
        if s.last.isEmpty, key > s.sure { return "late in the school year, and the calendar lists no last day of school" }
        return ""
    }

    /// Most of the other schools closed, on a day that neither the district
    /// nor this one says anything about. A closing for the whole district
    /// looks like that, and so does one that has nothing to do with this
    /// school, so it is neither "closed" nor "open". One or two out of many
    /// is theirs alone, and nil.
    private func closedElsewhere(_ date: Date, _ school: School?) -> DayInfo? {
        let key = iso(date)
        let those = pack.calendar.filter {
            Self.offKinds.contains($0.kind) && $0.scope != "district"
                && $0.date <= key && ($0.endDate.isEmpty ? $0.date : $0.endDate) >= key
        }
        guard let entry = those.first else { return nil }
        let off = Set(those.flatMap(\.schoolIds)).subtracting([school?.id ?? ""])
        let names = pack.schools.filter { off.contains($0.id) }.map(\.shortName)
        // Where the district lists days off itself, its silence counts for
        // something, and it takes most of its schools to outweigh it.
        let known = pack.schools.filter { (districtSchedule || schoolsWithSchedule.contains($0.id)) && $0.id != school?.id }.count
        guard !names.isEmpty, names.count * 2 >= known,
              names.count >= 2 || (known <= 1 && !districtSchedule) else { return nil }
        // No school named, and every one of them is closed.
        if school == nil, names.count == pack.schools.count {
            return DayInfo(kind: .closed, reason: entry.title, entry: entry)
        }
        return DayInfo(kind: .check, reason: entry.title, entry: entry, elsewhere: Self.list(names))
    }

    static func list(_ names: [String]) -> String {
        if names.count > 3 { return "\(names[0]), \(names[1]) and \(names.count - 2) other schools" }
        return names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names.last! : names.first ?? ""
    }

    struct DayInfo {
        var kind: DayKind
        var reason: String
        var entry: CalendarEntry?
        var alert: ClosingAlert? = nil
        /// The schools that are closed, when this one's calendar is silent.
        var elsewhere = ""
        /// The other of a delayed opening and an early dismissal, on a day that
        /// has both.
        var also: DayKind? = nil
        /// There is school, and something on the calendar about the time.
        var inSession: Bool { kind == .check && alert == nil && entry?.say != nil }
        /// What the calendar page and the home screen call a day. Kept here so
        /// that it can be tested beside the answers.
        var label: String {
            switch kind {
            case .closed:         return "No school"
            case .earlyDismissal: return "Early dismissal"
            case .delayedOpening: return "Delayed opening"
            case .check:          return inSession ? "School is open, check the time" : "May be off"
            case .weekend:        return "Weekend"
            case .unknown:        return "I can't tell whether there is school"
            default:              return "Normal full day"
            }
        }
        /// 'North and West list "Training Day" as a day off.' For a screen.
        var elsewhereLine: String {
            elsewhere + (elsewhere.contains(" and ") ? " list" : " lists") + " \u{201c}\(reason)\u{201d} as a day off."
        }
    }

    /// The live alert that decides `date`, if there is one: highest rank
    /// first, then the most recently posted.
    ///
    /// A district alert applies to everyone; a school's own alert applies only
    /// to that school, so a water main break at Lincoln never answers "is
    /// there school tomorrow" for a Woodbrook parent.
    func alert(on date: Date, school: School?) -> ClosingAlert? {
        let key = iso(calendar.startOfDay(for: date))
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
        // "probably" is not enough to send a child out of the door. Nor is a
        // delay at seven in the evening, with "we are now closed" at five the
        // next morning.
        if let best, best.kind != "open", best.kind != "check" {
            let feed = best.schoolId ?? "", own = sid ?? ""
            let later = mine.filter { a in
                guard posted(a) > posted(best), (a.schoolId ?? "") == feed || (a.schoolId ?? "") == own else { return false }
                return best.kind == "closed"
                    ? a.kind == "delayed_opening" || a.kind == "early_dismissal" || (a.kind == "check" && a.undo == true)
                    : a.kind == "check" && (a.about ?? "").isEmpty
            }.max { posted($0) < posted($1) }
            if var later { later.kind = "check"; return later }
        }
        return best
    }

    private static let everySchool = #"\ball (?:of )?(?:(?:our|the|edison|district|township|public) )*(?:schools|students)\b|\bdistrict-?\s?wide\b"#

    func dayInfo(_ date: Date, school: School?) -> DayInfo {
        let wd = calendar.component(.weekday, from: date)   // 1 = Sunday
        if wd == 1 || wd == 7 { return DayInfo(kind: .weekend, reason: "", entry: nil) }

        // A live alert outranks the published calendar: a snow closing is
        // exactly the case where the calendar says "normal full day" and is
        // wrong.
        if let a = alert(on: date, school: school) {
            var reason = a.text
            if reason.count > 160 { reason = String(reason.prefix(157)) + "..." }
            var info = DayInfo(kind: DayKind(rawValue: a.kind) ?? .check, reason: reason, entry: nil, alert: a)
            if a.kind == "closed" { return info }
            let published = calendarInfo(date, school: school)
            let off = published.kind == .closed && published.entry != nil
            // "March 4 is a Single Session Day", on the district's feed, and
            // the calendar has it for the elementary schools only.
            if a.kind == "early_dismissal", (a.schoolId ?? "").isEmpty, published.kind == .regular,
               !Self.matches((a.full ?? a.text).lowercased(), Self.everySchool), case let key = iso(date),
               pack.calendar.contains(where: { $0.scope != "district" && ($0.kind == "early_dismissal" || $0.kind == "single_session")
                   && $0.date <= key && ($0.endDate.isEmpty ? $0.date : $0.endDate) >= key }) {
                info.kind = .check
                return info
            }
            // "Schools will reopen on Thursday", and Thursday is a half day.
            if a.kind == "open", a.again == true, published.kind == .earlyDismissal || published.kind == .delayedOpening { return published }
            if a.kind == "check" {
                // "Offices will be closed Monday", on a holiday: still a day
                // off. And "elementary schools dismiss early on Thursday" is
                // no news on a day the calendar already has that way, school
                // by school.
                if off, a.undo != true { return published }
                if let about = a.about, !about.isEmpty {
                    let key = iso(date)
                    let same: Set<String> = about == "early_dismissal" ? ["early_dismissal", "single_session"]
                        : about == "closed" ? Self.offKinds : [about]
                    if pack.calendar.contains(where: {
                        same.contains($0.kind) && $0.date <= key && ($0.endDate.isEmpty ? $0.date : $0.endDate) >= key
                    }) { return published }
                }
                return info
            }
            // "Schools will be open Monday" on a Monday the calendar has off,
            // or a delay on one: a make-up day, or a post about something
            // else. Not the app's to settle.
            if a.kind == "open" ? published.kind != .regular && published.kind != .unknown && published.elsewhere.isEmpty : off {
                info.kind = .check
            } else if a.kind == "open" {
                info.kind = .regular
                info.reason = ""
            } else {
                // A two-hour delay in the morning, "now dismissing early at 1"
                // by noon. Or a delay on a day that was a half day already.
                let pair: DayKind = info.kind == .delayedOpening ? .earlyDismissal : .delayedOpening
                let key = iso(date)
                if let two = (pack.alerts ?? []).filter({
                    $0.kind == pair.rawValue && $0.date == key && (($0.schoolId ?? "").isEmpty || $0.schoolId == school?.id)
                }).max(by: { ($0.postedDate ?? .distantPast) < ($1.postedDate ?? .distantPast) }) {
                    info.also = pair
                    info.reason = "\(Self.terminated(reason)) Also: \(two.text)"
                } else if published.kind == pair {
                    info.also = pair
                    info.reason = "\(Self.terminated(reason)) The calendar also lists \"\(published.reason)\" that day"
                }
            }
            return info
        }
        let published = calendarInfo(date, school: school)
        if [.regular, .earlyDismissal, .delayedOpening].contains(published.kind), let back = notBackYet(date, school: school) {
            return DayInfo(kind: .check, reason: back.text, entry: nil, alert: back)
        }
        return published
    }

    /// "Schools will reopen on Thursday", posted on the Tuesday they were
    /// closed. Nobody has said that Wednesday is off, and it is not a day to
    /// call open: it lies between a day off and the day they are back.
    private func notBackYet(_ date: Date, school: School?) -> ClosingAlert? {
        let key = iso(date)
        guard let limit = calendar.date(byAdding: .day, value: 7, to: date).map(iso) else { return nil }
        func weekend(_ d: Date) -> Bool { [1, 7].contains(calendar.component(.weekday, from: d)) }
        func before(_ d: Date) -> Date { calendar.date(byAdding: .day, value: -1, to: d) ?? d }
        return (pack.alerts ?? []).first { a in
            guard a.kind == "open", a.again == true, a.date > key, a.date <= limit,
                  (a.schoolId ?? "").isEmpty || a.schoolId == school?.id, let posted = a.postedDate else { return false }
            // The last school day before the post went up, or the day it did.
            var from = calendar.startOfDay(for: posted)
            while weekend(from) { from = before(from) }
            let first = iso(from)
            var d = before(date)
            while iso(d) >= first {
                if !weekend(d) {
                    let al = alert(on: d, school: school)
                    if (al?.kind ?? calendarInfo(d, school: school).kind.rawValue) == "closed" { return true }
                }
                d = before(d)
            }
            return false
        }
    }

    /// What the published calendar alone says about a weekday.
    func calendarInfo(_ date: Date, school: School?) -> DayInfo {
        let es = entries(on: date, school: school)
        func opens(_ x: CalendarEntry) -> Bool {
            let t = x.rawTitle.isEmpty ? x.title : x.rawTitle
            return openDay?.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil
        }

        // A closure beats a shortened day: if both are listed there is no school.
        if let i = es.firstIndex(where: { $0.kind == "closed" || $0.kind == "break" }) ?? es.firstIndex(where: { $0.kind == "no_school_students" }) {
            // "Spring Break", and on its first day "Snow Make-Up Day - School
            // in Session". Or "Early Dismissal" on the day that "Winter Break"
            // begins.
            let e = es[i]
            let other = es.indices.first { $0 != i && opens(es[$0]) }.map { es[$0] }
                ?? (e.kind == "break" && e.date == iso(date) ? es.first { ($0.kind == "early_dismissal" || $0.kind == "single_session") && $0.scope == e.scope } : nil)
            if let other { return DayInfo(kind: .check, reason: "\(e.title). Also listed: \(other.title)", entry: e) }
            return DayInfo(kind: .closed, reason: e.title, entry: e)
        }
        if let e = es.first(where: { $0.kind == "early_dismissal" || $0.kind == "single_session" }) {
            return DayInfo(kind: .earlyDismissal, reason: e.title, entry: e)
        }
        if let e = es.first(where: { $0.kind == "delayed_opening" }) {
            return DayInfo(kind: .delayedOpening, reason: e.title, entry: e)
        }
        // "Snow Make-Up Day - School in Session" may be a day off or not. Where
        // that is all there is, it says that there is school.
        if let e = es.first(where: { $0.kind == "check" }), openDay == nil || es.contains(where: { $0.kind == "check" && !opens($0) }) {
            return DayInfo(kind: .check, reason: e.title, entry: e)
        }

        // Nothing is listed. That means a normal day only where somebody lists
        // the days that are not.
        func unknown(_ why: String) -> DayInfo { DayInfo(kind: .unknown, reason: why, entry: nil) }
        guard publishesSchoolSchedule else { return unknown("no school-day calendar is published") }
        if let others = closedElsewhere(date, school) { return others }
        if !districtSchedule {
            if let school, !schoolsWithSchedule.contains(school.id) {
                return unknown("this school's calendar lists no days off")
            }
            if school == nil, pack.schools.contains(where: { !schoolsWithSchedule.contains($0.id) }) {
                return unknown("each school publishes its own days off, so choose your school in Settings")
            }
        }
        if let school, pack.unread?.contains(school.id) == true {
            return unknown("this school's own calendar could not be read")
        }

        // Past the published year (summer), say so rather than claim "open".
        let key = iso(date), end = schoolYearEnd(school)
        if !end.isEmpty, key > end { return unknown("after the published school year") }
        if key < calendarStart(school) { return unknown("before my calendar starts") }
        let season = outOfSeason(date, school)
        return season.isEmpty ? DayInfo(kind: .regular, reason: "", entry: nil) : unknown(season)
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
            case .check where info.inSession: return (d, info, off)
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
            .filter { [.closed, .earlyDismissal, .delayedOpening, .check].contains($0.1.kind) }
        guard !odd.isEmpty else { return none }
        if let level = ctx.level {
            let mine = pack.schools.filter { $0.level == level }
            let hit = odd.filter { $0.0.level == level }
            guard let first = hit.first else { return none }
            if hit.count == mine.count, hit.allSatisfy({ $0.1.kind == first.1.kind }) { return SomeSchools(info: first.1) }
        }
        var lines: [String] = []
        for (kind, word) in [(DayKind.closed, "Closed"), (.delayedOpening, "Delayed opening"), (.earlyDismissal, "Early dismissal"),
                             (.check, "Check with the district")] {
            let days = odd.filter { $0.1.kind == kind }, those = days.map { $0.0 }
            if those.isEmpty { continue }
            let word = kind == .check && days.allSatisfy({ $0.1.inSession }) ? "There is school, but check the time" : word
            var names: [String] = [], seen: Set<String> = []
            for s in those where seen.insert(s.level).inserted {
                let here = those.filter { $0.level == s.level }
                if here.count == pack.schools.filter({ $0.level == s.level }).count { names.append(levelLabel(s.level)) }
                else { names += here.map(\.shortName) }
            }
            lines.append(names.joined().isEmpty ? "\(word) at one of them." : "\(word): \(names.joined(separator: ", ")).")
        }
        let joined = lines.joined(separator: " ")
        return SomeSchools(note: "\nNot every school is the same that day. " + joined, lines: joined)
    }

    /// "Is school closed tomorrow?" is the same question the other way up, and
    /// "Yes - schools are open" is read as a yes by somebody in a hurry.
    private static func asksIfClosed(_ n: String) -> Bool {
        if matches(n, #"\boff\b(?!\s*(?:campus|limits|the|my|his|her|their)\b)"#),
           !matches(n, #"\b(?:drop\w*|pay|show|turn\w*|cut|call|sign|take|kick) off\b|\bopen\b|\b(?:there|have|be) (?:any )?school\b"#) { return true }
        return matches(n, #"\b(closed|closing|close|cancel\w*|closings?|closures?|called off|out (today|tomorrow|this|next|on|for|mon|tue|wed|thu|fri)|(school|schools|classes|kids|students) (be )?out|snow day|day off|(mon|tues|wednes|thurs|fri)day off|school off|have off|off (today|tomorrow|from|on|for)|a holiday|no school)\b"#) &&
            (matches(n, #"\bno school\b"#) || !matches(n, #"\bopen\b|\b(there|have|be) school\b"#))
    }

    /// "Emergency Closing Make-Up Day, Schools Closed Unless Needed"
    static func isMakeUpDay(_ reason: String) -> Bool { matches(reason.lowercased(), "\\bmake[- ]?up\\b") }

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

    private static let delayLength = try! NSRegularExpression(pattern:
        #"\b(\d{1,3}(?:\.\d)?|one|two|three|four|fifteen|thirty|forty|sixty|ninety|half(?:[\s-]+an)?|an?)([\s-]+and[\s-]+a[\s-]+half)?[\s-]*(?:\(\d{1,3}\)[\s-]*)?(hours?|hrs?|minutes?|mins?)\b\.?(\s+and\s+a\s+half)?(?:,?\s+(?:and\s+)?(\d{1,2}|fifteen|thirty|forty)[\s-]*(?:minutes?|mins?)\b)?"#)

    /// How long a delay is, in minutes, from what the district wrote. 0 when
    /// it does not say, and -1 when it gives more than one length.
    /// With `early`, how much earlier than usual school lets out.
    static func delayMinutes(_ text: String, early: Bool = false) -> Int {
        let words: [String: Double] = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "half": 0.5,
                                       "fifteen": 15, "thirty": 30, "forty": 40, "sixty": 60, "ninety": 90]
        let t = text.lowercased()
            .replacingOccurrences(of: #"(\d)[\s-]*(?:½|[\s-]1\s*/\s*2(?!\d))"#, with: "$1.5", options: .regularExpression)
            .replacingOccurrences(of: #"½|(?<![\d.])1\s*/\s*2(?!\d)"#, with: " 0.5 ", options: .regularExpression) as NSString
        var delay: [Int] = [], late: [Int] = []
        for m in delayLength.matches(in: t as String, range: NSRange(location: 0, length: t.length)) {
            func group(_ i: Int) -> String? {
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : t.substring(with: r)
            }
            func number(_ w: String) -> Double { words[w] ?? Double(w) ?? 0 }
            // The nearest of the words that make it the length of a delay,
            // and not of something else. A delay counts for more than
            // something "late", which may be the buses.
            let end = m.range.location + m.range.length, from = max(0, m.range.location - 25)
            let after = t.substring(with: NSRange(location: end, length: min(30, t.length - end)))
                .components(separatedBy: CharacterSet(charactersIn: ".;!\n"))[0]
            let before = t.substring(with: NSRange(location: from, length: m.range.location - from))
                .components(separatedBy: CharacterSet(charactersIn: ".;,!\n")).last ?? ""
            guard let found = early ? capture(after, #"\b(early|earlier|before)"#)
                    : capture(after, #"\b(delay|late)"#) ?? capture(before, #".*\b(delay|late)"#),
                  let word = found[1], let said = group(1), let unit = group(3) else { continue }
            var n = number(said.components(separatedBy: CharacterSet(charactersIn: " -\n\t"))[0])
            if group(2) != nil || group(4) != nil { n += 0.5 }
            if unit.hasPrefix("h") { n *= 60 }
            if let more = group(5) { n += number(more) }
            let minutes = Int((n + 0.5).rounded(.down))
            guard minutes > 0 else { continue }
            if early || word == "delay" { if !delay.contains(minutes) { delay.append(minutes) } }
            else if !late.contains(minutes) { late.append(minutes) }
        }
        let all = delay.isEmpty ? late : delay
        return all.count > 1 ? -1 : all.first ?? 0
    }

    /// "two-hour", "90-minute".
    static func delayWords(_ minutes: Int) -> String {
        [60: "one-hour", 120: "two-hour", 180: "three-hour"][minutes] ?? "\(minutes)-minute"
    }

    /// How late the published delayed times start, in minutes.
    var publishedDelay: Int {
        func at(_ t: String?) -> Int {
            let p = (t ?? "").split(separator: ":").compactMap { Int($0) }
            return p.count == 2 ? p[0] * 60 + p[1] : 0
        }
        for b in pack.bells {
            let late = at(b.span(for: .delayedOpening)?.start), usual = at(b.span(for: .regular)?.start)
            if late > 0, usual > 0, late > usual { return late - usual }
        }
        return 0
    }

    /// "" when the published delayed times fit this delay. Otherwise what to
    /// say in their place: they are for one length of delay, and a 90-minute
    /// one does not start when they say.
    func otherDelay(_ info: DayInfo?, level: String? = nil) -> String {
        guard let info, info.kind == .delayedOpening || info.kind == .earlyDismissal else { return "" }
        if info.also != nil {
            return "The published times are for a delayed opening or an early dismissal, not for both on one day, so check with the district."
        }
        let text = info.alert.map { $0.full ?? $0.text } ?? info.reason
        if info.alert != nil, otherTimes(text, info.kind, level: level) { return "The announcement gives times of its own, so go by those." }
        if info.kind == .earlyDismissal {
            // "Dismissing one hour early", where the published times are two.
            let by = Self.delayMinutes(text, early: true)
            func at(_ t: String) -> Int { (Int(t.prefix(2)) ?? 0) * 60 + (Int(t.dropFirst(3).prefix(2)) ?? 0) }
            let same = by == 0 || pack.bells.allSatisfy { b in
                guard let early = b.span(for: .earlyDismissal)?.end, let full = b.span(for: .regular)?.end,
                      !early.isEmpty, !full.isEmpty else { return true }
                return at(full) - at(early) == by
            }
            return same ? "" : "The published times are for the usual early dismissal, so I don't have the times for this one."
        }
        let said = Self.delayMinutes(text), usual = publishedDelay
        guard said != 0, usual > 0, said != usual else { return "" }
        if said < 0 { return "The announcement gives more than one length of delay, so check it for the times." }
        return "The published times are for a \(Self.delayWords(usual)) delay, so I don't have the times for this one."
    }

    /// Whether an announcement names a time of day that the published hours for
    /// such a day do not. "All schools dismiss at 1:00", where the high schools
    /// would on such a day and the elementary schools an hour later, is another
    /// time for the elementary schools.
    func otherTimes(_ text: String, _ kind: DayKind, level: String? = nil) -> Bool {
        var known: Set<String> = [], mine: Set<String> = [], said: Set<String> = []
        func clock(_ at: String) -> String? {
            let p = at.split(separator: ":")
            guard p.count == 2, let h = Int(p[0]) else { return nil }
            return "\((h + 11) % 12 + 1):\(p[1])"
        }
        for b in pack.bells {
            guard let span = b.span(for: kind) else { continue }
            known.formUnion([span.start, span.end].compactMap(clock))
            if level == nil || b.level == level, let edge = clock(kind == .delayedOpening ? span.start : span.end) { mine.insert(edge) }
        }
        guard !known.isEmpty, let re = try? NSRegularExpression(
            pattern: #"(?i)\b(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*(?:a\.?m\b|p\.?m\b)|\b(1[0-2]|0?[1-9]):([0-5]\d)\b|\bat (1[0-2]|[1-9])\b(?![:/\d]| *-? *(?:schools|hours?|percent|of\b))|\bnoon\b"#) else { return false }
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            func group(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
            // "Posted at 5:30 AM", "we will update you by 6 a.m."
            let from = max(0, m.range.location - 24)
            let before = ns.substring(with: NSRange(location: from, length: m.range.location - from)).lowercased()
            if Self.matches(before, #"\b(posted|updated?|as of|by|before|doors|breakfast|lunch|care|sent|until)\b[^.;,]{0,12}$"#) { continue }
            let hour = Int(group(1) ?? group(3) ?? group(5) ?? "12") ?? 0
            said.insert("\(hour):\(group(2) ?? group(4) ?? "00")")
        }
        return !said.isSubset(of: known) || (!said.isEmpty && !mine.isSubset(of: said))
    }

    /// One school's own hours, or its level's where that is how they are kept.
    func bellFor(_ school: School?, level: String? = nil) -> BellSchedule? {
        if schoolBells { return school.flatMap { s in pack.bells.first { $0.schoolId == s.id } } }
        guard let level = level ?? school?.level else { return nil }
        return pack.bells.first { $0.level == level }
    }

    private func schoolBellLines(_ ctx: Context, dayKind: DayKind, info: DayInfo? = nil) -> String {
        let only = ctx.levels ?? [ctx.level].compactMap { $0 }
        var lines: [String] = []
        for s in pack.schools {
            if let one = ctx.school { if s.id != one.id { continue } }
            else if !only.isEmpty, !only.contains(s.level) { continue }
            let b = bellFor(s)
            var at = dayKind
            if ctx.school == nil, let d = ctx.date, !d.isRange {
                // Every school on one line each, so each has its own kind of day.
                let day = dayInfo(d.start, school: s)
                if day.kind == .closed || day.kind == .check {
                    lines.append("\(s.shortName): \(day.kind == .closed ? "closed" : day.inSession ? "there is school, but check the time with the school" : "check with the school").")
                    continue
                }
                at = day.kind
            }
            guard let b, let span = b.span(for: at), !span.start.isEmpty else {
                guard at == .earlyDismissal else { continue }
                let day = ctx.date.flatMap { $0.isRange ? nil : dayInfo($0.start, school: s) } ?? info
                if let end = day?.entry?.endTime {
                    lines.append("\(s.shortName): lets out at \(Self.format12(end)), the time on the district calendar.")
                } else if day != nil, ctx.school != nil {
                    lines.append("The district calendar gives no time for it, and \(s.name) hasn't published its hours, so check with the school.")
                }
                continue
            }
            lines.append("\(s.shortName): \(Self.format12(span.start)) to \(Self.format12(span.end))")
            guard ctx.school != nil else { continue }
            let field = dayKind == .delayedOpening ? "delayed" : dayKind == .earlyDismissal ? "early" : "regular"
            if let t = b.arrive?[field] { lines.append("Students arrive by \(Self.format12(t)).") }
            if let n = b.note, !n.isEmpty { lines.append(n) }
        }
        return lines.joined(separator: "\n")
    }

    func bellLines(_ ctx: Context, dayKind: DayKind, info: DayInfo? = nil) -> String {
        let other = otherDelay(info, level: ctx.level ?? ctx.school?.level)
        if !other.isEmpty { return other }
        if schoolBells { return schoolBellLines(ctx, dayKind: dayKind, info: info) }
        var levels: [String]
        if let own = ctx.levels { levels = own }
        else if let l = ctx.level { levels = [l] }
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
        if info.inSession, let say = info.entry?.say { return make(say, intent: intent, kind: "in_session", sources: sources, confidence: 0.8) }
        let found = info.alert != nil
            ? "This announcement may be about that day: \"\(Self.terminated(info.reason))\" Check with the district to be sure."
            : !info.elsewhere.isEmpty
            ? "\(info.elsewhere) \(info.elsewhere.contains(" and ") ? "list" : "lists") \"\(info.reason)\" as a day off, and "
                + (ctx.school != nil ? "this school's own calendar doesn't mention it. Check with the school to be sure."
                   : "not every school's calendar does. Choose your school in Settings, or check with the district.")
            : info.entry?.unlisted == true
            ? "It is \(info.reason), when most schools are off, and the calendar doesn't mention it. Check with the district to be sure."
            : "The calendar lists \"\(info.reason)\", which may be a day off. Check the district calendar to be sure."
        return make("I can't tell whether \(label) \(isAre) open on \(dateLong(date)). " + found,
                    intent: intent, kind: "check", sources: sources, confidence: 0.4)
    }

    /// Whether anything has been announced, or is listed, about the day, or
    /// days, asked about.
    func announced(_ ctx: Context) -> Bool {
        let from = iso(ctx.date?.start ?? ctx.today), to = iso(ctx.date?.end ?? ctx.today)
        if pack.calendar.contains(where: { e in
            e.kind != "event" && e.date <= to && (e.endDate.isEmpty ? e.date : e.endDate) >= from
                && (e.scope == "district" || (ctx.school.map { e.schoolIds.contains($0.id) } ?? false))
        }) { return true }
        return (pack.alerts ?? []).contains { a in
            a.date >= from && a.date <= to && parsePackDate(a.date).map { alert(on: $0, school: ctx.school) != nil } == true
        }
    }

    /// What has been announced for tomorrow, for a question that named no day.
    private func tomorrowToo(_ ctx: Context) -> String {
        guard ctx.date == nil else { return weekAfter(ctx) }
        let next = day(ctx.today, 1), then = dayInfo(next, school: ctx.school)
        return then.alert != nil && then.kind != .regular ? "\n\(dateLong(next)) is different. \(Self.terminated(then.reason))" : ""
    }

    /// "Next Wednesday", said on a Tuesday, may be tomorrow or the one after.
    private func weekAfter(_ ctx: Context) -> String {
        guard let slot = ctx.date, !slot.isRange, Self.matches(slot.phrase, #"^next \w+day$"#), slot.start < day(ctx.today, 7) else { return "" }
        let d = day(slot.start, 7), first = dayInfo(slot.start, school: ctx.school), head = "\nIf you mean \(dateLong(d)): "
        var info = dayInfo(d, school: ctx.school)
        if info.kind == .regular {
            let some = someSchools(d, ctx)
            if let i = some.info { info = i } else if !some.lines.isEmpty { return head + some.lines }
        }
        let why = info.reason.isEmpty ? "" : " (\(info.reason))"
        switch info.kind {
        case .closed: return "\(head)schools are closed\(why)."
        case .check where info.inSession: return head + (info.entry?.say ?? "")
        case .check: return "\(head)check with the district. \(Self.terminated(info.reason))"
        case .earlyDismissal, .delayedOpening: return "\(head)\(info.kind.rawValue.replacingOccurrences(of: "_", with: " "))\(why)."
        case .regular: return first.kind == .regular ? "" : head + "a normal full day."
        default: return ""
        }
    }

    func resolveSchoolStatus(_ ctx: Context) -> Answer {
        // Falling back to today here is how "is there school on some random
        // day" got answered "Yes - schools are open on Monday, November 23."
        // Confident, specific, and about a day nobody asked about. Saying
        // plainly that the day was not understood is worth more.
        let year = namedYear(ctx.norm, ctx.today)
        if ctx.date == nil, publishesSchoolSchedule || announced(ctx),
           asksAboutSomeOtherDay(ctx.norm) || (year != nil && year != calendar.component(.year, from: ctx.today)) {
            return make("I'm not sure which day you mean. Try naming the date - "
                        + "\"is there school on December 24\" - or ask about today or tomorrow.",
                        intent: "school_status", kind: "unclear_date",
                        sources: [links.calendar], confidence: 0.2)
        }

        // Without a published schedule, every weekday looks like a normal
        // school day, so this would answer "yes, open" on Thanksgiving.
        guard publishesSchoolSchedule || announced(ctx) else { return noScheduleAnswer("school_status") }

        let slot = ctx.date ?? DateSlot(start: ctx.today, end: ctx.today, isRange: false, phrase: "today")
        let label = ctx.school?.name ?? allSchoolsLabel
        let isAre = ctx.school != nil ? "is" : "are"

        if slot.isRange {
            var lines: [String] = []
            var d = slot.start
            while d <= slot.end {
                var info = dayInfo(d, school: ctx.school)
                let some = info.kind == .regular ? someSchools(d, ctx) : SomeSchools()
                if let i = some.info { info = i }
                if info.kind != .weekend {
                    let desc: String
                    switch info.kind {
                    case .closed:         desc = "closed - \(info.reason)"
                    case .earlyDismissal: desc = "early dismissal - \(info.reason)"
                    case .delayedOpening: desc = "delayed opening - \(info.reason)"
                    case .check where info.inSession: desc = "there is school, but check the time - \(info.reason)"
                    case .check:          desc = "check the \(info.alert != nil ? "announcement" : "calendar") - \(info.reason)"
                    case .regular:        desc = some.lines.isEmpty ? "normal full day" : "not every school is the same. \(some.lines)"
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

        alertNote += tomorrowToo(ctx)
        let yes = Self.asksIfClosed(ctx.norm) ? "No" : "Yes", no = yes == "Yes" ? "No" : "Yes"
        // "Is tomorrow a full day", of a half day.
        let short = Self.matches(ctx.norm, #"\b(?:full|normal|regular)\s+(?:(?:school|class)\s+)?(?:day|schedule|hours)\b"#) ? "No" : yes
        let plan = blind != nil ? "scheduled to be " : ""
        switch info.kind {
        case .weekend:
            return make("\(dateLong(date)) is a \(weekdayName(date)), so there is no school." + alertNote,
                        intent: "school_status", kind: "weekend", sources: src, confidence: 0.95)
        case .closed:
            var t = "\(no) - \(label) \(isAre) closed on \(dateLong(date))."
            if !info.reason.isEmpty { t += " Reason: " + Self.terminated(info.reason) }
            // Days kept back in case a snow day has to be made up.
            if info.entry != nil, Self.isMakeUpDay(info.reason) {
                t += " The district may hold school that day to make up for an emergency closing, so check closer to it."
            }
            t += alertNote
            return make(t, intent: "school_status", kind: "closed", sources: src, confidence: 0.95)
        case .earlyDismissal:
            var t = "\(short) - \(label) \(isAre) \(plan)open on \(dateLong(date)), but it is an early dismissal day (\(info.reason))."
            let bl = bellLines(ctx, dayKind: .earlyDismissal, info: info)
            if !bl.isEmpty { t += "\n" + bl }
            t += alertNote
            return make(t, intent: "school_status", kind: "early_dismissal", sources: src, confidence: 0.9)
        case .delayedOpening:
            var t = "\(short) - \(label) \(isAre) \(plan)open on \(dateLong(date)), on a delayed opening (\(info.reason))."
            let bl = bellLines(ctx, dayKind: .delayedOpening, info: info)
            if !bl.isEmpty { t += "\n" + bl }
            t += alertNote
            return make(t, intent: "school_status", kind: "delayed_opening", sources: src, confidence: 0.9)
        case .regular:
            return make("\(yes) - \(label) \(isAre) \(plan)open on \(dateLong(date)), a normal full day." + some.note + alertNote,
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
        guard publishesSchoolSchedule || announced(ctx) else { return noScheduleAnswer("day_schedule") }
        let slot = ctx.date ?? DateSlot(start: ctx.today, end: ctx.today, isRange: false, phrase: "today")

        if slot.isRange {
            var hits: [(Date, String)] = []
            var d = slot.start
            while d <= slot.end {
                var info = dayInfo(d, school: ctx.school)
                let some = info.kind == .regular ? someSchools(d, ctx) : SomeSchools()
                if let i = some.info { info = i }
                let word = asked == "single_session" ? "early dismissal" : (asked ?? "").replacingOccurrences(of: "_", with: " ")
                if !some.lines.isEmpty, asked == nil || some.lines.lowercased().contains(word) {
                    hits.append((d, "some schools only. \(some.lines)"))
                } else if let a = asked, info.kind.rawValue == a {
                    hits.append((d, info.reason))
                } else if asked == nil, [.earlyDismissal, .delayedOpening, .closed].contains(info.kind) {
                    hits.append((d, "\(info.kind.rawValue): \(info.reason)"))
                } else if info.kind == .check {
                    hits.append((d, info.inSession ? "there is school, but check the time: \(info.reason)" : "check the calendar: \(info.reason)"))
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

        if info.kind.rawValue == effective || info.also?.rawValue == effective {
            var t = "Yes - \(dateLong(date)) is \(article) \(what) (\(info.reason))."
            let bl = bellLines(ctx, dayKind: DayKind(rawValue: effective) ?? .regular, info: info)
            if !bl.isEmpty { t += "\n" + bl }
            return make(t + tomorrowToo(ctx), intent: "day_schedule", kind: effective, sources: src, confidence: 0.92)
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
        return make(t + tomorrowToo(ctx), intent: "day_schedule", kind: "no", sources: src, confidence: 0.88)
    }

    // MARK: - Resolver: bell times

    func resolveBellTimes(_ ctx: Context) -> Answer {
        var date: Date? = (ctx.date?.isRange == false) ? ctx.date?.start : nil
        var soon = "", usual = false
        // "What time does school end on the last day"
        let edge = Self.capture(ctx.norm, #"\b(first|last) day\b(?! of (?:the )?(?:week|month))"#)?[1]
        // "What time does school start", on the morning of a delay.
        if ctx.date == nil, edge == nil, ctx.scheduleKind == nil || ctx.scheduleKind == "closed" {
            func changed(_ d: Date) -> DayInfo? {
                let i = dayInfo(d, school: ctx.school)
                return (i.alert != nil || i.entry != nil) && i.kind != .regular ? i : nil
            }
            let next = day(ctx.today, 1)
            if let now = changed(ctx.today) {
                if now.alert != nil || now.kind == .earlyDismissal || now.kind == .delayedOpening {
                    date = ctx.today
                    usual = now.alert == nil
                } else { soon = "\nToday, \(dateLong(ctx.today)), is not a regular day. \(Self.terminated(now.reason))" }
            } else if let then = changed(next) { soon = "\n\(dateLong(next)) is different. \(Self.terminated(then.reason))" }
        }
        var dayKind = DayKind.regular
        var reason = "", note = "", found: DayInfo? = nil

        if date == nil, ctx.date == nil, let which = edge {
            let now = iso(ctx.today)
            if let e = pack.calendar.filter({
                Self.yearEdge($0) == which && speaks($0, for: ctx.school)
                    && (which == "first" || ($0.endDate.isEmpty ? $0.date : $0.endDate) >= now)
            }).sorted(by: { $0.date < $1.date }).last {
                let whole = which == "last" && !e.endDate.isEmpty && !Self.matches(e.title.lowercased(), #"\bsummer\b"#)
                date = parsePackDate(whole ? e.endDate : e.date)
                soon = ""
            }
        }

        // "what time does school start on a delayed opening" names a day type
        // rather than a date - answer for that schedule.
        if date == nil, let sk = ctx.scheduleKind {
            switch sk {
            case "delayed_opening":
                dayKind = .delayedOpening
                found = DayInfo(kind: .delayedOpening, reason: ctx.norm, entry: nil)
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
                found = info
            }
        }

        let bl = bellLines(ctx, dayKind: dayKind, info: found)
        if schoolBells, let s = ctx.school, bellFor(s) == nil { return hoursNotPublished(s, date: date, dayKind: dayKind, day: found) }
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

        // "What time is dismissal Thursday and Friday", "this week": the days
        // that are not like the others.
        var few = false
        if let slot = ctx.date, slot.isRange, dayKind == .regular, slot.end <= day(slot.start, 7) {
            few = true
            var odd: [String] = []
            var d = slot.start
            while d <= slot.end {
                var info = dayInfo(d, school: ctx.school)
                if info.kind == .regular {
                    let some = someSchools(d, ctx)
                    if let i = some.info { info = i } else if !some.lines.isEmpty { odd.append("\(dateLong(d)): \(some.lines)") }
                }
                let why = info.reason.isEmpty ? "" : " (\(info.reason))"
                switch info.kind {
                case .unknown: return unknownDay(info, d, intent: "bell_times", sources: [links.calendar])
                case .weekend, .regular: break
                case .closed: odd.append("\(dateLong(d)): schools are closed\(why).")
                case .check where info.inSession: odd.append("\(dateLong(d)): \(info.entry?.say ?? "")")
                case .check: odd.append("\(dateLong(d)): check with the district. \(Self.terminated(info.reason))")
                default: odd.append("\(dateLong(d)) is \(info.kind.rawValue.replacingOccurrences(of: "_", with: " "))\(why):\n\(bellLines(ctx, dayKind: info.kind, info: info))")
                }
                d = day(d, 1)
            }
            if !odd.isEmpty { note += "\nNot every day is a regular day:\n" + odd.joined(separator: "\n") }
        }

        var t = "\(head)\n\(bl)\(note)\(soon)"
        t += weekAfter(ctx)
        if usual { t += "\nOn a regular day:\n\(bellLines(ctx, dayKind: .regular))" }
        if dayKind == .regular && date == nil && !few && schoolBells {
            if let b = bellFor(ctx.school), let early = b.early, let late = b.delayed {
                t += "\nOn an early dismissal day it ends at \(Self.format12(early.end)). On a delayed opening it starts at \(Self.format12(late.start))."
            }
        } else if dayKind == .regular && date == nil && !few {
            t += "\nDelayed opening starts 2 hours later; early dismissal/single session ends early."
        }
        return make(t, intent: "bell_times", kind: dayKind.rawValue,
                    sources: [links.hours],
                    confidence: 0.9, schoolId: ctx.school?.id ?? "")
    }

    /// A school that has not posted its hours, in a district whose calendar
    /// gives the time that every school lets out on a half day.
    private func hoursNotPublished(_ s: School, date: Date?, dayKind: DayKind, day: DayInfo?) -> Answer {
        let phone = pack.contacts.first { $0.schoolId == s.id }?.phone ?? ""
        let office = phone.isEmpty ? "" : " Its office is \(phone)."
        let ends = Set(pack.calendar.filter { $0.kind == "early_dismissal" && speaks($0, for: s) }.compactMap(\.endTime))
        let usual = ends.count == 1 ? Self.format12(ends.first!) : ""
        let rest = "The school hasn't published its regular hours.\(office)"
        let src = [links.calendar, s.url]
        if dayKind == .earlyDismissal, let date {
            if let end = day?.entry?.endTime {
                return make("\(s.name) lets out at \(Self.format12(end)) on \(dateLong(date)), an early dismissal day. That is the time on the district calendar.\n\(rest)",
                            intent: "bell_times", kind: dayKind.rawValue, sources: src, confidence: 0.9, schoolId: s.id)
            }
            return make("\(dateLong(date)) is an early dismissal day at \(s.name), but the district calendar gives no time for it.\(usual.isEmpty ? "" : " Its other early dismissals are at \(usual), so check with the school.")\n\(rest)",
                        intent: "bell_times", kind: dayKind.rawValue, sources: src, confidence: 0.6, schoolId: s.id)
        }
        if dayKind == .earlyDismissal, !usual.isEmpty {
            return make("\(s.name) lets out at \(usual) on early dismissal days, the time on the district calendar.\n\(rest)",
                        intent: "bell_times", kind: dayKind.rawValue, sources: src, confidence: 0.85, schoolId: s.id)
        }
        return make("\(s.name) hasn't published its regular hours where Schoolo could find them.\(office)"
                    + (usual.isEmpty ? "" : "\nOn early dismissal days it lets out at \(usual), the time on the district calendar."),
                    intent: "bell_times", kind: "none", sources: src, confidence: 0.5, schoolId: s.id)
    }

    // MARK: - Resolver: next occurrence

    private static let nextSchoolDay = #"\bnext (school day|day of (school|classes))\b|\bwhen is school next\b"#

    /// "When is the next school day", "the next long weekend".
    private func nextOpenOrOff(_ ctx: Context, weekend: Bool) -> Answer {
        guard publishesSchoolSchedule else { return noScheduleAnswer("next_occurrence") }
        let src = [links.calendar]
        var unsure: [String] = []
        for i in 1..<200 {
            let d = day(ctx.today, i), info = dayInfo(d, school: ctx.school), wd = calendar.component(.weekday, from: d)
            if info.kind == .weekend { continue }
            if weekend {
                guard info.kind == .closed, wd == 2 || wd == 6 else { continue }
                func off(_ x: Date) -> Bool { [.weekend, .closed].contains(dayInfo(x, school: ctx.school).kind) }
                var a = d, z = d, n = 0
                while n < 14, off(day(a, -1)) { a = day(a, -1); n += 1 }
                n = 0
                while n < 14, off(day(z, 1)) { z = day(z, 1); n += 1 }
                return make("The next one is \(dateRange(a, z)). \(Self.terminated(info.reason))", intent: "next_occurrence", kind: "closed",
                            sources: src, confidence: 0.85)
            }
            var how = ""
            switch info.kind {
            case .weekend, .closed: continue
            case .check where info.inSession:
                let what = unsure.isEmpty ? "school day" : "day I can be sure of"
                return make((unsure + ["The next \(what) is \(dateLong(d)).", info.entry?.say ?? ""]).joined(separator: "\n"), intent: "next_occurrence", kind: "open",
                            sources: src, confidence: 0.8)
            case .check:
                unsure.append("I can't tell about \(dateLong(d)): \(Self.terminated(info.reason))")
                continue
            case .unknown:
                if unsure.isEmpty { unsure.append("I don't have a calendar entry for \(dateLong(d)) (\(info.reason)).") }
                continue
            case .earlyDismissal: how = ", an early dismissal day (\(info.reason))"
            case .delayedOpening: how = ", on a delayed opening (\(info.reason))"
            case .regular: break
            }
            let what = unsure.isEmpty ? "school day" : "day I can be sure of"
            return make((unsure + ["The next \(what) is \(dateLong(d))\(how)."]).joined(separator: "\n"), intent: "next_occurrence", kind: "open",
                        sources: src, confidence: 0.85)
        }
        return make((unsure + ["Check the district calendar to be sure."]).joined(separator: "\n"), intent: "next_occurrence", kind: "none",
                    sources: src, confidence: 0.4)
    }

    func resolveNextOccurrence(_ ctx: Context) -> Answer {
        if Self.matches(ctx.norm, Self.nextSchoolDay) { return nextOpenOrOff(ctx, weekend: false) }
        if Self.matches(ctx.norm, #"\blong weekend\b"#) { return nextOpenOrOff(ctx, weekend: true) }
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
            if let at = bestDate, s >= at { continue }
            // Closed for snow, or called off, since the calendar was printed.
            if e.scope == "district", e.endDate.isEmpty || e.endDate == e.date {
                let now = dayInfo(s, school: ctx.school)
                if now.alert != nil, now.kind != .check,
                   !(now.kind == .closed ? wanted.contains("closed") : wanted.contains(now.kind.rawValue)) { continue }
            }
            bestDate = s; best = e
        }

        // Announced, and so not on the calendar.
        let kinds: [DayKind]
        switch ctx.scheduleKind {
        case "closed": kinds = [.closed]
        case "delayed_opening": kinds = [.delayedOpening]
        case "early_dismissal", "single_session": kinds = [.earlyDismissal]
        default: kinds = [.closed, .delayedOpening, .earlyDismissal]
        }
        for told in Set((pack.alerts ?? []).map(\.date)).sorted() {
            guard let d = parsePackDate(told), d >= ctx.today, bestDate == nil || d < bestDate! else { continue }
            let info = dayInfo(d, school: ctx.school)
            guard info.alert != nil, kinds.contains(info.kind) else { continue }
            let n = calendar.dateComponents([.day], from: ctx.today, to: d).day ?? 0
            var t = "The next one is \(dateLong(d)) (\(n == 0 ? "today" : n == 1 ? "tomorrow" : "in \(n) days")), from an announcement: \(Self.terminated(info.reason))"
            let bl = info.kind == .closed ? "" : bellLines(ctx, dayKind: info.kind, info: info)
            if !bl.isEmpty { t += "\n" + bl }
            return make(t, intent: "next_occurrence", kind: info.kind.rawValue, sources: [links.feed], confidence: 0.9)
        }

        // At some schools, when none is chosen, and sooner than the
        // district's.
        var sooner = "", early: CalendarEntry?
        if sid == nil {
            let todayKey = iso(ctx.today)
            let schools = pack.schools.filter { ctx.level == nil || $0.level == ctx.level }
            early = pack.calendar.filter { e in
                wanted.contains(e.kind) && e.scope != "district" && e.date >= todayKey && (best == nil || e.date < best!.date)
                    && schools.contains { e.schoolIds.contains($0.id) }
                    && !pack.calendar.contains { x in
                        x.scope == "district" && Self.offKinds.contains(x.kind) && x.date <= e.date
                            && (x.endDate.isEmpty ? x.date : x.endDate) >= e.date
                    }
            }.sorted { $0.date < $1.date }.first
            if let early, let s = parsePackDate(early.date) {
                let on = schools.filter { sc in
                    pack.calendar.contains { $0.date == early.date && wanted.contains($0.kind) && $0.schoolIds.contains(sc.id) }
                }.map(\.shortName)
                sooner = "\(best == nil ? "The next one is at some schools only" : "\nSooner, at some schools only"): "
                    + "\(dateRange(s, parsePackDate(early.endDate) ?? s)) - \(early.title) (\(Self.list(on)))."
            }
        }
        // "Veterans Day", with no word on whether school is closed for it.
        var maybeOff = ""
        if ctx.scheduleKind == nil || ctx.scheduleKind == "closed" {
            let todayKey = iso(ctx.today)
            if let e = pack.calendar.filter({ x in
                x.kind == "check" && x.say == nil && x.date >= todayKey && (x.scope == "district" || (sid.map { x.schoolIds.contains($0) } ?? false))
                    && (best == nil || x.date < best!.date) && parsePackDate(x.date).map { dayInfo($0, school: ctx.school).kind == .check } == true
            }).min(by: { $0.date < $1.date }), let d = parsePackDate(e.date) {
                maybeOff = "\nBefore that, the calendar lists \"\(e.title)\" on \(dateLong(d)) without saying whether school is closed, so check with the district."
            }
        }
        if best == nil, sooner.isEmpty, !maybeOff.isEmpty {
            return make(maybeOff.replacingOccurrences(of: "\nBefore that, the", with: "The"), intent: "next_occurrence", kind: "check", sources: [links.calendar], confidence: 0.6)
        }
        if best == nil, let early, !sooner.isEmpty {
            return make(sooner, intent: "next_occurrence", kind: early.kind, sources: [early.url], confidence: 0.8)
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
        let change = dayInfo(s, school: ctx.school)
        if change.kind == .check, change.alert != nil {
            return make("The calendar lists \(pick.title) on \(dateLong(s)) (\(when)), but an announcement may change that: \"\(change.reason)\" Check with the district to be sure." + sooner,
                        intent: "next_occurrence", kind: "check", sources: [links.feed, pick.url], confidence: 0.6)
        }
        var t = "The next one is \(dateRange(s, e2)) - \(pick.title) (\(when))." + maybeOff
        if ["early_dismissal", "single_session", "delayed_opening"].contains(pick.kind) {
            let kind: DayKind = pick.kind == "delayed_opening" ? .delayedOpening : .earlyDismissal
            var plain = ctx
            plain.date = nil
            let bl = bellLines(plain, dayKind: kind, info: schoolBells ? DayInfo(kind: kind, reason: "", entry: pick) : nil)
            if !bl.isEmpty { t += "\n" + bl }
        }
        return make(t + sooner, intent: "next_occurrence", kind: pick.kind, sources: [pick.url], confidence: 0.9)
    }

    // MARK: - Resolver: break dates

    /// The year, or else the school year, that a question names.
    private func namedSpan(_ ctx: Context) -> (name: String, holds: (String) -> Bool)? {
        if let y = namedYear(ctx.norm, ctx.today) { return ("\(y)", { $0.hasPrefix("\(y)") }) }
        guard let sy = namedSchoolYear(ctx.norm, ctx.today) else { return nil }
        return ("\(sy)-\(sy + 1)", { $0 >= "\(sy)-07-01" && $0 < "\(sy + 1)-07-01" })
    }

    /// "When is the last day of school before winter break?" Nil when the
    /// calendar has no such break.
    private func lastBefore(_ ctx: Context) -> Answer? {
        guard let rest = Self.capture(ctx.norm, #"\blast (?:school |full )?day\b.*?\b(?:before|until) (?:the )?(.+)$"#)?[1] else { return nil }
        let named = resolveDate(rest, today: ctx.today, school: ctx.school)
        guard let edge = breakEdge(rest, before: true, today: ctx.today, school: ctx.school) ?? (named?.isRange == false ? named?.start : nil) else { return nil }
        for i in 1...12 {
            let d = day(edge, -i), info = dayInfo(d, school: ctx.school)
            if info.kind == .weekend || info.kind == .closed { continue }
            if info.inSession {
                return make("The last school day before that is \(dateLong(d)).\n\(info.entry?.say ?? "")", intent: "break_dates", kind: "last_before",
                            sources: [links.calendar], confidence: 0.8)
            }
            guard [.regular, .earlyDismissal, .delayedOpening].contains(info.kind) else {
                return checkAnswer(info, date: d, ctx: ctx, intent: "break_dates", sources: [links.calendar])
            }
            let what = info.kind == .regular ? "a normal full day" : "\(info.kind == .earlyDismissal ? "an early dismissal" : "a delayed opening") day (\(info.reason))"
            let bl = info.kind == .regular ? "" : bellLines(ctx, dayKind: info.kind, info: info)
            return make("The last school day before that is \(dateLong(d)), \(what).\(bl.isEmpty ? "" : "\n" + bl)", intent: "break_dates", kind: "last_before",
                        sources: [links.calendar], confidence: 0.9)
        }
        return nil
    }

    func resolveBreakDates(_ ctx: Context) -> Answer {
        if let before = lastBefore(ctx) { return before }
        var brk = ctx.breakName
        if brk == nil {
            if Self.matches(ctx.norm, "last day") { brk = "summer break" }
            else if Self.matches(ctx.norm, "first day|when (does|do|will) (school|classes) (start|begin|open)") { brk = "__first__" }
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
        let ends = brk != "summer break" ? [] : pack.calendar.filter { e in
            e.kind == "last_day" && Self.yearEdge(e) == "last"
                && (e.scope == "district" || ctx.school.map { e.schoolIds.contains($0.id) } ?? false)
        }
        let districtOnly = cands.filter { $0.scope == "district" }
        let own = cands.filter { e in ctx.school.map { e.schoolIds.contains($0.id) } ?? false }
        if !districtOnly.isEmpty { cands = districtOnly } else if !own.isEmpty { cands = own }

        // "Spring break 2028", with this year's calendar in hand.
        if let span = namedSpan(ctx) {
            let that = cands.filter { span.holds($0.date) }
            if that.isEmpty, let e = cands.max(by: { $0.date < $1.date }), let s = parsePackDate(e.date) {
                return make("The calendar I have doesn't show that for \(span.name). What it has is \(e.title): "
                            + "\(dateRange(s, parsePackDate(e.endDate) ?? s)).",
                            intent: "break_dates", kind: "none", sources: [e.url, links.calendar], confidence: 0.5)
            }
            cands = that
        }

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

        guard var pick = future.first?.0 ?? past.first?.0 else {
            return make("I couldn't read the dates for \(brk ?? "that break").",
                        intent: "break_dates", kind: "none",
                        sources: [links.calendar],
                        confidence: 0.2)
        }

        let todayKey = iso(ctx.today), named = namedSpan(ctx) != nil
        let what = (brk ?? "break").replacingOccurrences(of: "thanksgiving", with: "Thanksgiving")
            .replacingOccurrences(of: "christmas", with: "Christmas").replacingOccurrences(of: "february", with: "February")
        func called(_ e: CalendarEntry) -> String {
            e.title.replacingOccurrences(of: #"(?i)[,\s-]+schools?(?: and offices)? closed\W*$"#, with: "", options: .regularExpression)
        }
        func range(_ e: CalendarEntry) -> String {
            guard let a = parsePackDate(e.date) else { return e.date }
            return dateRange(a, parsePackDate(e.endDate) ?? a)
        }
        // Another school's dates are worth having, and are not this school's.
        func atOthers(_ e: CalendarEntry) -> String {
            if e.scope == "district" || (ctx.school.map { e.schoolIds.contains($0.id) } ?? false) { return "" }
            let names = pack.schools.filter { e.schoolIds.contains($0.id) }.map(\.shortName)
            return names.isEmpty ? "" : " That is on the calendar of \(Self.list(names)), so check with \(ctx.school?.name ?? "your school")."
        }
        if Self.wantsNext(ctx.norm), pick.kind != "last_day", let now = future.first, now.0.date <= todayKey {
            // On now, and they asked for the next one.
            let end = parsePackDate(now.0.endDate) ?? now.1
            if let later = future.first(where: { $0.1 > day(end, 30) }) { pick = later.0 } else {
                return make("\(called(pick)) is on now: \(range(pick)).\(returnLine(day(end, 1), school: ctx.school)) The next \(what) after that isn't on the calendar yet.",
                            intent: "break_dates", kind: "break", sources: [pick.url, links.calendar], confidence: 0.9)
            }
        }

        // "Early Dismissal - Last Week of School" names the last day, and runs
        // for five. The day the calendar itself calls the last one is the
        // answer.
        if pick.kind != "last_day", !Self.matches(pick.title.lowercased(), #"\bsummer\b"#), !Self.matches(ctx.norm, "\\b\(Self.few)\\b") {
            let from = pick.date, until = from.dropFirst(5) < "07" ? from.prefix(4) + "-07-31" : from
            if let real = ends.filter({ $0.date >= from && $0.date <= until }).min(by: { $0.date < $1.date }) { pick = real }
        }

        if (pick.endDate.isEmpty ? pick.date : pick.endDate) < todayKey, !named, !Self.matches(ctx.norm, Self.looksBack) {
            if brk == "__first__" || pick.kind == "last_day" {
                return make("The next school year's \(pick.kind == "last_day" ? "last" : "first") day isn't on the calendar yet. This year's was \(range(pick)).",
                            intent: "break_dates", kind: "none", sources: [pick.url, links.calendar], confidence: 0.8)
            }
            return make("The next \(what) isn't on the calendar yet. The last one was \(called(pick)), \(range(pick)).\(atOthers(pick))",
                        intent: "break_dates", kind: "none", sources: [pick.url, links.calendar], confidence: 0.8)
        }

        guard let s = parsePackDate(pick.date) else {
            return make("I couldn't read that calendar entry.", intent: "break_dates", kind: "none", confidence: 0.2)
        }
        let e2 = parsePackDate(pick.endDate) ?? s
        let nDays = (calendar.dateComponents([.day], from: s, to: e2).day ?? 0) + 1

        var t = "\(pick.title): \(dateRange(s, e2))"
        if nDays > 1 { t += " (\(nDays) days)" }
        t += "."
        t += atOthers(pick)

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
        func say(_ unsure: Bool) -> String {
            back.off.filter { ($0.1.kind == .check) == unsure }.map {
                "\(dateShort($0.0)) (\($0.1.reason.replacingOccurrences(of: "[.!]+$", with: "", options: .regularExpression)))"
            }.joined(separator: ", ")
        }
        let extra = say(false), unsure = say(true)
        return (extra.isEmpty ? "" : " Schools are also closed \(extra).")
            + (unsure.isEmpty ? "" : " I can't tell about \(unsure), so check with the district.")
            + " Students return \(dateShort(back.date))\(unsure.isEmpty ? "" : " at the latest")."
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
        let key = iso(from)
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
            // The evening before a day off: they mean after that one.
            if ctx.date == nil {
                for i in 1..<5 where dayInfo(day(from, i), school: ctx.school).kind == .closed {
                    let d = day(from, i)
                    var then = ctx
                    then.date = DateSlot(start: d, end: d, isRange: false, phrase: "")
                    var a = resolveBackToSchool(then)
                    a.text = "There is \(info.kind == .check && !info.inSession ? "an announcement about" : "school") today, and no school on \(dateLong(d)). \(a.text)"
                    return a
                }
            }
            // Already in school: they mean after the next break.
            var t = "There is school \(calendar.isDate(from, inSameDayAs: ctx.today) ? "today" : "on " + dateLong(from))."
            if let next = ahead("break"), let s = parsePackDate(next.date) {
                let e = parsePackDate(next.endDate) ?? s
                t += " The next break is \(next.title), \(dateRange(s, e))." + returnLine(day(e, 1), school: ctx.school)
                src.insert(next.url, at: 0)
            }
            return make(t, intent: "back_to_school", kind: "open", sources: src, confidence: 0.85)
        }
        let unsure = back.off.contains { $0.1.kind == .check }
        var t = "School is back on \(dateLong(back.date))\(unsure ? " at the latest. I can't tell about every day before it, so check with the district" : "")."
        if back.info.inSession { t += " " + (back.info.entry?.say ?? "") } else if back.info.kind != .regular {
            t += " That is \(back.info.kind == .earlyDismissal ? "an early dismissal day" : "a delayed opening") (\(back.info.reason))."
        }
        var seen: Set<String> = []
        let why = back.off.map { $0.1.reason }.filter { !$0.isEmpty && seen.insert($0).inserted }
        if !why.isEmpty { t += " Until then: \(Self.terminated(why.joined(separator: "; ")))" }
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
        let today = iso(ctx.today)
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
            let a = iso(slot.start), b = iso(slot.end)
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
        let todayKey = iso(ctx.today)

        // Schools republish the district's own dates on their own calendars,
        // so one districtwide early dismissal appears once for the district
        // and again for each of your children's schools. Collapse by date and
        // title, and let the district's copy win.
        var byKey: [String: CalendarEntry] = [:]
        // "Holidays in 2028", with this year's calendar in hand.
        let named = namedSpan(ctx), y0 = schoolYear(of: ctx.today)
        let span = named?.name == "\(y0)-\(y0 + 1)" ? nil : named?.name
        for e in pack.calendar {
            guard wanted.contains(e.kind), named?.holds(e.date) ?? true else { continue }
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
            if let span, let end = parsePackDate(schoolYearEnd()) {
                return make("The calendar I have doesn't list any for \(span). It runs to \(dateLong(end)).",
                            intent: "list_occurrences", kind: "none", sources: [links.calendar], confidence: 0.6)
            }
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
            t = "\(label): \(rows.count) on \(span.map { "the calendar for \($0)" } ?? "this school year's calendar")."
            t += upcoming.isEmpty
                ? " None left."
                : " \(upcoming.count) still to come:\n" + lines.joined(separator: "\n")
            if past > 0 { t += "\n\n(\(past) already passed.)" }
            let y = calendar.component(.year, from: ctx.today) - (calendar.component(.month, from: ctx.today) >= 7 ? 0 : 1)
            if calendarStart() > "\(y)-10-01", let from = parsePackDate(calendarStart()) {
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

        // What has been announced comes first: no calendar has a snow day on it.
        var news: [String] = []
        var d = slot.start
        for _ in 0..<60 where d <= slot.end && news.count < 5 {
            let info = dayInfo(d, school: ctx.school)
            if info.alert != nil, info.kind != .regular {
                news.append("\(dateShort(d)): \(info.kind == .check ? "check the announcement" : info.kind.rawValue.replacingOccurrences(of: "_", with: " ")) - \(info.reason)")
            }
            d = day(d, 1)
        }
        if rows.isEmpty, !news.isEmpty {
            return make("\(slot.phrase):\n" + news.joined(separator: "\n"), intent: "calendar_list", kind: "list", sources: [links.feed], confidence: 0.85)
        }
        guard !rows.isEmpty else {
            let ends = publishesSchoolSchedule ? schoolYearEnd(ctx.school) : ""
            if !ends.isEmpty, iso(slot.start) > ends, let last = parsePackDate(ends) {
                return make("The calendar I have ends on \(dateLong(last)), so I can't tell you about \(dateRange(slot.start, slot.end)).",
                            intent: "calendar_list", kind: "unknown", sources: [links.calendar], confidence: 0.5)
            }
            return make("Nothing is listed for \(slot.phrase).", intent: "calendar_list",
                        kind: "none", sources: [links.events], confidence: 0.7)
        }

        let lines = rows.sorted { $0.0 < $1.0 }.prefix(12).map { r -> String in
            let d = calendar.isDate(r.0, inSameDayAs: r.1)
                ? dateShort(r.0)
                : "\(dateShort(r.0))-\(dateShort(r.1))"
            return "\(d): \(r.2)"
        }
        return make("\(slot.phrase):\n" + (news + lines).joined(separator: "\n"),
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

        if posts.isEmpty, let blind {
            return make("Schoolo can't read announcements for \(where_). They're on \(blind.where).",
                        intent: "announcements", kind: "none",
                        sources: [blind.url ?? links.site], confidence: 0.4, schoolId: sid)
        }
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
        if people.isEmpty, pack.handMade == true {
            let phone = school.flatMap { s in pack.contacts.first { $0.schoolId == s.id }?.phone } ?? ""
            return make("Schoolo doesn't have a staff list for \(where_)."
                        + (phone.isEmpty ? " Name the school and I can give you its office." : " The office is \(phone)."),
                        intent: "staff_lookup", kind: "no_roster",
                        sources: [school?.url ?? links.site], confidence: 0.4, schoolId: sid)
        }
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

    /// This district's own answers, in the shape of the rules file's.
    ///
    /// What a question looks like is the same everywhere, so a topic with no
    /// patterns of its own takes them from the topic of that name in the
    /// rules. A question the rules know and this district has not answered is
    /// told so: falling through would search the calendar for "late bus".
    private func ownAnswers() -> Rules.ParentAnswers? {
        if let done = found.own { return done }
        guard let mine = pack.parentAnswers else { return nil }
        let shared = rules.parentAnswers?.topics ?? []
        let rest = (mine.otherwise ?? []).map { Rules.ParentAnswers.Reply(text: $0, notPublished: true) }
        var topics = mine.topics.map { t -> Rules.ParentAnswers.Topic in
            let like = shared.first { $0.id == t.id }
            return .init(id: t.id, always: t.always ?? like?.always,
                         patterns: (t.patterns ?? like?.patterns ?? []) + (t.also ?? []),
                         not: t.not ?? (t.patterns != nil ? [] : like?.not),
                         calendar: t.calendar, answers: (t.answers ?? []) + rest)
        }
        if !rest.isEmpty {
            for t in shared where !t.id.hasPrefix("club_") && !topics.contains(where: { $0.id == t.id }) {
                topics.append(.init(id: t.id, always: false, patterns: t.patterns, not: t.not, calendar: nil, answers: rest))
            }
        }
        let own = Rules.ParentAnswers(districtId: mine.districtId, ordinary: rules.parentAnswers?.ordinary, topics: topics)
        found.own = own
        return own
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
        // A district typed in by hand brings its own answers with it.
        guard let cfg = pack.parentAnswers != nil ? ownAnswers() : rules.parentAnswers, let org = pack.district.orgId, cfg.districtId == org else { return nil }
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
        let today = iso(ctx.today)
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
        if let until = a.until, iso(ctx.today) > until {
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
            if pack.handMade == true {
                let office = ctx.school.flatMap { s in pack.contacts.first { $0.schoolId == s.id }?.phone } ?? ""
                return make("Schoolo doesn't have that for \(ctx.school?.name ?? pack.district.name) yet. Check \(where_)\(office.isEmpty ? "" : ", or call the office at \(office)").",
                            intent: "fact_search", kind: "none", sources: [links.site], confidence: 0.15)
            }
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
