//
//  Models.swift
//  Edison Parent
//
//  Codable mirrors of dist/knowledge-pack.json and ingest/rules/intents.json.
//  Field names match the JSON exactly, so no CodingKeys are needed.
//

import Foundation

// MARK: - Knowledge pack

struct KnowledgePack: Codable {
    var schemaVersion: Int
    var generatedAt: String
    /// True when the app read this district's calendar itself rather than
    /// being handed a file prepared on a desktop. Such a pack has no bell
    /// times, office numbers or page text, so the screens that show those
    /// can say so instead of looking broken.
    var builtInApp: Bool?
    /// Which version of the calendar reader made it: DistrictBuilder.reader.
    var reader: Int?
    /// True when the days off are published school by school, so a school that
    /// says nothing about a day has not said that it is open.
    var perSchool: Bool?
    /// Schools whose own calendar could not be read, and not known from before.
    var unread: [String]?
    /// Some school's calendar did not answer, so it is worth reading again.
    var retry: Bool?
    /// The first day a feed read for the first time can speak for, when it
    /// says nothing of the days before. See DistrictBuilder.assemble.
    var since: String?
    var district: District
    var schools: [School]
    var bells: [BellSchedule]
    var calendar: [CalendarEntry]
    var facts: [Fact]
    var contacts: [Contact]
    /// Where the app polls for closings announced after this pack was built.
    var alertFeedUrl: String?
    /// Each school's own live feed, keyed by school id — where a
    /// single-building closure appears.
    var schoolFeedUrls: [String: String]?
    /// Closings known at build time; the app merges live ones over these.
    var alerts: [ClosingAlert]?
    /// Who works at the saved schools. Never in the file on disk: it is read
    /// from each school's own published directory while the app is running
    /// and merged in before a question is answered, the same way live
    /// closings are. Two thousand names would be four hundred kilobytes of
    /// app going stale the first time somebody changes job.
    var staff: [StaffMember]?
    /// The part of each school's announcement feed that is not a closing.
    /// Not in the file on disk: read from the same feed the alerts come from,
    /// while the app is running, and merged in before a question is answered.
    var announcements: [Announcement]?

    // For a district typed in by hand, because nothing on its website can be
    // read by a program. See tools/content/hand-packs.json.

    /// True when somebody read the district's own pages and typed them in.
    var handMade: Bool? = nil
    /// The day its pages were last looked at, yyyy-MM-dd.
    var checkedOn: String? = nil
    /// Set, with `seen` false, when nobody can see this district's emergency
    /// closings from here.
    var closings: Closings? = nil
    /// What a question has to say to be about this district when another one
    /// is chosen: always, and only from the districts in `near`.
    var names: [String]? = nil
    var nearNames: [String]? = nil
    var near: [Int]? = nil
    /// Districts next door that a family here may ask about.
    var neighbours: [Neighbour]? = nil
    /// Its own answers to what parents ask, in place of the rules file's.
    var parentAnswers: OwnAnswers? = nil

    struct Closings: Codable {
        var seen: Bool
        var `where`: String
        var url: String?
        var how: String?
        /// Its feed can be read, and has not been just now, because another
        /// district is chosen. `choose` is what to pick to have it read.
        var unread: Bool? = nil
        var choose: String? = nil
    }

    struct Neighbour: Codable {
        var orgId: Int
        var say: [String]?
    }

    struct OwnAnswers: Codable {
        var districtId: Int
        /// For a question the rules know and this district has not answered.
        var otherwise: [String]?
        var topics: [Topic]

        struct Topic: Codable {
            var id: String
            var always: Bool?
            /// Without any, the patterns of the rules' topic of this name.
            var patterns: [String]?
            var also: [String]?
            var not: [String]?
            var calendar: [String]?
            var answers: [Rules.ParentAnswers.Reply]?
        }
    }

    struct District: Codable {
        var name: String
        /// What to call it in a sentence, where shortening the name would not
        /// say which one it is.
        var shortName: String?
        var state: String?
        var url: String
        var phone: String
        var address: String
        var timeZone: String
        /// Where this district keeps its calendar, events, hours and feed
        /// pages, when they are not at the usual addresses. Optional: packs
        /// built before this existed simply have no entry, and the engine
        /// falls back to the standard paths.
        var pages: [String: String]?
        /// Names for the groupings a district uses beyond elementary, middle
        /// and high - a preschool, an academy, a career centre. Its own names,
        /// from its own file, rather than one district's written into the app.
        var levelLabels: [String: String]?
        /// The website company's number for this district. The parent answers in
        /// the rules file belong to one district, and this says whether it is
        /// that one.
        var orgId: Int?

        /// "Edison", "Middlesex Magnet". Empty when it has no name.
        var short: String {
            if let s = shortName, !s.isEmpty { return s }
            return AnswerEngine.shortDistrictName(name)
        }
    }

    /// Set when nobody can see this district's emergency closings from here.
    var blind: Closings? { closings.flatMap { $0.seen ? nil : $0 } }

    /// When the pack was built, for the "last updated" line in Settings.
    var generatedDate: Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: generatedAt)
    }
}

struct School: Codable, Identifiable, Hashable {
    var id: String            // CMS alias: "hhms", "les", ...
    var name: String          // "Herbert Hoover Middle School"
    var shortName: String     // "Herbert Hoover"
    var level: String         // elementary | middle | high | academy | eelc | fdr
    var aliases: [String]
    var orgId: Int
    var host: String
    var url: String
    var sectionId: String

    /// Writing `init(from:)` below costs the free memberwise one, and the
    /// district builder needs to make these itself. Everything a
    /// built-on-the-phone district has no way of knowing defaults to empty.
    init(id: String, name: String, shortName: String = "", level: String = "",
         aliases: [String] = [], orgId: Int = 0, host: String = "",
         url: String = "", sectionId: String = "") {
        self.id = id
        self.name = name
        self.shortName = shortName.isEmpty ? name : shortName
        self.level = level
        self.aliases = aliases
        self.orgId = orgId
        self.host = host
        self.url = url
        self.sectionId = sectionId
    }

    /// Same reasoning as Fact: an empty list written as null, or a field a
    /// district simply does not have, must not throw away the whole file.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id        = try c.decode(String.self, forKey: .id)
        name      = try c.decode(String.self, forKey: .name)
        shortName = try c.decodeIfPresent(String.self, forKey: .shortName) ?? name
        level     = try c.decodeIfPresent(String.self, forKey: .level) ?? ""
        aliases   = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        orgId     = try c.decodeIfPresent(Int.self, forKey: .orgId) ?? 0
        host      = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        url       = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        sectionId = try c.decodeIfPresent(String.self, forKey: .sectionId) ?? ""
    }

    /// Everything a question might call this school, longest first so
    /// "james madison primary" is preferred over "madison".
    var matchTerms: [String] {
        var t = [name, shortName] + aliases
        t = t.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        return Array(Set(t.filter { $0.count >= 2 })).sorted { $0.count > $1.count }
    }
}

struct BellSchedule: Codable {
    var level: String
    var label: String
    var regular: TimeSpan?
    var delayed: TimeSpan?
    var early: TimeSpan?
    /// Set where each school keeps hours of its own.
    var schoolId: String? = nil
    /// When students have to be there, where that is not the first bell:
    /// "regular", "delayed" or "early" to "08:35".
    var arrive: [String: String]? = nil
    var note: String? = nil

    struct TimeSpan: Codable {
        var start: String     // "08:55"
        var end: String       // "15:30"
    }

    func span(for dayKind: DayKind) -> TimeSpan? {
        switch dayKind {
        case .delayedOpening: return delayed
        case .earlyDismissal: return early
        default:              return regular
        }
    }
}

struct CalendarEntry: Codable {
    var date: String          // inclusive start, yyyy-MM-dd
    var endDate: String       // INCLUSIVE end - ingest already un-did iCal's
                              // exclusive DTEND, so a one-day event has
                              // date == endDate.
    var title: String
    var rawTitle: String
    var kind: String          // closed | break | early_dismissal | single_session
                              // | delayed_opening | no_school_students
                              // | first_day | last_day | event
                              // | check (may be a day off; the app can't tell)
    var scope: String         // district | school
    var schoolIds: [String]
    var allDay: Bool
    var startTime: String?
    /// When school lets out that day, where the calendar prints a time.
    var endTime: String? = nil
    var url: String
    /// The kind was worked out from more than the title, and is not to be read
    /// from it again.
    var fixed: Bool? = nil
    /// Not listed: the rest of a week whose Monday says "Spring Break".
    var guess: Bool? = nil
    /// Not on the calendar at all, and that is the point: see
    /// DistrictBuilder.addGreatHolidays.
    var unlisted: Bool? = nil
    /// The first day the district's calendar no longer had it, and what it was
    /// until then. See DistrictBuilder.renew.
    var gone: String? = nil
    var was: String? = nil
    /// What to say about a day that only some schools' notes explain.
    var say: String? = nil

    /// As with School: the tolerant decoder below costs the free memberwise
    /// initialiser, and the district builder makes these itself.
    init(date: String, endDate: String, title: String, rawTitle: String,
         kind: String, scope: String, schoolIds: [String], allDay: Bool,
         startTime: String?, url: String) {
        self.date = date
        self.endDate = endDate
        self.title = title
        self.rawTitle = rawTitle
        self.kind = kind
        self.scope = scope
        self.schoolIds = schoolIds
        self.allDay = allDay
        self.startTime = startTime
        self.url = url
    }

    /// Same reasoning as Fact and School. A districtwide entry has no school
    /// ids, and an empty list is written as null.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date      = try c.decode(String.self, forKey: .date)
        endDate   = try c.decodeIfPresent(String.self, forKey: .endDate) ?? date
        title     = try c.decode(String.self, forKey: .title)
        rawTitle  = try c.decodeIfPresent(String.self, forKey: .rawTitle) ?? title
        kind      = try c.decodeIfPresent(String.self, forKey: .kind) ?? "event"
        scope     = try c.decodeIfPresent(String.self, forKey: .scope) ?? "district"
        schoolIds = try c.decodeIfPresent([String].self, forKey: .schoolIds) ?? []
        allDay    = try c.decodeIfPresent(Bool.self, forKey: .allDay) ?? true
        startTime = try c.decodeIfPresent(String.self, forKey: .startTime)
        url       = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        fixed     = try c.decodeIfPresent(Bool.self, forKey: .fixed)
        guess     = try c.decodeIfPresent(Bool.self, forKey: .guess)
        unlisted  = try c.decodeIfPresent(Bool.self, forKey: .unlisted)
        gone      = try c.decodeIfPresent(String.self, forKey: .gone)
        was       = try c.decodeIfPresent(String.self, forKey: .was)
        say       = try c.decodeIfPresent(String.self, forKey: .say)
        endTime   = try c.decodeIfPresent(String.self, forKey: .endTime)
    }
}

struct Fact: Codable, Identifiable {
    var id: String
    var title: String
    var text: String
    var url: String
    var schoolId: String
    var tags: [String]
    /// "parent" or "staff". Staff pages are kept so the app covers everything
    /// the district publishes, but they rank below parent pages.
    var audience: String?

    /// A missing or null list of tags means no tags, not a broken file.
    ///
    /// This mattered more than it looks. The information file had `"tags":
    /// null` on 148 pages - PowerShell writes an empty list that way - and
    /// the strict decoder refused the entire file over it. Not one page of
    /// the district's information loaded, and every single check in the app
    /// failed on the same line. The file is also fixed at the other end, but
    /// one bad field should never cost the whole app.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id       = try c.decode(String.self, forKey: .id)
        title    = try c.decode(String.self, forKey: .title)
        text     = try c.decode(String.self, forKey: .text)
        url      = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        schoolId = try c.decodeIfPresent(String.self, forKey: .schoolId) ?? ""
        tags     = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        audience = try c.decodeIfPresent(String.self, forKey: .audience)
    }
}

/// An operational announcement read out of the district's public live feed -
/// a weather closing, a delayed opening, an added early dismissal. These
/// outrank the published calendar, which is exactly wrong on a snow day.
struct ClosingAlert: Codable, Identifiable, Hashable {
    var id: String
    /// closed | delayed_opening | early_dismissal, or "check": it may mean no
    /// school and the app cannot tell. "open" says school is on.
    var kind: String
    var date: String          // yyyy-MM-dd, the day it affects
    var postedAt: String
    var text: String
    var author: String
    var scope: String
    /// Empty for a district-wide announcement; otherwise the only school it
    /// applies to. Lincoln losing heat must not close Woodbrook.
    var schoolId: String?
    /// Takes back something announced earlier: "open after all".
    var undo: Bool? = nil
    /// The kind and wording of what it took back, once found.
    var was: String? = nil
    var wasText: String? = nil
    /// What it would have been, had it been about every school: "elementary
    /// schools dismiss early".
    var about: String? = nil
    /// Takes something back without saying which day it was about. Counts only
    /// against something.
    var weak: Bool? = nil
    /// "Closed until further notice": over with the first day they are back.
    var ongoing: Bool? = nil
    /// "Schools will reopen on Thursday": the days before it are not days to
    /// call open, if school was closed when it went up.
    var again: Bool? = nil
    /// The whole post, when `text` is one line of it.
    var full: String? = nil
    /// When the feed was first read without it. See AlertParser.stillStanding.
    var missing: Date? = nil
    /// Whose it was when it was found, for the notification. A few seconds go
    /// by before one is sent, and another school may have been picked in them.
    /// Not saved with the rest.
    var whose: Whose? = nil

    struct Whose: Hashable {
        /// The one school it is about, or the one picked at the time.
        var school: String?
        var district: String
        var timeZone: String
        /// The id of the school picked at the time, or "".
        var picked = ""
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, date, postedAt, text, author, scope, schoolId, undo, was, wasText, about, weak, ongoing, again, full, missing
    }

    var postedDate: Date? {
        ISO8601DateFormatter().date(from: postedAt)
            ?? ISO8601DateFormatter.withFractionalSeconds.date(from: postedAt)
    }

    /// Closure outranks a delayed opening outranks a shortened day, and all
    /// three outrank a post nobody could be sure of.
    var rank: Int {
        switch kind {
        case "closed":          return 5
        case "delayed_opening": return 4
        case "early_dismissal": return 3
        case "check":           return 2
        case "open":            return 1
        default:                return 0
        }
    }

    var headline: String {
        switch kind {
        case "closed":          return "Schools closed"
        case "delayed_opening": return "Delayed opening"
        case "early_dismissal": return "Early dismissal"
        case "check":           return "Please read this announcement"
        case "open":            return "Schools open after all"
        default:                return "District announcement"
        }
    }

    /// "Schools are open" is only news when they were going to be closed.
    var isNews: Bool { kind != "open" || was != nil }
}

extension ISO8601DateFormatter {
    static let withFractionalSeconds: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// One post from a school's announcement feed that was not a closing.
///
/// The app has always read these feeds and kept only the closings - about one
/// post in twenty. The rest is the board meeting that moved, the concert, the
/// deadline: the things families forward to each other because nobody can
/// find them. They were being read and discarded.
struct Announcement: Codable {
    var id: String
    /// The day it was posted, yyyy-MM-dd.
    var date: String
    var postedAt: String
    /// One line: the first sentence, for a list.
    var title: String
    /// The post itself, trimmed.
    var text: String
    var author: String
    /// Empty for a district post, which applies to every school.
    var schoolId: String
}

/// One person on a school's published staff list.
///
/// Names, job titles and departments only. The directory feed these come from
/// also carries an email field; it is read and discarded on the way in, and
/// this type has nowhere to put it on purpose. Most Edison schools leave that
/// field blank and its high school has explicitly hidden every one of its
/// entries, so a parent who needs to email a teacher is sent to the school's
/// own page - current, and the district's to change.
struct StaffMember: Codable {
    var schoolId: String
    var name: String
    var first: String
    var last: String
    var title: String
    var department: String
}

struct Contact: Codable {
    var schoolId: String
    var phone: String
    var fax: String
    var address: String
    var phones: [String]
    var emails: [String]
    var url: String
}

// MARK: - Rules

struct Rules: Codable {
    var rulesVersion: Int
    var dateWords: [String: DateWord]
    var weekdays: [String: Int]
    var months: [String: Int]
    var breaks: [String: [String]]
    var levelWords: [String: [String]]
    var scheduleWords: [String: [String]]
    var intents: [Intent]
    var alerts: AlertRules?
    var disclaimer: String?

    /// Named days that are not on any school calendar but that people ask
    /// about anyway - "is there school on christmas eve". Month and day.
    var holidays: [String: [Int]]?

    /// Wording that means "some particular day" without naming one. If the
    /// question has one of these and no date could be worked out, saying so
    /// beats confidently answering about today.
    var dayHints: [String]?

    /// What a calendar entry means, worked out from its title. Used when the
    /// app reads a district's calendar itself rather than being handed a
    /// prepared file.
    var eventKinds: [EventKindRule]?

    /// A calendar title that says there is school that day.
    var openDay: String?

    /// Noise districts put at the front of their calendar titles -
    /// "Districtwide:", "MON - ", "8:00 am - ".
    var titlePrefixes: [String]?

    /// Questions parents ask that the monthly collection does not pick up.
    /// Optional: a rules file from before this simply has no entry.
    var parentAnswers: ParentAnswers?

    // Everything below is optional for the same reason. The rules file says
    // what each part is for.
    var movingHolidays: [String: MovingHoliday]?
    var calendarHolidays: [String: [String]]?
    /// The month a break falls in, for when it is not on the calendar.
    var breakMonths: [String: Int]?
    var shapes: Shapes?
    var eventSubjects: [EventSubject]?
    var safety: Safety?
    var languages: Languages?

    /// ["easter", days] or [month, weekday, which one, days after].
    struct MovingHoliday: Codable {
        var fromEaster: Int?
        var month = 0, weekday = 0, nth = 0, after = 0

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            if (try? c.decode(String.self)) != nil {
                fromEaster = try c.decode(Int.self)
            } else {
                month = try c.decode(Int.self)
                weekday = try c.decode(Int.self)
                nth = try c.decode(Int.self)
                after = try c.decode(Int.self)
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            if let e = fromEaster { try c.encode("easter"); try c.encode(e) }
            else { for n in [month, weekday, nth, after] { try c.encode(n) } }
        }
    }

    struct Shapes: Codable {
        var backToSchool: [String]?
        var dayTimes: String?
        var notDayTimes: String?
        var schoolList: String?
        var notHours: String?
    }

    struct EventSubject: Codable {
        var ask: String
        var titles: [String]
        var name: String
        /// The meeting is for everyone even when only one school lists it.
        var everySchool: Bool?
    }

    struct Safety: Codable {
        var not: String
        var selfHarm: Group
        var danger: Group
        var es: String

        struct Group: Codable {
            var patterns: [String]
            var raw: [String]
            var text: String
        }
    }

    struct Languages: Codable {
        var spanish: [String]
        var weak: [String]
        var english: [String]
        var es: String
        var zh: String
        var other: String
    }

    struct ParentAnswers: Codable {
        var districtId: Int
        /// Wordings that belong to the calendar or the staff list, whatever
        /// else they mention. Only a topic marked `always` may answer them.
        var ordinary: [String]?
        var topics: [Topic]

        struct Topic: Codable {
            var id: String
            var always: Bool?
            var patterns: [String]
            var not: [String]?
            /// Look up the next calendar entries with one of these words in
            /// the title, and put their dates first.
            var calendar: [String]?
            var answers: [Reply]
        }

        struct Reply: Codable {
            var schools: [String]?
            var levels: [String]?
            var text: String
            var source: String?
            var url: String?
            var more: [String]?
            var read: String?
            var until: String?
            var notPublished: Bool?
        }
    }

    struct EventKindRule: Codable {
        var kind: String
        var pattern: String
    }

    /// How to read closings out of the district's live feed. Shared verbatim
    /// with engine/Alerts.ps1 so both parsers behave identically.
    struct AlertRules: Codable {
        var feedPath: String
        var freshDays: Int
        var maxLeadDays: Int
        var kinds: [String: [String]]
        var reject: [String]
        // Patterns, and the order they are tried in. The rules file says what
        // each one is for; <names> in them are filled in from `parts`.
        var parts: [String: String]
        var strip: [String]
        var resumes: String
        var things: [String]
        var thingAt: String
        var notClosed: [String]
        var open: [String]
        var calledOff: [String]
        var maybe: String
        var someSchools: String
        var forSome: String
        var oneSchool: String
        var undated: String
        // Optional, like the rest that came later: an older rules file has none.
        var openFor: String?
        var everyone: String?
        var closingWord: String?
        var alsoClosed: String?
        var remoteWord: String?
        var makeUp: String?
        var makeUpOn: String?
        var reason: String?
        var leadIn: String?
        var program: String?
        var sheet: String?
        var correction: String?
        var changed: String?
        var openAgain: String?
        var laterBack: String?
        var moved: String?
        var hint: String?
        var thisDay: String?
        var nextDay: String?
        var undatedCheck: String?
        var undatedIf: String?
        var untilNotice: String?
        var notDay: String?
        var named: String?
        var otherDistrict: String?
        /// How far back announcements stay worth showing, and how many to
        /// keep. Optional: a rules file written before announcements existed
        /// simply has no entry, and the defaults in the three engines agree.
        var announcementDays: Int?
        var announcementCount: Int?
    }

    struct DateWord: Codable {
        var offsetDays: Int
    }

    struct Intent: Codable {
        var id: String
        var resolver: String
        var priority: Double
        /// Hard gate: at least one of these must appear in the query, or the
        /// intent scores zero however well its patterns match.
        var requireAny: [String]?
        var patterns: [String]
        var keywords: [String: Double]
    }
}

// MARK: - Engine output

enum DayKind: String {
    case weekend
    case closed
    case earlyDismissal = "early_dismissal"
    case delayedOpening = "delayed_opening"
    case regular
    /// Something in the calendar or the feed may mean no school, and the app
    /// cannot tell. It says so. A wrong "open" sends a child to a locked
    /// building.
    case check
    case unknown
}

struct Answer: Identifiable {
    let id = UUID()
    var text: String
    var intent: String
    var kind: String
    var sources: [String]
    var confidence: Double
    var schoolId: String
    var debug: Debug
    /// The announcements this answer lists, so the screen can open the whole
    /// of one.
    var posts: [Announcement] = []

    struct Debug {
        var resolver: String
        var topIntent: String
        var topScore: Double
        var dateSlot: String
        var schoolSlot: String
        var levelSlot: String
        var scheduleSlot: String
        var breakSlot: String
    }
}
