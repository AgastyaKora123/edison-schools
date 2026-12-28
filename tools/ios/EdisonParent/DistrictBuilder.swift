//
//  DistrictBuilder.swift
//  EdisonParent
//
//  Builds a district's information file on the phone, from that district's
//  own public calendar, so the app works for any district running the same
//  website software rather than only the one it shipped with.
//
//  This is the Swift twin of web/district.js. The two are kept deliberately
//  alike - same order, same names, same decisions - because when an answer
//  differs between the phone and the website, the first question is always
//  which of these two files drifted. DistrictBuilderTests replays the same
//  fixture calendar through both expectations.
//
//  What it cannot do: bell times, office phone numbers and the text of a
//  district's pages need a crawl of the website itself, which is the desktop
//  tool's job. Those come back empty, and the answer engine already says it
//  does not know rather than inventing them.
//

import Foundation

enum DistrictBuilder {

    static let api = "https://thrillshare-cmsv2.services.thrillshare.com/api/v4/o"

    /// What the app knows about a district before it reads anything.
    struct Info {
        var orgId: Int
        var name: String
        var shortName: String = ""
        var url: String = ""
        var timeZone: String = ""
    }

    struct Section {
        var id: String
        var name: String
        var slug: String
    }

    struct Event {
        var uid: String
        var summary: String
        var description: String
        var date: String        // yyyy-MM-dd
        var endDate: String     // INCLUSIVE
        var allDay: Bool
    }

    enum BuildError: LocalizedError {
        case noCalendar
        case unreadable
        case badResponse(String, Int)

        var errorDescription: String? {
            switch self {
            case .noCalendar:
                return "That district publishes no calendar."
            case .unreadable:
                return "The calendar could not be read. Try again in a moment."
            case let .badResponse(url, code):
                return "\(url) returned \(code)"
            }
        }
    }

    // MARK: - iCal

    /// RFC 5545 line unfolding: a line break followed by a space continues.
    static func unfold(_ text: String) -> String {
        text.replacingOccurrences(of: "\r?\n[ \t]", with: "", options: .regularExpression)
    }

    static func unescapeText(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        var out = s.replacingOccurrences(of: "\\n", with: "\n")
        out = out.replacingOccurrences(of: "\\N", with: "\n")
        out = out.replacingOccurrences(of: "\\,", with: ",")
        out = out.replacingOccurrences(of: "\\;", with: ";")
        out = out.replacingOccurrences(of: "\\\\", with: "\\")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct RawProp {
        var params: String
        var value: String
    }

    static func propRaw(_ body: String, _ name: String) -> RawProp? {
        let pattern = "^\(name)([^:\\r\\n]*):(.*)$"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return nil
        }
        let ns = body as NSString
        guard let m = re.firstMatch(in: body, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let params = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1))
        let value = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2))
        return RawProp(params: params,
                       value: value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func prop(_ body: String, _ name: String) -> String {
        propRaw(body, name)?.value ?? ""
    }

    struct YMD: Comparable {
        var y: Int, m: Int, d: Int
        var iso: String { String(format: "%04d-%02d-%02d", y, m, d) }
        /// The day begins here, so an event that ends here ended the day before.
        var midnight = false
        static func < (a: YMD, b: YMD) -> Bool { a.iso < b.iso }
        static func == (a: YMD, b: YMD) -> Bool { a.iso == b.iso }
    }

    /// "20261126" or "20261126T143000Z" -> YMD. Nil if unparseable. A time in
    /// UTC is the day it is in the district: 8 in the evening on the 25th in
    /// New Jersey is written as the 26th.
    static func parseIcsDate(_ v: String, timeZone: String = "America/New_York") -> YMD? {
        let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 8 else { return nil }
        let digits = Array(s.prefix(8))
        guard digits.allSatisfy({ $0.isNumber }),
              let y = Int(String(digits[0...3])),
              let mo = Int(String(digits[4...5])),
              let d = Int(String(digits[6...7])),
              (1...12).contains(mo), (1...31).contains(d) else { return nil }
        let time = Array(s.dropFirst(8))
        guard time.count >= 7, time[0] == "T", time[1...6].allSatisfy({ $0.isNumber }) else { return YMD(y: y, m: mo, d: d) }
        let hour = Int(String(time[1...2])) ?? 0, minute = Int(String(time[3...4])) ?? 0
        if time.count > 7, time[7] == "Z", let zone = TimeZone(identifier: timeZone) {
            var comps = DateComponents()
            comps.year = y; comps.month = mo; comps.day = d; comps.hour = hour; comps.minute = minute
            var there = Calendar(identifier: .gregorian)
            there.timeZone = zone
            if let at = utcCalendar.date(from: comps) {
                let c = there.dateComponents([.year, .month, .day, .hour, .minute], from: at)
                return YMD(y: c.year ?? y, m: c.month ?? mo, d: c.day ?? d, midnight: c.hour == 0 && c.minute == 0)
            }
        }
        return YMD(y: y, m: mo, d: d, midnight: hour == 0 && minute == 0)
    }

    private static let utcCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    static func addDays(_ p: YMD, _ n: Int) -> YMD {
        var comps = DateComponents()
        comps.year = p.y; comps.month = p.m; comps.day = p.d
        guard let base = utcCalendar.date(from: comps),
              let moved = utcCalendar.date(byAdding: .day, value: n, to: base) else { return p }
        let c = utcCalendar.dateComponents([.year, .month, .day], from: moved)
        return YMD(y: c.year ?? p.y, m: c.month ?? p.m, d: c.day ?? p.d)
    }

    /// Parses VEVENT blocks into plain records.
    ///
    /// The one thing worth stating twice: for an all-day event the iCalendar
    /// end date is EXCLUSIVE. A day off covering only the 26th is written
    /// DTSTART 26th, DTEND 27th. Stored as-is, every break in the app would
    /// run a day long. The end is converted to the last day actually covered,
    /// so a one-day event has the same start and end. An end at midnight is
    /// the end of the day before, too.
    static func parseIcs(_ text: String, timeZone: String = "America/New_York") -> [Event] {
        let body = unfold(text)
        var out: [Event] = []

        guard let re = try? NSRegularExpression(pattern: "BEGIN:VEVENT([\\s\\S]*?)END:VEVENT") else {
            return out
        }
        let ns = body as NSString
        for m in re.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            guard m.range(at: 1).location != NSNotFound else { continue }
            let b = ns.substring(with: m.range(at: 1))

            guard let startRaw = propRaw(b, "DTSTART") else { continue }

            let paramsSayDate = startRaw.params.range(of: "VALUE=DATE(?!-TIME)",
                                                      options: .regularExpression) != nil
            let valueIsBareDate = startRaw.value.range(of: "^\\d{8}$",
                                                       options: .regularExpression) != nil
            let allDay = paramsSayDate || valueIsBareDate

            guard let start = parseIcsDate(startRaw.value, timeZone: timeZone) else { continue }

            var end = start
            if let endRaw = propRaw(b, "DTEND"), !endRaw.value.isEmpty,
               var e = parseIcsDate(endRaw.value, timeZone: timeZone) {
                if allDay || (e.midnight && e > start) {
                    e = addDays(e, -1)
                    if e < start { e = start }
                }
                end = e
            }

            out.append(Event(uid: prop(b, "UID"),
                             summary: unescapeText(prop(b, "SUMMARY")),
                             description: unescapeText(prop(b, "DESCRIPTION")),
                             date: start.iso,
                             endDate: end.iso,
                             allDay: allDay))
        }
        return out
    }

    /// The timezone the district publishes its calendar in.
    static func icsTimeZone(_ text: String) -> String {
        guard let r = text.range(of: "TZID:[^\\r\\n;]+", options: .regularExpression) else { return "" }
        return String(text[r]).replacingOccurrences(of: "TZID:", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - What an entry means

    static let defaultKinds: [Rules.EventKindRule] = [
        .init(kind: "event", pattern: #"^(?!.*\bcancel).*(?:\b(?:hearings?|town\s+halls?|forums?|workshops?|surveys?|meetings?|committees?|task\s+force|discussion|proposed|proposal|vote\s+on)\b.*\bschools?\s+(?:closings?|closures?|consolidations?)\b|\bschools?\s+(?:closings?|closures?|consolidations?)\W+(?:\w+\s+)?(?:hearings?|town\s+halls?|forums?|surveys?|workshops?|information(?:al)?|meetings?|committees?|task\s+force|discussion|vote|proposals?)\b)"#),
        .init(kind: "check", pattern: #"\b(?:early[\s-]+(?:dismissal|release|out)|half[\s-]*day|delayed[\s-]+opening|late[\s-]+start|single\s+session|no[\s-]+school|student\s+holiday|day\s+off)\b\W*(?:(?:is|has\s+been)\s+)?(?:cancel+ed|postponed)\b|^\W*cancel+ed\W+(?:early[\s-]+(?:dismissal|release|out)|half|delayed|late[\s-]+start|single|no[\s-]+school|student\s+holiday)\b"#),
        .init(kind: "event", pattern: #"\b(?:dismissal|release|opening|start|arrival)\s+drills?\b|\b(?:athletes?|teams?)\b.{0,20}\bearly\s+(?:release|dismissal)|\bearly\s+(?:release|dismissal)\s+for\s+(?:[\w-]+\s+){0,3}(?:athletes?|teams?|meets?|games?|tournaments?|trips?)\b|\bclosed[\s-]+toed?\b|\bclosed\s+(?:session|campus|meeting|practice|rehearsal|captioning)\b|\bhalf[\s-]*day\s+(?:pre-?k|preschool|kinder\w*|programs?|camps?|field|trips?|sessions?\s+(?:for|of|with)|workshops?)\b|\bno\s+early[\s-]+(?:dismissal|release|out)\b|\bno\s+(?:late|delayed)\s+(?:start|opening|arrival)s?\b|\bno\s+half[\s-]*days?\b|\bno\s+single\s+session\b|\bno[\s-]+school\s+(?:newsletters?|suppl(?:y|ies)|nurse|board|store|lunch|pictures?|bus(?:es)?|uniforms?)\b|\bschools?\s+closed\s+to\s+(?:visitors|the\s+public)\b"#),
        .init(kind: "event", pattern: #"\b(?:early[\s-]+(?:dismissal|release)|late[\s-]+(?:start|arrival)|delayed[\s-]+opening|(?:hour|hr)\s+delay|(?:school\s+)?closings?)\s+(?:(?:permission|announcement|information|safety)\s+)?(?:schedules?\s+(?:posted|available|reminder|review)|nights?|surveys?|forms?|slips?|procedures?|polic\w+|requests?|protocols?|drills?|test|notes?|passes)\b(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)|\b(?:skating|pizza|dance|swim)\s+party\b"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed|student\s+holiday|early|late|delay\w*|half)\b).*(?:\bclosed\s+to\s+(?:the\s+)?(?:public|visitors)\b|\b(?:executive|board|work)\s+sessions?\b.*\bclosed\b|\b(?:pantry|weight\s+room|swim|pool|library|gym|store|track|cafeteria)\b.*\bclosed\b|\b(?:staff|teacher|professional)\b.*\b(?:council|committee|advisory)\b(?!.*\bno\s+students?\b))"#),
        .init(kind: "closed", pattern: #"\b(?:no[\s-]+(?:school|classes)|schools?\s+closed|students?\s+holiday|(?:winter|spring|fall|thanksgiving)\s+break)\b.*(?:\b|\W)(?:(?:half|1/2|½)[\s-]*days?|early[\s-]+(?:dismissal|release|out))\b.{0,25}\b(?:teachers?|staff|employees?|faculty|personnel|custod\w+|office)\b|\b(?:no[\s-]+(?:school|classes)|schools?\s+closed|students?\s+holiday|(?:winter|spring|fall|thanksgiving)\s+break)\b.*\b(?:teachers?|staff|employees?|faculty|personnel|offices?)\b.{0,15}(?:\b|\W)(?:(?:half|1/2|½)[\s-]*days?|early[\s-]+(?:dismissal|release|out))\b"#),
        .init(kind: "check", pattern: #"\bno[\s-]+school\s+for\s+(?:\w+\s+){0,3}(?:without|not\s+test\w*|who)\b|\bno[\s-]+school\s+(?:for\s+)?(?:9|1[0-2]|[1-8])(?:\s*(?:,|&|and)\s*(?:and\s+)?\d{1,2})+"#),
        .init(kind: "check", pattern: #"^(?!.*\bno[\s-]+early\b).*(?:\b(?:no[\s-]+school|schools?\s+closed)\b.*\b(?:half[\s-]*days?|early[\s-]+(?:dismissal|release))\b|\b(?:half[\s-]*days?|early[\s-]+(?:dismissal|release))\b.*\b(?:no[\s-]+school|schools?\s+closed)\b)"#),
        .init(kind: "check", pattern: #"^\W*(?:9|10|11)(?::[0-5]\d)?\s*(?:a\.?m\.?)?\s+(?:school\s+)?(?:start|opening|arrival)\b|\b(?:schools?|classes|students?)\s+(?:(?:day|will|to)\s+)*(?:opens?|starts?|begins?|arrives?|reports?)\s+(?:at\s+|@\s*)?(?:10|11)(?::[0-5]\d)?(?![\d:])|\b(?:schools?|classes|students?)\s+(?:(?:day|will)\s+)*(?:opens?|starts?|begins?)\s+(?:\w+\s+)?(?:hours?|minutes)\s+late\b"#),
        .init(kind: "early_dismissal", pattern: #"\bschools?\s+(?:(?:day|will)\s+)*(?:clos(?:e|es|ing)|ends?|dismiss(?:es)?|releases?|lets?\s+out)\s+(?:an?\s+|one\s+|two\s+|three\s+|[1-3]\s+)(?:hours?|hrs?)\s+early\b|\bschools?\s+(?:(?:day|will)\s+)*ends?\s+(?:at\s+|@\s*)(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])"#),
        .init(kind: "closed", pattern: #"\bno\s+(?:hay|habr[aá])\s+(?:clases?|escuela)\b|\bschools?\s+off\b(?!\s*(?:campus|site))|^\W*ski\s+week\W*$"#),
        .init(kind: "check", pattern: #"\bnon-?\s*student\s+(?:contact|work|report)\s+days?\b|^\W*(?:(?:parent|teacher|family|student|fall|spring|p/?t)[\s/&-]+)*conferences?\s+days?\W*$|\bsuspensi[oó]n\s+de\s+clases\b"#),
        .init(kind: "early_dismissal", pattern: #"\b(?:schools?(?:'s)?|classes|students)\s+(?:(?:is|are|day|will)\s+)*(?:out|ends?|let\s+out|released?)\s+(?:at\s+|@\s*)(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])|\b(?:noon|1[0-2]|1)(?::[0-5]\d)?\s*(?:p\.?m\.?)?\s+student\s+release\b"#),
        .init(kind: "delayed_opening", pattern: #"^\W*(?:delay\s+day|(?:one|two|three|[1-3])[\s-]*(?:hour|hr)\s+delay)\b|\bdelay\b\W+(?:one|two|three|[1-3])[\s-]*(?:hours?|hrs?)\b"#),
        .init(kind: "check", pattern: #"\bno[\s-]+school\s+(?:[ap]\.?m\.?)\b|\bno\s+(?:[ap]\.?m\.?)\s+(?:classes|school)\b|\bno\s+in-?\s?person\s+(?:school|classes|learning)\b|\bnon-?\s?(?:contract|pupil)\s+days?\b|\b(?:student|conference)s?\s+release\s+days?\b|\b(?:trade|curriculum)\s+days?\W*$|\bsynchronous\s+(?:learning\s+)?days?\b|^(?!.*\b(?:no[\s-]+school|closed|holiday|early|half|late|delay\w*|dismiss\w*)\b)(?!.*(?:1/2|½)).*(?:\b(?:teacher|staff|faculty|professional|classroom)s?'?s?\s+(?:workshop|learning|growth|collaboration|preparation|articulation|training|data|meeting)\s+days?|\b(?:professional|faculty|staff)\s+days?)\W*$|\bopening\s+day\s+for\s+(?:all\s+)?(?:staff|teachers|faculty)\b|\bschool(?:'s|\s+is)?\s+out\b(?=\s*(?:$|[-–—!,.(:]|for\s+(?!the\s+(?:summer|evening))))(?!\W*(?:early|at|@)\b)"#),
        .init(kind: "closed", pattern: #"^\W*off\W*$|\bno\s+schl?\b|\bnoschool\b"#),
        .init(kind: "check", pattern: #"^\W*presidents?'?s?'?\s+(?:weekend|break)\b"#),
        .init(kind: "check", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*(?:\b(?:track|golf|tennis|volleyball|(?:foot|basket|base|soft)\s?ball|soccer|wrestling|swim(?:ming)?|bowling|lacrosse|hockey|cross\s+country|cheer(?:leading)?|gymnastics|powerlifting|rodeo|ffa|fccla|fbla|deca|hosa|uil|robotics|band|choir|orchestra|jv|varsity|sectionals?|regionals?|state\s+(?:finals|meet|tournament)|scholastic\s+bowl|quiz\s+bowl|field\s+trip)\b.*\b(?:early[\s-]+(?:dismissal|release|out)|releas\w*|dismiss\w*)\b|\b(?:early[\s-]+(?:dismissal|release|out)|releas\w*|dismiss\w*)\b.*\b(?:track|golf|tennis|volleyball|(?:foot|basket|base|soft)\s?ball|soccer|wrestling|swim(?:ming)?|bowling|lacrosse|hockey|cross\s+country|cheer(?:leading)?|gymnastics|powerlifting|rodeo|ffa|fccla|fbla|deca|hosa|uil|robotics|band|choir|orchestra|jv|varsity|sectionals?|regionals?|state\s+(?:finals|meet|tournament)|scholastic\s+bowl|quiz\s+bowl|field\s+trip)\b)"#),
        .init(kind: "delayed_opening", pattern: #"delayed[\s-]+opening|late[\s-]+(?:start|arrival|opening)|delayed\s+start|\b(?:[1-3]|one|two|three)[\s-]*(?:hour|hr)s?[\s-]+(?:delay|late)|\b(?:30|45|60|90|120)[\s-]*min(?:ute)?s?[\s-]+(?:delay|late)"#),
        .init(kind: "early_dismissal", pattern: #"early[\s-]+dismissal|early[\s-]+release|\b(?:minimum|abbreviated|shortened)\s+(?:school\s+)?days?\b|\bearly[\s-]+out\b|\bhalf[\s-]*days?\b|(?:\b1/2|½)[\s-]*day|\bnoon\s+(?:dismissal|release)\b|\bstudents?\s+(?:are\s+|will\s+be\s+)?dismissed\s*(?:@|at)\s*(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])|\b(?:dismiss|releas)\w*\s+(?:\w+\s+){0,3}early\b|\bschools?\s+(?:(?:is|are|will\s+be)\s+)?clos(?:e|es|ed|ing)\s+(?:early\b|at\s+(?:noon|1[0-2]|[1-3])(?!\d))|\bearly\s+closing\b|\b(?:1[0-2]|noon|1)(?::[0-5]\d)?\s*(?:[ap]\.?m\.?)?\s*(?:pm\s+)?(?:dismissal|release)\b|\b(?:dismiss(?:al|es|ed)?|release[ds]?)\s+at\s+(?:noon|1[0-2]|1)(?::[0-5]\d)?(?![\d:])|\b(?:dismissal|release)\s*(?:[-:@]\s*)?(?:noon|1[0-2]:[0-5]\d|1:[0-5]\d)(?!\d)|\b(?:schools?|students?)\s+(?:(?:is|are|get|gets|let|lets)\s+)?out\s+early\b"#),
        .init(kind: "single_session", pattern: #"single\s+session"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:(?:returns?|returning|resumes?|re-?opens?|back|first\s+day)\b[^,;(]*\b(?:after|from|following)|before)\s+(?:\w+\s+){0,2}(?:break|recess|vacation|holidays?)\b"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*(?:\b(?:break|recess|vacation)\s+(?:camps?|clubs?|programs?|reading|packets?|trips?|clinics?|practices?|duty|hours|bible|fitness)\b|\b(?:break|recess|vacation)\b(?!\s*(?:begins?|starts?|ends?)\b)(?:[^,;:(/]{0,25}?\b(?:concerts?|part(?:y|ies)|assembl(?:y|ies)|spirit|pajamas?|pj|sing\W?(?:a\W?long)?|tournaments?)|[^,;:(/–-]{0,25}?\b(?:kick\W?off|homework|grades|meetings?|bash|celebrations?|dances?|rocks|requests?|deadline|carnival|movies?|bingo|social|fundraisers?|challenge|performances?|recitals?|luncheons?|breakfasts?|countdowns?|dress\w*|send\W?offs?|hats?|treats?|giveaways?|themes?|crafts?|contests?|raffle|drives?|workshops?|showcase|stor(?:y|ies)|projects?|assignments?|study|tutoring|intensives?))\b|\b(?:at|during|extra|longer|bonus)\s+recess\b|\brecess\s+(?:with|monitors?|volunteers?|duty|buddies|games?|coach)\b|\bbrain\s+breaks?\b|\bpre-?\s?(?:\w+\s+)?(?:break|recess|vacation)\b|\bbreak\s*danc|\bbreak\s+(?:the|a|an)\b|\b(?:indoor|outdoor|lunch|coffee)\s+(?:and\s+)?(?:break|recess)\b)"#),
        .init(kind: "check", pattern: #"^\W*(?:county\s+|state\s+)?fair\s+holiday\b"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\bstudent).*(?:\bholidays?\b.*\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b|\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b.*\bholidays?\b|\bhappy\s+holidays|\bholidays?\s+around\b)"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\b(?:spring|winter|fall|summer|thanksgiving|christmas|holidays?|easter|february|april|mid-?\s?winter|students?|district)\b).*\b(?:reward|pbis|incentive|popcorn|earned|earn|golden|glow|bubble|class|grade|party|positive|behavior|attendance|snack|principal'?s?|weather|water|bathroom|sensory|movement|coffee|study|commercial|lucky|big|structured|active|playworks|equipment)\b.*\b(?:recess|break|vacation)\b"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\b(?:dismiss\w*|release\w*|closed|closes|off|out|last\s+day)\b).*\b(?:break|recess|vacation)\b.*\b(?:food|meals?|box(?:es)?|child\s?care|day\s?care|sign\W?ups?|registration|turn\W?in|pick\W?up|chromebooks?|devices?|materials|report\s+cards?|go(?:es)?\s+home|sent\s+home|beach\s+day|fun\s+day|calendar|bags?|backpacks?|donations?|collection|orders?|library|books?|open\s+gym|practice|conditioning|weights|lessons?|tutorials?|academy|trip)\b"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\b(?:dismiss\w*|release\w*|closed|closes|off|out|last\s+day)\b).*\b(?:food|meals?|box(?:es)?|child\s?care|day\s?care|sign\W?ups?|registration|turn\W?in|pick\W?up|chromebooks?|devices?|report\s+cards?|go(?:es)?\s+home|sent\s+home|beach\s+day|fun\s+day|backpacks?|donations?|collection|orders?|open\s+gym|practice|conditioning)\b.*\b(?:break|recess|vacation)\b"#),
        .init(kind: "break", pattern: #"^(?=.*\b(?:recess|break|vacation)\b)(?!.*\b(?:boards?|varsity|jv|guides?|drives?|approv\w*|discuss\w*|pictures?|sports?|\w*ball|soccer|golf|track|tennis|wrestling|band|choir|clubs?|pto|pta|forms?|camps?|dismiss\w*)\b)(?:[a-z'.&]+\s+){0,2}?(?:[^a-z0-9]*(?:at|fair|not|in|session|on|off|out|for|of|and|the|a|to|thru|through|from|is|are|be|will|all|our|begins?|beginning|starts?|starting|ends?|ending|first|last|day|days|week|long|weekend|school|schools|district|districtwide|wide|division|campus|campuses|offices?|buildings?|closed|classes|students?|staff|teachers?|faculty|employees?|\d+|\d+(?:st|nd|rd|th)|jan\w*|feb\w*|mar(?:ch)?|apr\w*|may|june?|july?|aug\w*|sept?\w*|oct\w*|nov\w*|dec\w*|mon\w*|tues?\w*|wed\w*|thu\w*|fri\w*|spring|winter|fall|autumn|summer|mid|midwinter|thanksgiving|christmas|holidays?|easter|passover|new|years?|year's|president'?s?|presidents'|good|memorial|labor|columbus|mlk|martin|luther|king|jr|birthday|teachers'|convention|student|semester|quarter|trimester|recess|break|vacation|observed|isd|cisd|usd|noon|dismissal|early|release|half|k|public|county|city|township|central|unified|independent)(?![a-z0-9]))+[^a-z0-9]*$|^(?=.*\b(?:recess|break|vacation)\b).*\b(?:no[\s-]+school|schools?\s+closed)\b"#),
        .init(kind: "check", pattern: #"\b(?:recess|break|vacation)\b"#),
        .init(kind: "check", pattern: #"\bno[\s-]+school\W+(?:for\s+)?(?:pre-?k|preschool|kinder\w*|grades?|(?:elementary|middle|high)\s+schools?|\d+(?:st|nd|rd|th)\s+grade)\b|\bno\s+(?:pre-?k|preschool|kindergarten)\b|\b(?:early\s+childhood|pre-?k|preschool|kindergarten)\b\W{0,3}no[\s-]+(?:school|classes)\b|\bhead\s+start\b.*\bno[\s-]+(?:school|classes)\b|\bno[\s-]+(?:school|classes)\b.*\bhead\s+start\b"#),
        .init(kind: "closed", pattern: #"\b(?:students?\s*(?:/|&|and|,)\s*(?:teacher|staff|faculty|employee)s?'?s?|(?:teacher|staff|faculty|employee)s?'?s?\s*(?:/|&|and|,)\s*students?)\s+holidays?\b(?=\s*(?:$|[-–—:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no[\s-]+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:staff|teachers?|faculty)\b.*\b(?:development|in-?service)\b.*\b(?:committee|meetings?)\b"#),
        .init(kind: "check", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:staff\s+development|in-?service)\b(?!\s+days?\b).*\d:\d\d"#),
        .init(kind: "event", pattern: #"^\W*(?:adult|community|driver'?s?'?|night|evening|saturday|sunday|religious|summer)\s+(?:ed(?:ucation)?|school|classes)\b.{0,8}\bno[\s-]+(?:school|classes)\b"#),
        .init(kind: "check", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:(?:before|after)\b.{0,20}\b(?:care|programs?|school)|ymca|child\s?care|day\s?care|latchkey|extended\s+(?:day|care))\b.*\bclosed\b"#),
        .init(kind: "check", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\bschools?\b(?!\s+office)).*\boffices?\s*[-–—:]\s*closed\b"#),
        .init(kind: "no_school_students", pattern: #"no[\s-]+school\s+for\s+students|students?\s+do\s+not\s+report|staff\s+(only|development|in-?service)|professional\s+development\s+day|\bno\s+students?\b|\b(?:student|pupil)[\s-]*free\s+day|\bnon-?\s*(?:student|instructional|attendance|school)\s+day|\bstudents?\s+(?:day\s+)?off\b(?![\s-]*(?:campus|site))|\bstudents?\s+holidays?\b(?=\s*(?:$|[-–—:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no[\s-]+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))|\b(?:teacher|staff|faculty|employee)s?'?s?\s+(?:only\s+)?(?:work\s*days?|planning\s+days?|prep(?:aration)?\s+days?|in-?service)\b|\bin-?service\s+days?\b|\b(?:schools?|classes|students?)\s+(?:(?:is|are|will\s+be)\s+)?not\s+in\s+(?:session|attendance|school)\b"#),
        .init(kind: "event", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b).*\b(?:library|libraries|registration|enrollment|applications?|store|shop|pool|gym|gymnasium|playground|field|track|courts?|stadium|parking|lot|cafeteria|kitchen|clinic|window|portal|survey|lottery|sign-?ups?|sales?|nominations?|voting|polls?|orders?|road|street|entrance|theater|auditorium|center|museum)\b.*\bclos(?:ed|es|ing)\b"#),
        .init(kind: "check", pattern: #"^(?!.*\b(?:no[\s-]+school|schools?\s+closed)\b)(?!.*\bschools?\b).*\boffices?\s+(?:(?:is|are|will\s+be)\s+)?closed\b"#),
        .init(kind: "closed", pattern: #"schools?(?:\s*(?:,|and|&|/)\s*(?:(?:all|district|administrative)\s+)*(?:offices?|buildings?|facilities))*\s+(?:(?:is|are|will\s+be)\s+)?clos(?:ed|ing|ure)|no[\s-]+(?:school|classes)\b|\b(?:schools?|classes)\s+(?:(?:is|are)\s+)?cancel+ed|(?:^|[-–—:,;(*!/&]\s*|\b(?:day|holiday|all|district(?:wide)?|buildings?|campus(?:es)?|elementary|middle|high|academy|is|are|be|friday|monday)\s+)closed\b|\bholidays?\b(?=\s*(?:$|[-–—:;,/()|&*.!]|for\s+(?:students?|staff|all|teachers?|everyone)\b|observ|no[\s-]+school|schools?\s+closed|begins?\b|starts?\b|weekend\b))"#),
        .init(kind: "last_day", pattern: #"\blast\s+(?:student\s+)?day\s+(?:of\s+(?:the\s+)?(?:school|classes)|for\s+(?:all\s+)?students)\b|\bstudents?'?\s+last\s+day\b|\blast\s+student\s+day\b|\bschool\s+(?:year\s+)?ends\b(?!\s*(?:at|@))"#),
        .init(kind: "first_day", pattern: #"first\s+day\s+(?:of\s+(?:school|classes)|for\s+(?:all\s+)?students)\b|\bschools?\s+opens?\s+for\s+(?:all\s+)?(?:students|the\s+(?:school\s+)?year)\b|\bfirst\s+(?:student\s+)?day\s+(?:of\s+the\s+school|of\s+school)\b|\bstudents?'?\s+first\s+day\b|\bfirst\s+student\s+day\b|\b(?:school|classes)\s+(?:year\s+)?(?:begins?|starts?)\b(?!\s+(?:at|late|after|early|on\s+time))|\b1st\s+(?:student\s+)?day\s+(?:of\s+(?:school|classes)|for\s+(?:all\s+)?students)\b|^\W*schools?\s+opens\W*$|\bopening\s+day\s+(?:for|of)\s+(?:all\s+)?(?:students|school)\b|^\W*(?:all\s+)?students?\s+report(?:\s+to\s+school)?\W*$"#),
        .init(kind: "check", pattern: #"^(?!.*\b(?:pictures?|photos?|test\w*|exams?|games?|meets?|field|retakes?|immuniz\w*|vaccin\w*|hearing|vision|assessments?|schools?\s+open|in\s+session|regular|full|staar|njsla|sbac|state|act|sat|psat)\b).*\bmake[\s-]*up\s+days?\b"#),
        .init(kind: "check", pattern: #"^(?!.*\bstudents?\b).*\b(?:teachers?|staff|faculty)\s+(?:only\s+)?(?:returns?|reports?|back)\b|\bholidays?\b|\bdismissal\b|\bclos(?:ed|ure)\b|\bday\s+off\b|\bp\.?d\.?\s+day\b|^\W*p\.?d\.?\W*$|\bprofessional\s+(?:development|learning)\b|\bin-?service\b|\bwork\s*days?\b|\b(?:records?|grading|planning|institute|comp(?:ensation)?|exchange|flex|furlough)\s+days?\b|\b(?:parent|teacher)\S*\s+conference\s+days?\b|\bnjea\b|\bteachers?'?\s+convention\b|\b(?:remote|virtual|distance|digital|asynchronous)[\s-]+(?:learning|instruction)[\s-]+days?\b|\b(?:remote|virtual|distance|asynchronous)\s+(?:learning|instruction|days?)\b|\bannual\s+leave\b|\b(?:s\.?i\.?p\.?|school\s+improvement)\s+(?:half\s+)?days?\b|\be-?learning\b|\bsuperintendent'?s?'?\s+conference\s+days?\b|\bact\s+80\b|\b(?:day|friday)\s+after\s+thanksgiving\s*$|\bintersession\b|\bprofessional\s+days?\b|\b(?:staff|teacher|faculty)\s+p\.?d\b|\b(?:cyber|flexible\s+instruction(?:al)?|f\.?i\.?d\.?|rating)\s+days?\b|\b(?:flexible|remote|cyber)\s+instruction\b|\bno\s+(?:pre-?k|k|\d+(?:st|nd|rd|th))\s+(?:grade\s+)?(?:classes|school)\b|(?:^|[-–—:]\s*)mardi\s+gras(?:\s+(?:day|holiday))?\s*$|\b(?:teachers?'?s?|county|regional)\s+institute\b|\b(?:a\.?m\.?i\.?|n\.?t\.?i\.?)\s+days?\b|^\W*(?:county\s+|state\s+)?fair\s+day\b|\b(?:mlk|m\.l\.k\.|martin\s+luther\s+king(?:,?\s+jr\.?)?|president'?s?'?|veterans?'?s?|labor|memorial|columbus)\s+day\s+observ\w+\b|\bstudents?\s+(?:do|will|are|should)\s+not\s+(?:attend|report|come|required)\b|\bstudents?\s+(?:are\s+)?dismissed\b|\bhalf[\s-]*day\s+sessions?\b"#),
        .init(kind: "check", pattern: #"\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\b.{0,25}\bmake[\s-]*up\b|\bmake[\s-]*up\b.{0,25}\b(?:emergency|snow|weather|inclement|storm|hurricane|calamity)\b|\b(?:snow|weather|storm|hurricane|calamity)\s+days?\b(?!.*\b(?:concerts?|part(?:y|ies)|shop(?:pe|ping)?|stores?|shows?|programs?|performances?|parades?|luncheons?|lunch|dinners?|breakfasts?|brunch|dances?|assembl(?:y|ies)|recitals?|sing\W?(?:a\W?long)?|crafts?|bazaar|market|fairs?|festival|drives?|sales?|grams?|gifts?|cards?|spirit|pajamas?|pj|sweaters?|hats?|attire|themed?|dress|wear|stor(?:y|ies)|storytime|movies?|nights?|trips?|choir|chorus|band|orchestra|plays?|musical|cookies?|bake|food|feasts?|toys?|doors?|decorat\w*|contests?|greetings?|celebrations?|social|mixer|tournaments?|classic|games?|fundraisers?|raffle|pictures?|photos?|boutique|open\s+house|meetings?|workshops?|camps?)\b)"#),
        .init(kind: "check", pattern: #"(?:^|[-–—:]\s*)(?:labor\s+day|columbus\s+day|indigenous\s+peoples?'?s?\s+day|veterans?'?s?\s+day|thanksgiving(?:\s+day)?|christmas(?:\s+(?:day|eve))?|new\s+year'?s?'?(?:\s+(?:day|eve))?|(?:(?:the\s+)?(?:rev(?:erend|\.)?\s+)?dr\.?\s+)?martin\s+luther\s+king(?:,?\s+jr\.?)?(?:'s)?(?:\s+(?:day|birthday))?|m\.?\s?l\.?\s?k(?:ing\b|\.?)(?:,?\s+jr\.?)?(?:'s)?(?:\s+(?:day|birthday))?|president'?s?'?\s+day|washington'?s\s+birthday|good\s+friday|easter\s+monday|memorial\s+day|juneteenth|independence\s+day|rosh\s+hashan?ah?|yom\s+kippur|eid(?:[\s-]+(?:al|ul)[\s-]+\w+)?|diwali|lunar\s+new\s+year|passover|election\s+day|c[eé]sar\s+ch[aá]vez\s+day|lincoln'?s\s+birthday|patriots'?\s+day|nevada\s+day|(?:casimir\s+)?pulaski\s+day)(?:\s*(?:/|&|and|-|–)\s*(?:labor\s+day|columbus\s+day|indigenous\s+peoples?'?s?\s+day|veterans?'?s?\s+day|thanksgiving(?:\s+day)?|christmas(?:\s+(?:day|eve))?|new\s+year'?s?'?(?:\s+(?:day|eve))?|(?:(?:the\s+)?(?:rev(?:erend|\.)?\s+)?dr\.?\s+)?martin\s+luther\s+king(?:,?\s+jr\.?)?(?:'s)?(?:\s+(?:day|birthday))?|m\.?\s?l\.?\s?k(?:ing\b|\.?)(?:,?\s+jr\.?)?(?:'s)?(?:\s+(?:day|birthday))?|president'?s?'?\s+day|washington'?s\s+birthday|good\s+friday|easter\s+monday|memorial\s+day|juneteenth|independence\s+day|rosh\s+hashan?ah?|yom\s+kippur|eid(?:[\s-]+(?:al|ul)[\s-]+\w+)?|diwali|lunar\s+new\s+year|passover|election\s+day|c[eé]sar\s+ch[aá]vez\s+day|lincoln'?s\s+birthday|patriots'?\s+day|nevada\s+day|(?:casimir\s+)?pulaski\s+day))?(?:\s*\(?\s*observed\s*\)?)?\s*$"#)
    ]

    /// What a calendar entry means - decided from its title and nothing else.
    ///
    /// The description used to count too, and it cost a real wrong answer.
    /// Clarksville's theatre evening came with a description that was a slab
    /// of pasted Word markup; buried in the stylesheet was "page-break",
    /// which matched the rule for a school break. The app would have told a
    /// parent their child had the day off to watch a play.
    ///
    /// Descriptions are whatever somebody pasted in. The title is the entry.
    /// Missing a closing that was only ever mentioned in a description is a
    /// miss; inventing one is a parent keeping a child at home.
    static func eventKind(_ rules: Rules?, _ summary: String) -> String {
        let list = rules?.eventKinds?.isEmpty == false ? rules!.eventKinds! : defaultKinds
        let hay = summary.lowercased()
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
        for r in list where hay.range(of: r.pattern, options: .regularExpression) != nil {
            return r.kind
        }
        return "event"
    }

    static func cleanTitle(_ rules: Rules?, _ summary: String) -> String {
        var s = summary
        for p in rules?.titlePrefixes ?? [] {
            s = s.replacingOccurrences(of: p, with: "",
                                       options: [.regularExpression, .caseInsensitive])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Ids and names

    static func slug(_ s: String) -> String {
        let lowered = s.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .replacingOccurrences(of: "^-|-$", with: "", options: .regularExpression)
        return String(lowered.prefix(40))
    }

    /// A district names its calendars for its own staff: "BHS Events",
    /// "Lincoln Elementary Calendar". The trailing word is noise on a list of
    /// schools a parent is picking from.
    static func cleanSectionName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "\\s*[-–—]?\\s*\\b(events?|calendar|activities|athletics?)\\s*$",
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? name.trimmingCharacters(in: .whitespaces) : cleaned
    }

    /// A guess at what kind of school this is, from its name alone.
    ///
    /// Only used for a district whose pages nobody has read. It is a guess
    /// and it is treated as one: nothing that matters hangs off it, because a
    /// district read this way has no bell times to attach to a level anyway.
    static func guessLevel(_ name: String) -> String {
        let raw = cleanSectionName(name)
        let n = raw.lowercased()
        func has(_ p: String) -> Bool { n.range(of: p, options: .regularExpression) != nil }

        if has("pre-?k|preschool|early (learning|childhood)|kindergarten") { return "preschool" }
        if has("\\bhigh\\b|senior\\b") { return "high" }
        if has("\\bmiddle\\b|junior|\\bjr\\b|intermediate") { return "middle" }
        if has("\\belementary\\b|primary") { return "elementary" }

        // Districts abbreviate their own schools and expect parents to know:
        // BHS, BMS, BES. The initial is the town; the rest is the level.
        let letters = raw.replacingOccurrences(of: "[^A-Za-z]", with: "", options: .regularExpression)
        if let r = letters.range(of: "^[A-Z]{1,4}(HS|MS|ES|JHS|JH)$", options: .regularExpression),
           r.lowerBound == letters.startIndex {
            if letters.hasSuffix("HS") && !letters.hasSuffix("JHS") { return "high" }
            if letters.hasSuffix("MS") || letters.hasSuffix("JHS") || letters.hasSuffix("JH") { return "middle" }
            if letters.hasSuffix("ES") { return "elementary" }
        }
        return ""
    }

    /// Which section is the whole district rather than one school.
    ///
    /// Some call it "District", some after themselves: "Robinson ISD",
    /// "Robinson Schools", "RISD". Read as a school, its holidays would be that
    /// "school's" alone.
    static func isDistrictSection(_ name: String, _ districtName: String = "") -> Bool {
        func plain(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "[^a-z0-9 ]+", with: " ", options: .regularExpression)
        }
        func tidy(_ s: String) -> String {
            s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        func has(_ s: String, _ p: String) -> Bool { s.range(of: p, options: .regularExpression) != nil }
        // "District Athletics": a team's early release is not everybody's.
        if has(name.lowercased(), #"\b(athletics?|sports?)\b"#) { return false }
        if has(name.lowercased(), #"^\s*(parish|county|system|corporation|township|town|city|borough)([ -]?wide)?(\s+(school|schools|academic|master))?\s+calendar\s*$"#) { return true }
        let n = tidy(plain(cleanSectionName(name))
            .replacingOccurrences(of: #"\b20\d\d( (20)?\d\d)?\b"#, with: " ", options: .regularExpression))
        if !has(n, #"\b(elementary|middle|high|academy|primary|intermediate|preschool|pre k|kindergarten|sports?|athletics?|board|pt[oa])\b"#) {
            let full = tidy(plain(districtName))
            if has(n, #"\b(c?isd|usd|unified|public schools|school (system|department)|(county|city|township|area|community|consolidated|independent) schools)\b"#) { return true }
            if !n.isEmpty, !full.isEmpty,
               n == full || (full.hasPrefix(n + " ")
                             && has(String(full.dropFirst(n.count + 1)),
                                    #"^((public|independent|unified|community|consolidated|city|county|township|area|central) )*(schools?|isd|cisd|usd|csd|sd)\b"#)) { return true }
            if !full.isEmpty, has(n, #"\bschools$"#),
               full.hasPrefix(n.replacingOccurrences(of: " schools$", with: "", options: .regularExpression)) { return true }
            if n.count > 2, !has(n, "^[a-z]{1,4}(hs|ms|es|jh|jhs)$"), n == full.split(separator: " ").map({ String($0.prefix(1)) }).joined() { return true }
            if has(n, #"^((academic|student|school|master|general|important|key|all|family)( year)?( (dates|days))?|dates to remember|(days off|no school( days?)?|(school )?(holidays?|breaks?))( (and )?(days off|no school( days?)?|holidays?|breaks?))*|(news|district|school)( and)? events?|all campuses|(school )?(closings?|closures?|delays?)( (and|or) (closings?|closures?|delays?))?|central office|administration)?$"#) { return true }
        }
        return name.range(of: "\\b(district|districtwide|all schools|division)\\b",
                          options: [.regularExpression, .caseInsensitive]) != nil
            || name.range(of: "^\\s*(events|calendar|main|(school\\s+)?holidays?|no\\s+school)(\\s+calendar)?\\s*$",
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A calendar that belongs to no school: "Athletic", "PTO Calendar",
    /// "Food Services". Its dates are still read, but a parent should not be
    /// offered it as somewhere their child goes.
    static func isNotSchool(_ name: String) -> Bool {
        name.range(of: #"\b(athletics?|sports?)(\s+(calendar|events?|schedule))?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil || cleanSectionName(name).range(
            of: #"^(district\s+)?(athletics?|sports?|(foot|basket|base|soft|volley)ball|soccer|wrestling|curriculum|board meetings?|(board )?agendas?|fine arts|(the )?arts|music|band|choir|theat(er|re)|drama|clubs?|activities|student activities|p\.?t\.?[aos]\.?|parents?|boosters?|board( of (education|trustees))?|school board|transportation|bus(es)?|food services?|nutrition( services)?|cafeteria|menus?|lunch|technology|human resources|staff|professional development|special (education|services)|student services|counsel(l)?ing|librar(y|ies)|community( education)?|testing|assessments?|holidays?|no school)$"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "Elementary Schools", "High Schools": a calendar for one level, and not
    /// a school.
    static func isGroup(_ name: String) -> Bool {
        cleanSectionName(name).range(of: #"^(all )?(elementary|middle|high|secondary|primary|intermediate)( and (elementary|middle|high))? schools$"#,
                                     options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Raised when what a saved copy says would come out differently if it were
    /// read again. A copy from an older reader is replaced as soon as there is
    /// a connection, whatever its age. As READER in web/district.js.
    static let reader = 2

    /// A whole calendar, not the first half of one or somebody's sign-in page.
    static func isWhole(_ text: String) -> Bool {
        text.contains("BEGIN:VCALENDAR")
            && text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("END:VCALENDAR")
    }

    // MARK: - Fetching

    private static func get(_ url: String) async throws -> Data {
        guard let u = URL(string: url) else { throw BuildError.badResponse(url, 0) }
        var req = URLRequest(url: u)
        req.cachePolicy = .reloadRevalidatingCacheData
        req.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw BuildError.badResponse(url, code) }
        return data
    }

    /// The district's calendar sections. One per school, plus a districtwide one.
    static func fetchSections(orgId: Int) async throws -> [Section] {
        // page_no far past the end: the sections come back in the summary,
        // and the twenty events we would otherwise download do not.
        let data = try await get("\(api)/\(orgId)/cms/events?page_no=9999")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = root["meta"] as? [String: Any],
              let raw = meta["sections"] as? [[String: Any]] else { return [] }

        return raw.compactMap { s in
            let name = (s["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            let id: String
            if let n = s["id"] as? Int { id = String(n) }
            else if let t = s["id"] as? String { id = t }
            else { return nil }
            return Section(id: id, name: name, slug: s["slug"] as? String ?? "")
        }
    }

    // MARK: - Build

    /// Builds the same shape of information file the bundled district uses,
    /// so the answer engine cannot tell the difference.
    static func build(info: Info,
                      rules: Rules?,
                      onStep: @escaping (String) -> Void = { _ in }) async throws -> KnowledgePack {

        onStep("Finding the schools")
        let sections = try await fetchSections(orgId: info.orgId)
        guard !sections.isEmpty else { throw BuildError.noCalendar }

        let districtSections = sections.filter { isDistrictSection($0.name, info.name) }
        let schoolSections = sections.filter { !isDistrictSection($0.name, info.name) }

        let schools: [School] = schoolSections.filter { !isNotSchool($0.name) && !isGroup($0.name) }.map { s in
            let label = cleanSectionName(s.name)
            var aliases = [label.lowercased()]
            if s.name.lowercased() != label.lowercased() { aliases.append(s.name.lowercased()) }
            return School(id: slug(s.name),
                          name: label,
                          shortName: label,
                          level: guessLevel(s.name),
                          aliases: aliases,
                          sectionId: s.id)
        }

        // One request per calendar: the district's own first, then each
        // school's. A few at a time rather than all at once - a large
        // district has a hundred schools, and a hundred simultaneous requests
        // is both rude to a service that costs nobody anything to use and
        // liable to be throttled by the phone itself.
        onStep("Reading the calendar")
        let wanted = districtSections + schoolSections
        var feeds: [(section: Section, text: String)] = []
        let atOnce = 6

        var i = 0
        while i < wanted.count {
            let batch = Array(wanted[i..<min(i + atOnce, wanted.count)])
            let got = await withTaskGroup(of: (Section, String).self) { group -> [(Section, String)] in
                for s in batch {
                    group.addTask {
                        // Twice, because a day off missing from here is a
                        // wrong "open" later.
                        for _ in 0..<2 {
                            if let d = try? await get("\(api)/\(info.orgId)/cms/events/generate_ical?section_ids=\(s.id)"),
                               let t = String(data: d, encoding: .utf8), isWhole(t) { return (s, t) }
                        }
                        return (s, "")
                    }
                }
                var acc: [(Section, String)] = []
                for await r in group { acc.append(r) }
                return acc
            }
            feeds.append(contentsOf: got.map { (section: $0.0, text: $0.1) })
            i += atOnce
            if wanted.count > atOnce {
                onStep("Reading the calendar (\(min(i, wanted.count)) of \(wanted.count))")
            }
        }

        // Without the district's own calendar every day off it lists would be
        // answered "open". One school's is worth going on without: that
        // school's days are then not known, and it is asked again next time.
        if feeds.allSatisfy({ $0.text.isEmpty })
            || feeds.contains(where: { $0.text.isEmpty && isDistrictSection($0.section.name, info.name) }) {
            throw BuildError.unreadable
        }
        return assemble(info: info, rules: rules, schools: schools, feeds: feeds)
    }

    /// The phone's own zone, for a district that does not say: it is probably
    /// near.
    static func nearbyZone(_ here: String = TimeZone.current.identifier) -> String {
        here.range(of: "^(America|US)/|^Pacific/Honolulu$", options: .regularExpression) != nil ? here : "America/New_York"
    }

    /// "Early Dismissal - Elementary", "No School for Grades 9-12": not
    /// everybody's.
    static func forSome(_ title: String, _ districtWide: Bool, names: String? = nil) -> Bool {
        let t = title.lowercased().replacingOccurrences(of: "[\u{2018}\u{2019}]", with: "'", options: .regularExpression)
        func has(_ p: String) -> Bool { t.range(of: p, options: .regularExpression) != nil }
        if districtWide, let names, has(names) { return true }
        if has(#"\b(all (schools|students|grades)|district ?-?wide|k ?(-|to|through) ?12|p(re-?)?k ?(-|to|through) ?12)\b"#)
            || has(#"elementary.*middle.*high"#) { return false }
        if has(#"\b(seniors?|juniors?(?! high)|sophomores?|freshm[ae]n|p(re-?)?k|[34] ?k|t-?k|ec(s?e)?|early childhood|head start|preschool\w*|kinder(garten\w*)?|transitional k|gr(ades?|\.)? ?(k|\d)[\w-]*|k ?(-|\u2013|to|through) ?\d|(for|only) \d+(st|nd|rd|th))\b|\b\d+(st|nd|rd|th)( ?(&|and|,|-) ?\d+(st|nd|rd|th))* grades?\b"#) {
            return !has(#"\b(first|last) (student )?day\b"#)
        }
        // "No School - ES", "No School Elem", "No School (6-12)", "HS Late Start"
        if districtWide, has(#"\b(es|ms|hs|elem|jh|jhs|shs)\b|\((k|pre-?k|[1-9]) ?(-|\u2013) ?(5|6|8|12|[1-9])\)"#) {
            return !has(#"\((k|pre-?k) ?(-|\u2013) ?12\)"#)
        }
        guard districtWide else { return false }
        if has(#"\b(elementary|middle|high|primary|intermediate|secondary)\b"#) { return true }
        // "No School K", "Late Start 9-12", "No School - 9th, 10th, 12th". Not
        // "March 9-12", or "from 9-12".
        if !has(#"\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.? \d|\d[/:]\d|\d ?(am|pm|a\.m|p\.m)\b"#),
           has(#"\bschool k$|(^|[\s(,:-])(k|[1-9]) ?[-\u2013] ?(5|6|7|8|12)(?![\d-])|\b\d+(st|nd|rd|th)( ?(,|&|and|/|-) ?(and )?\d+(st|nd|rd|th))+"#) { return true }
        // "RHS Homecoming - Early Release": the town's initial, then the level.
        let caps = title.range(of: "[a-z]", options: .regularExpression) == nil
        return title.range(of: caps ? #"\b(?!YES\b)[A-Z]{1,2}(HS|MS|ES|JHS)\b"# : #"\b(?!YES\b)[A-Z]{1,3}(HS|MS|ES|JHS|JH)\b"#, options: .regularExpression) != nil
    }

    /// Finds one of the district's schools in a title: "Lincoln School Closed -
    /// Polling Place".
    static func schoolNames(_ schools: [School], _ districtName: String) -> String? {
        let common = #"^(the|of|at|and|school|schools|district|public|township|city|county|high|middle|elementary|primary|intermediate|junior|senior|academy|preschool|early|learning|childhood|center|campus|north|south|east|west|new|day|spring|summer|winter|fall|holiday|holidays|events?|calendar|staff|family|independence|liberty|memorial|veterans|heritage|community|central|isd|jr|martin|luther|king|mlk)$"#
        func plainWord(_ w: String) -> Bool { w.range(of: common, options: .regularExpression) != nil }
        func words(_ s: String) -> [String] {
            s.lowercased().replacingOccurrences(of: "[^a-z0-9' ]+", with: " ", options: .regularExpression).split(separator: " ").map(String.init)
        }
        let ours = Set(words(districtName))
        var found = Set<String>()
        for s in schools {
            var all = words(s.name)
            while let last = all.last, plainWord(last) { all.removeLast() }
            if all.contains(where: { !plainWord($0) && !ours.contains($0) && $0.count > 2 }) { found.insert(all.joined(separator: " ")) }
        }
        if found.isEmpty { return nil }
        let alt = found.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return "(?:^|[^a-z0-9'])(?:\(alt))(?![a-z0-9]|'s|s'| (?:day|birthday|holiday|jr|week)(?![a-z]))"
    }

    private static let monthNames = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    private static func plus(_ day: String, _ n: Int) -> String {
        parseIcsDate(day.replacingOccurrences(of: "-", with: "")).map { addDays($0, n).iso } ?? day
    }
    /// 0 is Sunday.
    private static func weekday(_ day: String) -> Int {
        guard let p = parseIcsDate(day.replacingOccurrences(of: "-", with: "")),
              let d = utcCalendar.date(from: DateComponents(year: p.y, month: p.m, day: p.d)) else { return 0 }
        return utcCalendar.component(.weekday, from: d) - 1
    }

    /// A break entered on one day, with the rest of it in words: "Winter Break
    /// Begins" on the 21st and "Classes Resume" on the 4th, or "Winter Break
    /// (Dec. 21 - Jan. 1)". Taken as written, every day in between would be a
    /// normal school day.
    private static let lastBefore = #"\blast (school |student |full )?day (of school |of classes )?before (the )?(\w+ ){0,2}(break|recess|vacation|holidays)\b"#

    static func spanBreaks(_ calendar: inout [CalendarEntry]) {
        func has(_ s: String, _ p: String) -> Bool { s.range(of: p, options: .regularExpression) != nil }
        var added: [CalendarEntry] = []
        for i in calendar.indices {
            let e = calendar[i], t = e.rawTitle.lowercased()
            guard e.date == e.endDate, has(t, #"\b(break|recess|vacation|intersession|holidays?|no school|schools? closed)\b"#),
                  e.kind != "event" || has(t, #"\b(break|recess|vacation|holidays?) (begins?|starts?)\b"#) || has(t, lastBefore) else { continue }

            var to = ""
            let names = "jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec"
            if let m = AnswerEngine.capture(t, "\\b(\(names))[a-z]*\\.? (\\d{1,2})(?:st|nd|rd|th)?(?:,? 20\\d\\d)? ?(?:-|\\u2013|\\u2014|to|through|thru) ?(?:(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\\.?,? )?(?:(\(names))[a-z]*\\.? )?(\\d{1,2})(?!\\d)")
                ?? AnswerEngine.capture(t, #"\b(\d{1,2})/(\d{1,2})(?:/(?:20)?\d\d)? ?(?:-|\u2013|\u2014|to|through|thru) ?(?:(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,? )?(\d{1,2})/(\d{1,2})(?!\d)"#) {
                func mon(_ x: String?) -> Int? { x.flatMap { Int($0) ?? monthNames.firstIndex(of: $0).map { $0 + 1 } } }
                if let m1 = mon(m[1]), let d1 = Int(m[2] ?? ""), let d2 = Int(m[4] ?? ""), let y = Int(e.date.prefix(4)) {
                    let m2 = mon(m[3]) ?? m1
                    let a = YMD(y: y, m: m1, d: d1).iso, z = YMD(y: m2 < m1 ? y + 1 : y, m: m2, d: d2).iso
                    if e.date >= a, z > e.date, z <= plus(e.date, 24) { to = z }
                    else if e.date < a, a <= plus(e.date, 7), z >= a, z <= plus(a, 24), e.kind == "break" {
                        // "Spring Break March 22-26", put on the Friday before
                        // it.
                        var whole = e
                        whole.date = a; whole.endDate = z; whole.fixed = true
                        added.append(whole)
                        calendar[i].kind = "event"; calendar[i].fixed = true
                        continue
                    }
                }
            }

            // "Early Dismissal - Winter Break Begins": it begins when they go
            // home.
            let begins = has(t, #"\b(break|recess|vacation|holidays?)\b.{0,12}\b(begins?|starts?)\b|\b(begins?|start|starts|first day) (of )?(\w+ ){0,2}(break|recess|vacation|holidays)\b"#)
            let after = e.kind == "early_dismissal" || e.kind == "single_session" || has(t, #"\b(begins?|starts?) (at|after)\b"#) || has(t, lastBefore)
            if after, e.kind == "break" { calendar[i].kind = "event"; calendar[i].fixed = true }
            func share(_ x: CalendarEntry) -> Bool {
                e.scope == "district" || x.scope == "district" || e.schoolIds.contains { x.schoolIds.contains($0) }
            }
            // "Spring Break", on the Monday and on no other day: nobody has a
            // break of one day by that name.
            let tomorrow = plus(e.date, 1)
            let lone = to.isEmpty && !begins && (e.kind == "break" || e.kind == "check") && (1...4).contains(weekday(e.date))
                && has(t, #"\b(spring|winter|christmas|easter|thanksgiving|april|february|mid-?\s?winter) (break|recess|vacation)\b"#) && !has(t, #"\b(ends?|last day)\b"#)
                && !calendar.indices.contains { j in
                    let x = calendar[j]
                    guard j != i, share(x) else { return false }
                    return (x.date <= tomorrow && x.endDate >= tomorrow && x.kind != "event")
                        || (x.kind == "break" && x.date < e.date && x.date >= plus(e.date, -14))
                        || (x.date == tomorrow && back(x))
                }
            if to.isEmpty && !begins && !lone && !has(t, lastBefore) { continue }

            var known = !to.isEmpty
            if to.isEmpty {
                let until = plus(e.date, 24)
                let next = calendar.indices.filter { j in
                    let x = calendar[j]
                    return j != i && x.date > e.date && x.date <= until && share(x)
                }.compactMap { j -> String? in
                    let s = calendar[j].rawTitle.lowercased()
                    if back(calendar[j]) { return plus(calendar[j].date, -1) }
                    if has(s, #"\b(break|recess|vacation)\b.{0,12}\b(ends?|last day)\b|\blast day of (\w+ ){0,2}(break|recess|vacation)\b"#) { return calendar[j].date }
                    // "Spring Break" on the Monday, and again on the Friday.
                    if lone, calendar[j].kind == "break", calendar[j].date <= plus(e.date, 14) {
                        func bare(_ s: String) -> [Substring] { s.split { !("a"..."z").contains($0) } }
                        return bare(s) == bare(t) ? calendar[j].date : plus(calendar[j].date, -1)
                    }
                    return nil
                }.min()
                if let next {
                    to = next; known = true
                    // Most are back on the first Monday, and some not before the 5th.
                } else if has(t, #"\b(winter|christmas|holiday|december|year)\b"#) {
                    to = e.date.dropFirst(5).prefix(2) == "12" ? YMD(y: (Int(e.date.prefix(4)) ?? 0) + 1, m: 1, d: 5).iso : plus(e.date, 7)
                } else {
                    to = plus(e.date, 1)
                    while weekday(to) != 5 { to = plus(to, 1) }
                }
                if lone, !known, e.date.dropFirst(5).prefix(2) != "12" {
                    to = e.date
                    while weekday(to) != 5 { to = plus(to, 1) }
                }
            }
            if !after && known { calendar[i].endDate = to; continue }
            let start = plus(e.date, 1)
            if to < start { continue }
            var rest = calendar[i]
            rest.date = start; rest.endDate = to; rest.kind = known ? "break" : "check"; rest.fixed = true
            rest.guess = known ? nil : true
            added.append(rest)
        }
        // "Winter Recess" to the 1st and "Students Return" on the 5th: the 4th
        // is not a school day that anybody has announced.
        for x in calendar where back(x) && has(x.rawTitle.lowercased(), #"\b(students?|classes|school)\b"#) {
            func share(_ e: CalendarEntry) -> Bool {
                e.scope == "district" || x.scope == "district" || e.schoolIds.contains { x.schoolIds.contains($0) }
            }
            let near = plus(x.date, -10)
            guard let before = (calendar + added).filter({ share($0) && AnswerEngine.offKinds.contains($0.kind) && $0.endDate < x.date && $0.endDate >= near }).map(\.endDate).max(),
                  (calendar + added).contains(where: { share($0) && $0.kind == "break" && $0.endDate <= before && $0.endDate >= plus(before, -7) }) else { continue }
            var d = plus(before, 1)
            while d < x.date {
                if (1...5).contains(weekday(d)) {
                    var day = x
                    day.date = d; day.endDate = d; day.kind = "check"; day.fixed = true
                    added.append(day)
                }
                d = plus(d, 1)
            }
        }
        calendar += added
    }

    /// "Classes Resume", "Students Return". Not the teachers, or the library
    /// books.
    private static func back(_ x: CalendarEntry) -> Bool {
        let s = x.rawTitle.lowercased()
        func has(_ p: String) -> Bool { s.range(of: p, options: .regularExpression) != nil }
        if !has(#"\bstudents?\b"#),
           has(#"\b(teachers?|staff|faculty|employees?|chromebooks?|uniforms?|devices?|books?|librar\w*|laptops?|games?|forms?|slips?|band|sports?|ball|\w+ball|equipment|permission|photos?|pictures?|activit\w*|practices?|clubs?|athletics?|busing)\b"#) { return false }
        return has(#"\b(resum\w*|return\w*|re-?open\w*|back to school|back from|(first|1st) day back)\b|\b(school|classes) (begins?|starts?|in session)\b"#)
    }

    /// The days when hardly any school in the country is open. A calendar that
    /// lists other days off and says nothing of Christmas has not been filled
    /// in yet, or says it in words this app did not follow. Either way it is
    /// no reason to answer "open". `calendar` is in order of date.
    static func addGreatHolidays(_ calendar: inout [CalendarEntry], _ schools: [School], today: String) {
        guard calendar.contains(where: { AnswerEngine.offKinds.contains($0.kind) }),
              let last = calendar.last?.date, let year = Int(today.prefix(4)) else { return }
        func nth(_ y: Int, _ m: Int, _ wd: Int, _ n: Int) -> String {
            if n < 0 { var d = YMD(y: y, m: m, d: 31).iso; while weekday(d) != wd { d = plus(d, -1) }; return d }
            var d = YMD(y: y, m: m, d: 1).iso
            while weekday(d) != wd { d = plus(d, 1) }
            return plus(d, (n - 1) * 7)
        }
        var days: [(String, String)] = []
        for y in (year - 1)...(year + 1) {
            let t = nth(y, 11, 4, 4)
            days += [(nth(y, 9, 1, 1), "Labor Day"), (t, "Thanksgiving Day"), (plus(t, 1), "the day after Thanksgiving"),
                     (nth(y, 5, 1, -1), "Memorial Day")]
            var d = "\(y)-12-24"
            while d <= "\(y + 1)-01-01" {
                let dd = d.suffix(2)
                days.append((d, dd == "25" ? "Christmas Day" : dd == "01" ? "New Year's Day" : dd == "24" ? "Christmas Eve"
                             : "the week between Christmas and New Year"))
                d = plus(d, 1)
            }
        }
        for (d, name) in days {
            if d < today || d > last || weekday(d) == 0 || weekday(d) == 6 { continue }
            let on = calendar.filter { $0.kind != "event" && $0.date <= d && $0.endDate >= d }
            if on.contains(where: { $0.scope == "district" }) { continue }
            let silent = schools.map(\.id).filter { id in !on.contains { $0.schoolIds.contains(id) } }
            if !schools.isEmpty && silent.isEmpty { continue }
            let all = silent.count == schools.count
            var e = CalendarEntry(date: d, endDate: d, title: name, rawTitle: name, kind: "check",
                                  scope: all ? "district" : "school", schoolIds: all ? [] : silent,
                                  allDay: true, startTime: nil, url: "")
            e.fixed = true
            e.unlisted = true
            calendar.append(e)
        }
    }

    /// The information file, from the schools and the calendars that were
    /// read. Nothing here goes to the network. A feed with no text is one that
    /// could not be read.
    static func assemble(info: Info, rules: Rules?, schools: [School],
                         feeds: [(section: Section, text: String)], now: Date = Date()) -> KnowledgePack {
        var timeZone = info.timeZone
        for f in feeds where timeZone.isEmpty && !f.text.isEmpty { timeZone = icsTimeZone(f.text) }
        if timeZone.isEmpty { timeZone = nearbyZone() }
        let names = schoolNames(schools, info.name)
        var parsed: [(ev: Event, districtWide: Bool, section: Section, kind: String, fixed: Bool)] = []
        for f in feeds where !f.text.isEmpty {
            let districtWide = isDistrictSection(f.section.name, info.name)
            for ev in parseIcs(f.text, timeZone: timeZone) {
                var kind = eventKind(rules, ev.summary)
                // "Thanksgiving Break (Early Release Nov 25)", the 25th to the
                // 27th.
                if kind == "early_dismissal", ev.endDate > ev.date,
                   ev.summary.range(of: #"\b(break|recess|vacation|holidays?)\b"#, options: [.regularExpression, .caseInsensitive]) != nil { kind = "check" }
                let counts = AnswerEngine.scheduleKinds.contains(kind)
                // A day off on a calendar that is no school's own, the staff's
                // or all the elementary schools', is somebody's.
                if counts, !districtWide, isGroup(f.section.name) || (isNotSchool(f.section.name) && AnswerEngine.offKinds.contains(kind)) {
                    parsed.append((ev, true, f.section, "check", true))
                    continue
                }
                // "No School - Elementary", on everybody's calendar. The app
                // cannot tell whose child is reading, so it says what is
                // listed.
                let some = counts && forSome(ev.summary, districtWide, names: names)
                parsed.append((ev, districtWide, f.section, some ? "check" : kind, some))
            }
        }

        // Some districts publish no days off for the district as a whole -
        // every date is under each school. An entry that every one of its
        // schools lists is the district's, and is kept once. An entry that
        // only some list is theirs: two schools closed for a joint training
        // day say nothing about a third. The engine is told which sort of
        // district this is, because here a school that is silent about a day
        // has not said that it is open.
        let perSchool = !parsed.contains { $0.districtWide && AnswerEngine.offKinds.contains($0.kind) }
        func keyOf(_ ev: Event) -> String { ev.date + "|" + ev.endDate + "|" + ev.summary.lowercased() }
        var listedBy: [String: Set<String>] = [:]
        for p in parsed where !p.districtWide { listedBy[keyOf(p.ev), default: []].insert(slug(p.section.name)) }
        func everySchool(_ key: String) -> Bool {
            guard perSchool, schools.count > 1, let by = listedBy[key] else { return false }
            return schools.allSatisfy { by.contains($0.id) }
        }

        var calendar: [CalendarEntry] = []
        var seen = Set<String>(), rows: [String: Int] = [:]
        for p in parsed {
            let ev = p.ev, key = keyOf(ev), id = slug(p.section.name)
            let isDistrict = p.districtWide || everySchool(key)

            // Schools republish the district's dates, so the same day arrives
            // several times. The district's copy wins, and a date promoted to
            // districtwide is kept once however many schools listed it. A date
            // that several schools list is one entry with their names on it.
            if seen.contains(key) { continue }
            if isDistrict { seen.insert(key) }
            else if let i = rows[key] {
                if !calendar[i].schoolIds.contains(id) { calendar[i].schoolIds.append(id) }
                continue
            } else { rows[key] = calendar.count }

            calendar.append(CalendarEntry(
                date: ev.date,
                endDate: ev.endDate,
                title: cleanTitle(rules, ev.summary),
                rawTitle: ev.summary,
                kind: p.kind,
                scope: isDistrict ? "district" : "school",
                schoolIds: isDistrict ? [] : [id],
                allDay: ev.allDay,
                startTime: nil,
                url: ""))
            if p.fixed { calendar[calendar.count - 1].fixed = true }      // not to be read from the title again
        }
        var here = Calendar(identifier: .gregorian)
        here.timeZone = TimeZone(identifier: timeZone) ?? TimeZone.current
        let nowThere = here.dateComponents([.year, .month, .day], from: now)
        spanBreaks(&calendar)
        calendar.sort { $0.date < $1.date }
        let today = YMD(y: nowThere.year ?? 2000, m: nowThere.month ?? 1, d: nowThere.day ?? 1).iso
        // A feed that begins with what is still to come says nothing of a break
        // that is under way. Read for the first time, it cannot speak for the
        // rest of this week.
        var since: String?
        if let first = calendar.first?.date, first > today {
            var monday = plus(today, 1)
            while weekday(monday) != 1 { monday = plus(monday, 1) }
            since = min(first, monday)
        }
        // Nor is a ball game listed for today a reason to call the rest of
        // spring break open. At the time of year for one, with nothing past in
        // the feed and no such break still to come, this week is not known.
        let md = String(today.dropFirst(5))
        let season = md >= "03-08" && md <= "04-30" ? #"\b(spring|easter|april|march)\b"# : md >= "12-18" || md <= "01-06" ? #"\b(winter|christmas|holidays?|new year)"# : nil
        if let season, !calendar.isEmpty, !calendar.contains(where: { $0.date < today && $0.unlisted != true }),
           !calendar.contains(where: { (AnswerEngine.offKinds.contains($0.kind) || $0.kind == "check") && $0.endDate <= plus(today, 60)
               && $0.rawTitle.lowercased().range(of: season, options: .regularExpression) != nil }) {
            var monday = plus(today, 1)
            while weekday(monday) != 1 { monday = plus(monday, 1) }
            since = monday
        }
        addGreatHolidays(&calendar, schools, today: today)
        calendar.sort { $0.date < $1.date }

        // Some entries repeat weekly with no end, so the feed hands back
        // every occurrence to the year 2099: nine and a half thousand entries
        // for a district with about three hundred real dates. Nothing past
        // the end of this school year is any use to a parent, and keeping it
        // would fill the phone with picture days in 2074.
        // From June, when next year's calendar goes up, next year counts too.
        let endYear = (nowThere.year ?? 2000) + ((nowThere.month ?? 1) >= 6 ? 1 : 0)
        let horizon = "\(endYear)-08-31"
        let trimmed = calendar.filter { $0.date <= horizon }

        let site = info.url.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let pages: [String: String] = site.isEmpty
            ? [:]
            : ["calendar": site + "/events/", "events": site + "/events/",
               "hours": site, "feed": site + "/live-feed/"]

        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime]

        return KnowledgePack(
            schemaVersion: 1,
            generatedAt: stamp.string(from: now),
            builtInApp: true,
            reader: reader,
            perSchool: perSchool,
            unread: schools.filter { s in feeds.contains { $0.text.isEmpty && $0.section.id == s.sectionId } }.map(\.id),
            since: since,
            district: KnowledgePack.District(
                name: info.name.isEmpty ? "Your district" : info.name,
                url: site,
                phone: "",
                address: "",
                timeZone: timeZone,
                pages: pages,
                levelLabels: nil,
                orgId: info.orgId == 0 ? nil : info.orgId),
            schools: schools,
            bells: [],
            calendar: trimmed,
            facts: [],
            contacts: [],
            alertFeedUrl: "\(api)/\(info.orgId)/cms/live_feeds",
            alerts: [])
    }

    /// How many weekdays there are from one day to another, both counted.
    private static func schoolDays(_ from: String, _ to: String) -> Int {
        var n = 0, d = from
        while d <= (to.isEmpty ? from : to) { if (1...5).contains(weekday(d)) { n += 1 }; d = plus(d, 1) }
        return n
    }

    /// The days of an old entry that a new list says nothing about: none, all
    /// of it, or what is `rest` at one end of a break.
    private static func missing(from e: CalendarEntry, _ listed: [CalendarEntry], today: String, opens: (CalendarEntry) -> Bool, before: [CalendarEntry]) -> [(entry: CalendarEntry, rest: Bool)] {
        func end(_ x: CalendarEntry) -> String { x.endDate.isEmpty ? x.date : x.endDate }
        let last = end(e), title = e.rawTitle.lowercased()
        let dull: Set<String> = ["school", "schools", "district", "closed", "student", "students", "staff", "days"]
        let words = title.split { !("a"..."z").contains($0) }.map(String.init).filter { $0.count > 3 && !dull.contains($0) }
        let on = listed.filter { x in
            x.date <= last && end(x) >= e.date && (AnswerEngine.scheduleKinds.contains(x.kind) || x.kind == "check" || opens(x)
                || words.contains { x.rawTitle.lowercased().contains($0) })
        }
        let whole = schoolDays(e.date, last)
        let moved = e.gone == nil && listed.contains { x in
            x.rawTitle.lowercased() == title && x.date != e.date && x.date <= plus(e.date, 10) && x.date >= plus(e.date, -10)
                // It was there already: the Monday of a break entered day by
                // day.
                && !before.contains { $0.date == x.date && $0.rawTitle.lowercased() == title }
                && schoolDays(x.date, end(x)) >= whole
        }
        if moved { return [] }
        var parts: [CalendarEntry] = [], open = false
        var d = max(e.date, today)
        while d <= last {
            if (1...5).contains(weekday(d)) {
                if on.contains(where: { $0.date <= d && end($0) >= d }) { open = false }
                else if open { parts[parts.count - 1].endDate = d }
                else { var part = e; part.date = d; part.endDate = d; parts.append(part); open = true }
            }
            d = plus(d, 1)
        }
        return parts.map { ($0, !on.isEmpty && whole > 2) }
    }

    /// Still believed for three days of asking again, and after that "check",
    /// never "open".
    private static func gone(_ e: CalendarEntry, today: String) -> CalendarEntry {
        var out = e
        out.gone = e.gone ?? today
        out.was = e.was ?? e.kind
        // A verdict, and not to be read from the title again.
        if plus(out.gone!, 3) <= today { out.kind = "check"; out.fixed = true }
        return out
    }

    /// A fresh copy, with what the one before it knew and this one could not
    /// know. The feed drops a day once it has passed, and one school's calendar
    /// may not have answered. Neither is the district taking a day off back.
    /// Whatever was read this time stands as it was read.
    ///
    /// `today` is yyyy-MM-dd. Mirrors renew in web/district.js.
    static func renew(_ old: KnowledgePack?, with newer: KnowledgePack, today: String, rules: Rules? = nil) -> KnowledgePack {
        guard var old, old.builtInApp == true else { return newer }
        var fresh = newer
        func isOff(_ e: CalendarEntry) -> Bool { e.scope == "district" && AnswerEngine.offKinds.contains(e.kind) }
        func end(_ e: CalendarEntry) -> String { e.endDate.isEmpty ? e.date : e.endDate }
        let sameReader = old.reader == fresh.reader
        // "Spring Break", on the Monday alone: the rest of the week was worked
        // out from the title, and what the last copy was told about it is
        // better.
        if sameReader {
            let told = old.calendar.filter { $0.guess != true && AnswerEngine.offKinds.contains($0.kind) }
            func known(_ g: CalendarEntry) -> Bool {
                for e in told where e.date <= g.date && end(e) >= g.date {
                    if e.scope == "district" || g.scope == "district" || !Set(e.schoolIds).isDisjoint(with: g.schoolIds) { return true }
                }
                return false
            }
            fresh.calendar.removeAll { $0.guess == true && known($0) }
        }
        var out = fresh
        // What the last copy could speak for, this one can too.
        out.since = old.since
        // "School in Session", on a day that was off: the district has spoken.
        func opens(_ x: CalendarEntry) -> Bool {
            guard let p = rules?.openDay else { return false }
            return (x.rawTitle.isEmpty ? x.title : x.rawTitle).range(of: p, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if !sameReader { old.calendar = read(again: old.calendar, rules) }
        // Whether this feed still lists a day once it is here, or is over. If
        // it does, one that is gone was taken back.
        let listsToday = fresh.calendar.contains { $0.date <= today && $0.unlisted != true }
        let listsPast = fresh.calendar.contains { $0.date < today && $0.unlisted != true }
        var held = false
        // Days that were listed, and are not any more. One that is gone was
        // taken back, and one with the same name a few days off was moved. When
        // it is several at once, a whole break or the most of one, or nothing
        // is left at all, that is a calendar being worked on or half read, not
        // spring break called off.
        func lost(_ before: [CalendarEntry], _ listed: [CalendarEntry]) -> [CalendarEntry] {
            let alive = listed.contains { AnswerEngine.scheduleKinds.contains($0.kind) }
            let lost = before.filter {
                $0.unlisted != true && end($0) >= today
                    && (AnswerEngine.scheduleKinds.contains($0.kind) || $0.kind == "check" || $0.gone != nil)
                    // Under way, in a feed that lists only what is coming: see
                    // below.
                    && ($0.date > today || ($0.date == today ? listsToday : listsPast))
            }.flatMap { missing(from: $0, listed, today: today, opens: opens, before: before) }
            let off = lost.filter { AnswerEngine.offKinds.contains($0.entry.was ?? $0.entry.kind) }
            return off.count > 1 || lost.count > 2 || (!lost.isEmpty && !alive) || lost.contains(where: { $0.entry.gone != nil })
                || off.contains(where: { $0.rest || schoolDays($0.entry.date, $0.entry.endDate) > 2 }) ? lost.map(\.entry) : []
        }
        if sameReader, old.perSchool != true {
            for e in lost(old.calendar.filter { $0.scope == "district" }, fresh.calendar.filter { $0.scope == "district" }) {
                out.calendar.append(gone(e, today: today))
                held = true
            }
        }
        // The same for each school's own list.
        if sameReader {
            var order: [String] = [], keep: [String: CalendarEntry] = [:]
            for s in fresh.schools where fresh.unread?.contains(s.id) != true && old.schools.contains(where: { $0.id == s.id }) {
                func his(_ e: CalendarEntry) -> Bool { e.scope != "district" && e.schoolIds.contains(s.id) }
                guard out.calendar.contains(where: his) || (old.perSchool == true && !out.calendar.isEmpty) else { continue }
                for e in lost(old.calendar.filter { $0.scope == "district" ? old.perSchool == true : his($0) },
                              out.calendar.filter { $0.scope == "district" || his($0) }) {
                    let key = "\(e.date)|\(end(e))|\(e.kind)|\(e.rawTitle)"
                    if keep[key] == nil {
                        var one = gone(e, today: today)
                        one.scope = "school"; one.schoolIds = []
                        order.append(key); keep[key] = one
                    }
                    keep[key]?.schoolIds.append(s.id)
                }
            }
            for k in order { if let e = keep[k] { out.calendar.append(e); held = true } }
        }
        // One school's calendar that came back with nothing in it.
        if sameReader {
            for s in fresh.schools where fresh.unread?.contains(s.id) != true {
                func his(_ e: CalendarEntry) -> Bool { e.scope != "district" && e.schoolIds.contains(s.id) }
                if out.calendar.contains(where: his) { continue }
                let own = old.calendar.filter { e in
                    his(e) && e.date > today && (e.kind == "check" || AnswerEngine.scheduleKinds.contains(e.kind))
                        && !out.calendar.contains { $0.scope == "district" && $0.date == e.date }
                }
                for var e in own { e.schoolIds = [s.id]; out.calendar.append(gone(e, today: today)) }
                if !own.isEmpty { held = true }
            }
        }
        let unread = fresh.unread ?? [], unreadBefore = old.unread ?? []
        let everyone = fresh.schools.map(\.id), before = old.schools.map(\.id)
        // Who each entry was read for this time: a set of schools, or "*".
        func key(_ e: CalendarEntry) -> String { e.date + "|" + e.rawTitle.lowercased() }
        var have: [String: Set<String>] = [:]
        for e in out.calendar { have[key(e), default: []].formUnion(e.scope == "district" ? ["*"] : e.schoolIds) }
        for e in old.calendar {
            let at = have[key(e)] ?? []
            if at.contains("*") { continue }
            // Over, or under way: a winter break that began last week is
            // dropped by a feed that lists what is coming, and is still on.
            let past = e.date <= today && e.unlisted != true && (e.kind == "check" || AnswerEngine.scheduleKinds.contains(e.kind))
                && (end(e) < today || !(e.date == today ? listsToday : listsPast))
            let everywhere = e.scope == "district"
            if everywhere, past, at.isEmpty { out.calendar.append(e); continue }
            // Where the days off are published school by school, one that is
            // the district's is so because every school listed it, this one
            // included.
            let whose = everywhere ? (fresh.perSchool == true ? everyone.filter { before.contains($0) } : []) : e.schoolIds
            var kept = e
            kept.scope = "school"
            kept.schoolIds = whose.filter { !at.contains($0) && (past || (sameReader && unread.contains($0))) }
            if !kept.schoolIds.isEmpty { out.calendar.append(kept) }
        }
        out.calendar.sort { $0.date < $1.date }
        // Known from last time, so it can be answered from.
        out.unread = unread.filter { !sameReader || unreadBefore.contains($0) || !before.contains($0) }
        out.retry = !unread.isEmpty || held
        // A district that publishes its days off for everybody still does,
        // once the last of them is behind it.
        if out.calendar.contains(where: isOff), old.perSchool != true { out.perSchool = false }
        return out
    }

    /// What each date means, by the rules of this version. A kind that was
    /// worked out from more than the title stays.
    static func read(again calendar: [CalendarEntry], _ rules: Rules?) -> [CalendarEntry] {
        calendar.map { e in
            guard e.fixed != true else { return e }
            var e = e
            e.kind = eventKind(rules, e.rawTitle.isEmpty ? e.title : e.rawTitle)
            return e
        }
    }
}
