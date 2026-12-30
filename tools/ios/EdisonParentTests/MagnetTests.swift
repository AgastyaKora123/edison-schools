//
//  MagnetTests.swift
//  EdisonParentTests
//
//  The Middlesex County Magnet Schools, typed in by hand because their
//  website cannot be read by a program. Replays the same two files the website
//  is tested against: tests/magnet.jsonl, the questions, and
//  tests/magnet-days.json, the printed calendar read a second time.
//

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import EdisonParent

/// The two districts, and the files they are tested with.
class TwoDistricts {

    static func file(_ name: String, _ ext: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle(for: TwoDistricts.self).url(forResource: name, withExtension: ext),
                                       "\(name).\(ext) is not in the test bundle's resources."))
    }

    static func engines() throws -> (edison: AnswerEngine, magnet: AnswerEngine) {
        let rules = try JSONDecoder().decode(Rules.self, from: file("intents", "json"))
        let edison = try JSONDecoder().decode(KnowledgePack.self, from: file("knowledge-pack", "json"))
        let magnet = try XCTUnwrap(HandPacks.read(file("hand-packs", "json")).first, "hand-packs.json did not decode.")
        let places = AnswerEngine.placeNames(try JSONDecoder().decode([DistrictRef].self, from: file("districts", "json")))
        return (AnswerEngine(pack: edison, rules: rules, others: [magnet], places: places),
                AnswerEngine(pack: magnet, rules: rules, others: [edison], places: places))
    }

    static func day(_ iso: String) -> Date? {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "America/New_York")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: iso)
    }

    static func lines(_ name: String) throws -> [[String: Any]] {
        try String(decoding: file(name, "jsonl"), as: UTF8.self).components(separatedBy: .newlines).filter { $0.hasPrefix("{") }
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any], $0) }
    }

    /// Every date from one to the other, both included.
    static func dates(_ from: String, _ to: String) throws -> [Date] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var d = try XCTUnwrap(day(from)), out: [Date] = []
        let last = try XCTUnwrap(day(to))
        while d <= last { out.append(d); d = cal.date(byAdding: .day, value: 1, to: d)! }
        return out
    }
}

final class MagnetTests: XCTestCase {

    private func file(_ name: String, _ ext: String) throws -> Data { try TwoDistricts.file(name, ext) }
    private func engines() throws -> (edison: AnswerEngine, magnet: AnswerEngine) { try TwoDistricts.engines() }
    private static func day(_ iso: String) -> Date? { TwoDistricts.day(iso) }

    func testTheQuestionsParentsAsk() throws {
        let (edison, magnet) = try engines()
        var asked = 0, failures: [String] = []
        for raw in String(decoding: try file("magnet", "jsonl"), as: UTF8.self).components(separatedBy: .newlines) where raw.hasPrefix("{") {
            let c = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any], raw)
            guard let q = c["q"] as? String else { continue }
            asked += 1
            let engine = c["from"] as? String == "magnet" ? magnet : edison
            let a = engine.answer(q, today: try XCTUnwrap(Self.day(c["today"] as? String ?? "")),
                                  defaultSchoolId: c["school"] as? String ?? "")
            var errs: [String] = []
            if let want = c["resolver"] as? String, a.debug.resolver != want { errs.append("resolver: want \(want), got \(a.debug.resolver)") }
            for needle in c["contains"] as? [String] ?? [] where a.text.range(of: needle, options: .caseInsensitive) == nil { errs.append("missing: \(needle)") }
            for needle in c["notContains"] as? [String] ?? [] where a.text.range(of: needle, options: .caseInsensitive) != nil { errs.append("should not contain: \(needle)") }
            if !errs.isEmpty { failures.append("\(c["from"] ?? ""): \(q)\n  \(errs.joined(separator: "\n  "))\n  answer: \(a.text)") }
        }
        XCTAssertGreaterThan(asked, 40, "magnet.jsonl looks truncated.")
        XCTAssertTrue(failures.isEmpty, "\(failures.count) of \(asked):\n\n" + failures.joined(separator: "\n\n"))
    }

    /// Every weekday of the year at every school, against the calendar read a
    /// second time. Asked from both districts: a wrong day is the worst thing
    /// this app can do.
    func testEveryDayOfTheYear() throws {
        struct Year: Decodable {
            var first: String, last: String, closed: [String], early: [String]
            var earlyOnlyAt: [String: [String]], pupilDays: [String: Int]
        }
        let y = try JSONDecoder().decode(Year.self, from: file("magnet-days", "json"))
        let (edison, magnet) = try engines()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let eve = try XCTUnwrap(Self.day("2026-08-20"))
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US")
        name.timeZone = cal.timeZone
        name.dateFormat = "MMMM d, yyyy"

        var wrong: [String] = [], checked = 0, turn = 0, pupils: [String: Int] = [:]
        var d = try XCTUnwrap(Self.day(y.first))
        let last = try XCTUnwrap(Self.day(y.last))
        while d <= last {
            defer { d = cal.date(byAdding: .day, value: 1, to: d)! }
            if [1, 7].contains(cal.component(.weekday, from: d)) { continue }
            let iso = magnet.iso(d)
            if !y.closed.contains(iso) { pupils[String(iso.prefix(7)), default: 0] += 1 }
            for (i, s) in magnet.pack.schools.enumerated() {
                let only = y.earlyOnlyAt[iso]
                let want: DayKind = y.closed.contains(iso) ? .closed
                    : y.early.contains(iso) ? (only == nil || only!.contains(s.id) ? .earlyDismissal : .check) : .regular
                let got = magnet.dayInfo(d, school: s).kind
                if got != want { wrong.append("\(iso) \(s.shortName): want \(want), got \(got)") }
                // The same day asked in words, by a family of either district:
                // one school a day, each in turn, and every school on a day
                // that is not a normal one. The website's test asks them all.
                if want == .regular, i != turn % magnet.pack.schools.count { continue }
                let q = "is there school at \(s.name) on \(name.string(from: d))"
                for (who, a) in [("edison", edison.answer(q, today: eve)), ("magnet", magnet.answer(q, today: eve))] {
                    let kind = want == .closed ? "closed" : want == .earlyDismissal ? "early_dismissal" : want == .check ? "in_session" : "open"
                    if a.kind != kind { wrong.append("\(who), \(q): want \(kind), got \(a.kind): \(a.text)") }
                    checked += 1
                }
            }
            turn += 1
        }
        XCTAssertGreaterThan(checked, 700)
        XCTAssertEqual(pupils, y.pupilDays, "the number of pupil days printed beside each month")
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) wrong:\n" + wrong.prefix(20).joined(separator: "\n"))
    }

    /// Edison's own questions, with the magnet schools carried beside it and
    /// without: no answer may change unless a magnet school was named.
    func testEdisonAnswersAsBefore() throws {
        let with = try engines().edison
        let without = AnswerEngine(pack: with.pack, rules: with.rules)   // and no other town's name
        for raw in String(decoding: try file("questions", "jsonl"), as: UTF8.self).components(separatedBy: .newlines) where raw.hasPrefix("{") {
            guard let c = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any], let q = c["q"] as? String,
                  let today = Self.day(c["today"] as? String ?? "2026-10-14"), with.elsewhere(AnswerEngine.normalize(q)) == nil else { continue }
            let sid = c["school"] as? String ?? ""
            XCTAssertEqual(with.answer(q, today: today, defaultSchoolId: sid).text, without.answer(q, today: today, defaultSchoolId: sid).text, q)
        }
    }

    func testFindingTheDistrict() throws {
        let hand = try XCTUnwrap(HandPacks.read(file("hand-packs", "json")).first)
        let list = (try JSONDecoder().decode([DistrictRef].self, from: file("districts", "json")) + [HandPacks.ref(hand)])
            .sorted { $0.n.localizedCaseInsensitiveCompare($1.n) == .orderedAscending }
        for q in ["Middlesex County Magnet Schools", "middlesex magnet", "edison academy", "Edison Academy Magnet School", "woodbridge academy", "piscataway magnet"] {
            XCTAssertEqual(DistrictDirectory.search(q, in: list, limit: 50).first?.o, 900_000_001, q)
            XCTAssertTrue(DistrictDirectory.isExact(q, DistrictDirectory.search(q, in: list, limit: 50)), q)
        }
        // Edison Township stays the first thing under "edison".
        XCTAssertEqual(DistrictDirectory.search("edison", in: list, limit: 50).first?.o, 20425)
        XCTAssertTrue(DistrictDirectory.search("edison", in: list, limit: 50).contains { $0.o == 900_000_001 })
        XCTAssertEqual(DistrictDirectory.ownSchool(HandPacks.ref(hand), "edison acad")?.name, "Edison Academy Magnet School")
    }

    func testRequestMySchool() throws {
        let u = try XCTUnwrap(SchoolRequest.url(for: "St. Mary's & Co High")).absoluteString
        XCTAssertTrue(u.hasPrefix("mailto:" + SchoolRequest.address + "?subject=Add%20my%20school%20to%20Schoolo&body="), u)
        XCTAssertTrue(u.contains("St.%20Mary's%20%26%20Co%20High%0A"), u)
    }

    /// Choosing it reads nothing, waits for nothing, and leaves the last
    /// district's closings behind.
    @MainActor
    func testChoosingIt() async throws {
        let keys = ["districtOrgId", "districtName", "defaultSchoolId", "closings-0", "closings-900000001"]
        func clean() { for k in keys { UserDefaults.standard.removeObject(forKey: k) } }
        clean()
        defer { clean() }
        let hand = try XCTUnwrap(HandPacks.pack(900_000_001), "hand-packs.json is not in the app.")
        let s = KnowledgeStore()
        var asked = 0
        s.fetch = { _ in asked += 1; throw URLError(.notConnectedToInternet) }
        s.readDistrict = { _, _, _ in asked += 1; throw URLError(.notConnectedToInternet) }
        s.readStaff = { _, _ in asked += 1; return [] }
        s.load()
        let closing = ClosingAlert(id: "1-closed", kind: "closed", date: "2027-01-12", postedAt: "2027-01-11T20:00:00Z",
                                   text: "All schools are closed.", author: "", scope: "district", schoolId: nil)
        UserDefaults.standard.set(try JSONEncoder().encode(["alerts": [closing]]), forKey: "closings-0")
        s.loadClosings()
        XCTAssertEqual(s.liveAlerts.count, 1)

        let problem = await s.useDistrict(HandPacks.ref(hand))
        XCTAssertNil(problem)
        XCTAssertFalse(s.isBuildingDistrict)
        XCTAssertEqual(s.pack?.district.name, "Middlesex County Magnet Schools")
        XCTAssertTrue(s.liveAlerts.isEmpty, "Edison's closing followed it")
        UserDefaults.standard.set("mcms-ea", forKey: "defaultSchoolId")
        await s.schoolChanged()
        await s.refreshDistrictIfOld()
        XCTAssertEqual(asked, 0, "it went looking for something")

        // And the next time the app starts.
        let again = KnowledgeStore()
        again.load()
        XCTAssertEqual(again.pack?.district.name, "Middlesex County Magnet Schools")
        XCTAssertNil(again.oldDistrictCopy)
        let a = try XCTUnwrap(again.engine).answer("is there school tomorrow", today: try XCTUnwrap(Self.day("2027-01-11")), defaultSchoolId: "mcms-ea")
        XCTAssertTrue(a.text.contains("early dismissal") && a.text.contains("can't see emergency closings"), a.text)

        again.clearDistrict()
        XCTAssertNotEqual(again.pack?.district.name, "Middlesex County Magnet Schools")
    }
}

/// One question after another, two schools in one, and what each school's own
/// page prints. The website's test asks the same conversations with what was
/// said before carried over. This app answers each question by itself, so a
/// turn that is only half a question is left out here.
final class SeveralSchoolsTests: XCTestCase {

    func testConversations() throws {
        let (edison, magnet) = try TwoDistricts.engines()
        var asked = 0, failures: [String] = []
        for talk in try TwoDistricts.lines("magnet-talks") {
            let engine = talk["from"] as? String == "magnet" ? magnet : edison
            let today = try XCTUnwrap(TwoDistricts.day(talk["today"] as? String ?? ""))
            for turn in talk["turns"] as? [[String: Any]] ?? [] where turn["carry"] == nil {
                let q = try XCTUnwrap(turn["q"] as? String), a = engine.answer(q, today: today, defaultSchoolId: talk["school"] as? String ?? "")
                asked += 1
                for needle in turn["contains"] as? [String] ?? [] where a.text.range(of: needle, options: .caseInsensitive) == nil { failures.append("\(q): missing \(needle)\n  \(a.text)") }
                for needle in turn["notContains"] as? [String] ?? [] where a.text.range(of: needle, options: .caseInsensitive) != nil { failures.append("\(q): should not say \(needle)\n  \(a.text)") }
            }
        }
        XCTAssertGreaterThan(asked, 40)
        XCTAssertTrue(failures.isEmpty, "\(failures.count) of \(asked):\n" + failures.joined(separator: "\n"))
    }

    func testAddressesAsEachSchoolPrintsThem() throws {
        struct Page: Decodable { struct One: Decodable { var schoolId, page, street, town, phone: String }; var schools: [One] }
        let pages = try JSONDecoder().decode(Page.self, from: TwoDistricts.file("magnet-contacts", "json")).schools
        let (edison, magnet) = try TwoDistricts.engines()
        let today = try XCTUnwrap(TwoDistricts.day("2026-12-30"))
        func digits(_ s: String) -> String { s.filter(\.isNumber) }
        XCTAssertEqual(pages.count, magnet.pack.schools.count)
        for p in pages {
            let s = try XCTUnwrap(magnet.pack.schools.first { $0.id == p.schoolId })
            let place = "\(p.street), \(p.town.replacingOccurrences(of: "-\\d{4}$", with: "", options: .regularExpression))"
            for engine in [edison, magnet] {
                let a = engine.answer("address and phone number of \(s.name)", today: today).text
                XCTAssertTrue(a.contains(place), "\(place) is not in: \(a)")
                XCTAssertTrue(digits(a).contains(digits(p.phone)), "\(p.phone) is not in: \(a)")
                XCTAssertFalse(a.contains("732-257-3300"), "the district office's phone: \(a)")
            }
            XCTAssertTrue(digits(magnet.answer("how do i report an absence", today: today, defaultSchoolId: s.id).text).contains(digits(p.phone)), s.name)
        }
    }

    /// Innovation has not posted its hours, and the district calendar has its
    /// half days.
    func testInnovationsHalfDays() throws {
        struct Year: Decodable { var early: [String], earlyOnlyAt: [String: [String]], earlyAt: String, earlyNoTime: [String] }
        let y = try JSONDecoder().decode(Year.self, from: TwoDistricts.file("magnet-days", "json"))
        let (edison, magnet) = try TwoDistricts.engines()
        let today = try XCTUnwrap(TwoDistricts.day("2026-09-08"))
        for iso in y.early where y.earlyOnlyAt[iso]?.contains("mcms-im") != false {
            let day = magnet.dateLong(try XCTUnwrap(TwoDistricts.day(iso)))
            for engine in [edison, magnet] {
                let a = engine.answer("when does innovation magnet let out on \(iso)", today: today).text
                if y.earlyNoTime.contains(iso) { XCTAssertTrue(a.contains("gives no time for it"), a) }
                else { XCTAssertTrue(a.contains("lets out at \(y.earlyAt) on \(day)"), a) }
                XCTAssertTrue(a.contains("hasn't published its regular hours"), a)
            }
        }
    }
}

/// The calendar page and the answers say the same thing about a day.
final class CalendarPageTests: XCTestCase {

    private func compare(_ engine: AnswerEngine, _ schools: [School?], every: Bool) throws {
        let today = try XCTUnwrap(TwoDistricts.day("2026-08-20"))
        let says = ["No school": #"^No - .* (is|are) closed on"#, "Early dismissal": #"^Yes - .*early dismissal day"#, "Delayed opening": #"^Yes - .*delayed opening"#,
                    "Normal full day": #"^Yes - .*a normal full day\."#, "School is open, check the time": #"^There is school on .*check with the school about the time"#,
                    "May be off": #"can't tell whether"#, "Weekend": #"is a (Satur|Sun)day, so there is no school"#,
                    "I can't tell whether there is school": #"don't have a calendar entry"#]
        var wrong: [String] = [], checked = 0
        for (n, d) in try TwoDistricts.dates("2026-08-15", "2027-08-15").enumerated() {
            for (i, s) in schools.enumerated() {
                let label = engine.dayInfo(d, school: s).label
                // On an ordinary day the many schools of a big district take turns.
                if !every, i != n % schools.count, ["Normal full day", "Weekend", "I can't tell whether there is school"].contains(label) { continue }
                let a = engine.answer("is there school on \(engine.iso(d))", today: today, defaultSchoolId: s?.id ?? "").text
                checked += 1
                if !AnswerEngine.matches(a, says[label] ?? "^$") { wrong.append("\(s?.shortName ?? "all") \(engine.iso(d)): the calendar says \(label), the answer \(a)") }
            }
        }
        XCTAssertGreaterThan(checked, 500)
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) of \(checked):\n" + wrong.prefix(12).joined(separator: "\n"))
    }

    func testMagnetSchools() throws {
        let e = try TwoDistricts.engines().magnet
        try compare(e, e.pack.schools + [nil], every: true)
    }

    func testEdisonSchools() throws {
        let e = try TwoDistricts.engines().edison
        try compare(e, e.pack.schools, every: false)
    }

    /// The evening before such a day, no reminder says that it may be off.
    func testTheReminder() throws {
        let e = try TwoDistricts.engines().magnet
        let s = try XCTUnwrap(e.pack.schools.first { $0.id == "mcms-pi" })
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let up = DayBeforeReminders.upcoming(engine: e, school: s, now: try XCTUnwrap(TwoDistricts.day("2027-04-12")), calendar: cal)
        let day = try XCTUnwrap(up.first { e.iso($0.date) == "2027-04-14" })
        XCTAssertTrue(day.say?.hasPrefix("There is school on Wednesday, April 14, 2027") == true, "\(day)")
    }
}

/// "The next" anything has not been already, whatever day it is asked.
final class NextOneTests: XCTestCase {

    private func ends(_ text: String) -> [String] {
        let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        let m = "(" + months.joined(separator: "|") + ")"
        let re = try! NSRegularExpression(pattern: "\(m) (\\d{1,2})(?:-(\\d{1,2})| - \(m) (\\d{1,2}))?, (\\d{4})(?: - \(m) (\\d{1,2}), (\\d{4}))?", options: .caseInsensitive)
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { x in
            func g(_ i: Int) -> String? { x.range(at: i).location == NSNotFound ? nil : ns.substring(with: x.range(at: i)) }
            let month = (g(7) ?? g(4) ?? g(1)!).lowercased(), day = g(8) ?? g(5) ?? g(3) ?? g(2)!, year = g(9) ?? g(6)!
            return "\(year)-\(String(format: "%02d", months.firstIndex(of: month)! + 1))-\(String(format: "%02d", Int(day)!))"
        }
    }

    private func check(_ engine: AnswerEngine) throws {
        let r = engine.rules
        let things: [String] = (Array(r.breaks.keys) + Array((r.holidays ?? [:]).keys) + Array((r.movingHolidays ?? [:]).keys) + Array((r.calendarHolidays ?? [:]).keys)).filter { !$0.hasPrefix("on ") && !$0.hasPrefix("_") }.sorted()
            + ["christmas break", "winter recess", "spring recess", "break", "holiday", "day off", "half day", "early dismissal", "school day", "long weekend", "first day of school", "last day of school"]
        var wrong: [String] = [], n = 0
        for now in ["2026-09-10", "2026-11-27", "2026-12-30", "2027-02-16", "2027-05-31", "2027-06-20"] {
            let today = try XCTUnwrap(TwoDistricts.day(now))
            for thing in things {
                let q = "When is the next \(thing)?"
                let a: String = engine.answer(q, today: today).text
                n += 1
                // What it was last time may be said, and has to be called that.
                let ahead: String = a.replacingOccurrences(of: #"(?:The last one was|This year's was)[^.]*\."#, with: "", options: .regularExpression)
                if !a.contains("PTO"), ends(ahead).contains(where: { $0 < now }) { wrong.append("\(now) \(q) => \(a)") }
            }
        }
        XCTAssertGreaterThan(n, 200)
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) of \(n):\n" + wrong.prefix(12).joined(separator: "\n"))
    }

    func testMagnetSchools() throws { try check(TwoDistricts.engines().magnet) }
    func testEdisonSchools() throws { try check(TwoDistricts.engines().edison) }
}
