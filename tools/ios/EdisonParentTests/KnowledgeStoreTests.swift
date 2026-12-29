//
//  KnowledgeStoreTests.swift
//  EdisonParentTests
//
//  Replies that come back in the wrong order. A phone asks when the app opens
//  and again when it comes back to the front, and nothing says the first
//  answer arrives first.
//

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import EdisonParent

private let ok: URLResponse = HTTPURLResponse(url: URL(string: "https://feed.example")!, statusCode: 200,
                                               httpVersion: nil, headerFields: nil)!

@MainActor
final class KnowledgeStoreTests: XCTestCase {

    /// Replies held back until the test lets them go.
    @MainActor private final class Held {
        var waiting: [CheckedContinuation<Data, Error>] = []
        func next() async throws -> Data { try await withCheckedThrowingContinuation { waiting.append($0) } }
    }

    private let keys = ["districtOrgId", "districtName", "defaultSchoolId", "closings-0", "closings-901", "closings-902"]

    private func clean() { for k in keys { UserDefaults.standard.removeObject(forKey: k) } }

    private func store(zone: String = "America/New_York", at time: String = "2027-01-11T20:30:00Z") throws -> KnowledgeStore {
        clean()
        let url = try XCTUnwrap(Bundle(for: KnowledgeStoreTests.self).url(forResource: "intents", withExtension: "json"))
        let s = KnowledgeStore()
        let when = try XCTUnwrap(ISO8601DateFormatter().date(from: time))
        s.now = { when }
        s.adopt(district(901, zone: zone), rules: try JSONDecoder().decode(Rules.self, from: Data(contentsOf: url)))
        return s
    }

    private func district(_ org: Int, zone: String = "America/New_York") -> KnowledgePack {
        var p = AlertParser.emptyPack
        p.schemaVersion = 1
        p.generatedAt = "2026-09-01T12:00:00Z"
        p.builtInApp = true
        p.reader = DistrictBuilder.reader
        p.perSchool = false
        p.unread = []
        p.district = .init(name: "District \(org)", url: "https://example.org", phone: "", address: "", timeZone: zone, pages: nil, levelLabels: nil, orgId: org)
        p.schools = [School(id: "north", name: "North School"), School(id: "west", name: "West School")]
        p.calendar = ["2026-09-08", "2027-06-18"].enumerated().map { i, d in
            CalendarEntry(date: d, endDate: d, title: i == 0 ? "First Day of School" : "Last Day of School", rawTitle: i == 0 ? "First Day of School" : "Last Day of School",
                          kind: i == 0 ? "first_day" : "last_day", scope: "district", schoolIds: [], allDay: true, startTime: nil, url: "")
        }
        p.alertFeedUrl = "https://feed.example/\(org)"
        p.schoolFeedUrls = ["north": "https://feed.example/north", "west": "https://feed.example/west"]
        return p
    }

    private let old = #"{"id":5,"status":"Congratulations to our spelling bee winners from every school in town.","publishing_at":"2027-01-10T10:00:00-05:00"}"#
    private let closing = #"{"id":77,"status":"All schools will be closed tomorrow, January 12.","publishing_at":"2027-01-11T15:00:00-05:00"}"#
    private func feed(_ posts: String...) -> Data { Self.feed(posts) }
    nonisolated private static func feed(_ posts: [String]) -> Data { Data("{\"live_feeds\":[\(posts.joined(separator: ","))]}".utf8) }

    private func settle(until done: () -> Bool) async {
        for _ in 0..<4000 where !done() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "it never got that far")
    }

    func testAnOlderReplyThatLandsLateDoesNotEraseAClosing() async throws {
        let s = try store(), held = Held()
        defer { clean() }
        s.fetch = { _ in (try await held.next(), ok) }
        let first = Task { await s.checkAlerts() }
        await settle { held.waiting.count == 1 }
        let second = Task { await s.checkAlerts() }
        await settle { held.waiting.count == 2 }

        held.waiting[1].resume(returning: feed(closing, old))
        _ = await second.value
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"])

        held.waiting[0].resume(returning: feed(old))
        _ = await first.value
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"], "the older reply erased it")
        let kept = UserDefaults.standard.data(forKey: "closings-0").map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertTrue(kept.contains("closed"), "gone from the phone: \(kept)")
        let a = try XCTUnwrap(s.engine).answer("is there school tomorrow", today: s.now())
        XCTAssertTrue(a.text.hasPrefix("No"), a.text)
    }

    /// North's closing arrives while its staff list is still on its way, and
    /// by the time that lands West is picked. West is open.
    func testAClosingIsSaidOfTheSchoolItIsAbout() async throws {
        let s = try store()
        defer { clean() }
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        let mine = #"{"id":91,"status":"Due to a water main break, our school will be closed tomorrow, January 12.","publishing_at":"2027-01-11T15:00:00-05:00"}"#
        s.fetch = { [old] req in
            (Data("{\"live_feeds\":[\(req.url?.path == "/north" ? mine + "," + old : old)]}".utf8), ok)
        }
        var staff: CheckedContinuation<[StaffMember], Never>?
        s.readStaff = { _, _ in await withCheckedContinuation { staff = $0 } }
        let picking = Task { await s.schoolChanged() }
        await settle { staff != nil && !s.liveAlerts.isEmpty }
        UserDefaults.standard.set("west", forKey: "defaultSchoolId")
        staff?.resume(returning: [])
        let new = await picking.value

        let plan = ClosingNotifier.plan(new, sent: [], told: [:])
        XCTAssertEqual(plan.notices.map { ClosingNotifier.body(for: $0.alert, schoolName: $0.alert.whose?.school, districtName: $0.alert.whose?.district,
                                                               timeZone: $0.alert.whose?.timeZone, now: s.now()) },
                       ["North School is closed tomorrow, Tuesday, January 12. Tap for details."])
    }

    /// And one for every school names the district it came from, though
    /// another district has been picked since.
    func testAClosingKeepsItsDistrict() async throws {
        let s = try store(zone: "America/Chicago")
        defer { clean() }
        s.fetch = { [closing] _ in (Self.feed([closing]), ok) }
        let new = await s.checkAlerts()
        s.adopt(district(902), rules: try XCTUnwrap(s.rules))
        XCTAssertEqual(new.map { $0.whose?.district }, ["District 901"])
        XCTAssertEqual(new.map { $0.whose?.timeZone }, ["America/Chicago"])
        XCTAssertNil(new.first?.whose?.school ?? nil)
        // For now only, and never in what is saved.
        let kept = UserDefaults.standard.data(forKey: "closings-901").map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertFalse(kept.contains("whose"), kept)
    }

    /// The district edits its own post: "one-hour" becomes "three-hour". Same
    /// post, same day, same kind, and nobody had been told.
    func testADelayThatIsEditedIsSaidAgain() async throws {
        let s = try store()
        defer { clean() }
        func post(_ long: String) -> String {
            #"{"id":9,"status":"All schools will have a \#(long) delayed opening tomorrow, January 12.","publishing_at":"2027-01-11T15:00:00-05:00"}"#
        }
        var now = post("one-hour")
        s.fetch = { [old] _ in (Self.feed([now, old]), ok) }
        let first = ClosingNotifier.plan(await s.checkAlerts(), sent: [], told: [:])
        XCTAssertEqual(first.notices.count, 1)
        let again = ClosingNotifier.plan(await s.checkAlerts(), sent: Set(first.sent), told: first.told)
        XCTAssertTrue(again.notices.isEmpty, "said twice")

        now = post("three-hour")
        let new = await s.checkAlerts()
        XCTAssertEqual(new.count, 1, "the edit was not noticed")
        let second = ClosingNotifier.plan(new, sent: Set(first.sent), told: first.told)
        XCTAssertEqual(second.notices.map(\.changed), [true])
        XCTAssertEqual(second.notices.map { ClosingNotifier.body(for: $0.alert, schoolName: nil, districtName: "District 901", timeZone: "America/New_York", now: s.now()) }.first?
            .contains("three-hour delayed opening"), true, "\(second.notices)")
        let third = ClosingNotifier.plan(await s.checkAlerts(), sent: Set(first.sent + second.sent), told: second.told)
        XCTAssertTrue(third.notices.isEmpty, "said twice")

        // And after the app has been closed and opened, which forgets what
        // this run has said but not what the phone has shown.
        let opened = KnowledgeStore()
        opened.now = s.now
        opened.fetch = s.fetch
        opened.adopt(district(901), rules: try XCTUnwrap(s.rules))
        opened.loadClosings()
        let later = ClosingNotifier.plan(await opened.checkAlerts(), sent: Set(first.sent + second.sent), told: second.told)
        XCTAssertTrue(later.notices.isEmpty, "said again on opening")
    }

    /// The later check could not reach the district, so it has not replaced
    /// what the earlier one was told.
    func testALaterCheckThatPartlyFailedDoesNotThrowAwayAnEarlierOne() async throws {
        let s = try store(), held = Held()
        defer { clean() }
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        s.fetch = { _ in (try await held.next(), ok) }
        let first = Task { await s.checkAlerts() }
        await settle { held.waiting.count == 1 }                    // the district, first check
        let second = Task { await s.checkAlerts() }
        await settle { held.waiting.count == 2 }                    // the district, second check
        held.waiting[1].resume(throwing: URLError(.timedOut))
        await settle { held.waiting.count == 3 }                    // the school, second check
        held.waiting[2].resume(returning: feed(old))
        _ = await second.value
        XCTAssertEqual(s.alertCheck, .partial)

        held.waiting[0].resume(returning: feed(closing, old))
        await settle { held.waiting.count == 4 }
        held.waiting[3].resume(returning: feed(old))
        _ = await first.value
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"], "thrown away")
        XCTAssertEqual(s.alertCheck, .partial, "how it is going is for the latest check to say")
    }

    func testAPageThatIsNotAFeedIsNotASuccessfulCheck() async throws {
        let s = try store()
        defer { clean() }
        s.fetch = { [closing, old] _ in (Data("{\"live_feeds\":[\(closing),\(old)]}".utf8), ok) }
        _ = await s.checkAlerts()
        s.fetch = { _ in (Data(#"{"login":true}"#.utf8), ok) }
        _ = await s.checkAlerts()
        XCTAssertEqual(s.alertCheck, .failed)
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"])
    }

    func testTheDistrictCanTakeAClosingBack() async throws {
        let s = try store(at: "2027-01-11T22:30:00Z")
        defer { clean() }
        s.fetch = { [closing, old] _ in (Data("{\"live_feeds\":[\(closing),\(old)]}".utf8), ok) }
        _ = await s.checkAlerts()
        let later = #"{"id":79,"status":"Basketball tryouts are on Thursday after school in the gym.","publishing_at":"2027-01-11T17:10:00-05:00"}"#
        s.fetch = { [old] _ in (Data("{\"live_feeds\":[\(later),\(old)]}".utf8), ok) }
        _ = await s.checkAlerts()
        // Taken down without a word is not "open".
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["check"])
        let open = #"{"id":80,"status":"All schools will be open tomorrow, January 12.","publishing_at":"2027-01-11T17:20:00-05:00"}"#
        s.fetch = { [old] _ in (Data("{\"live_feeds\":[\(open),\(later),\(old)]}".utf8), ok) }
        _ = await s.checkAlerts()
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["open"])
    }

    /// Ten at night in California. In New York it is already the 12th, and by
    /// that clock a closing for the 11th had passed.
    func testTheCutoffIsTheDistrictsDay() async throws {
        let s = try store(zone: "America/Los_Angeles", at: "2027-01-12T06:00:00Z")
        defer { clean() }
        let today = #"{"id":80,"status":"All schools are closed today, January 11.","publishing_at":"2027-01-11T05:30:00-08:00"}"#
        s.fetch = { _ in (Data("{\"live_feeds\":[\(today)]}".utf8), ok) }
        let new = await s.checkAlerts()
        XCTAssertEqual(new.map(\.date), ["2027-01-11"], "thrown away as yesterday's")
        XCTAssertEqual(s.activeAlerts.count, 1)
        XCTAssertEqual(new.first.map { ClosingNotifier.body(for: $0, schoolName: nil, timeZone: "America/Los_Angeles", now: s.now()) }?
            .contains("closed today"), true)
    }

    func testPickingAnotherSchoolReadsItsOwnClosings() async throws {
        let s = try store()
        defer { clean() }
        var asked: [String] = []
        s.fetch = { [old] r in
            asked.append(r.url?.lastPathComponent ?? "")
            let own = #"{"id":81,"status":"North School will be closed tomorrow, January 12.","publishing_at":"2027-01-11T15:00:00-05:00"}"#
            return (Data("{\"live_feeds\":[\(r.url?.lastPathComponent == "north" ? own + "," + old : old)]}".utf8), ok)
        }
        s.readStaff = { schools, _ in schools.map { StaffMember(schoolId: $0.id, name: "Pat Example", first: "Pat", last: "Example", title: "Teacher", department: "") } }
        _ = await s.checkAlerts()
        XCTAssertEqual(s.activeAlerts, [])
        XCTAssertTrue(s.liveStaff.isEmpty)
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        await s.schoolChanged()
        XCTAssertTrue(asked.contains("north"))
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"])
        XCTAssertEqual(s.liveStaff.map(\.schoolId), ["north"], "its staff list was not read")
    }

    /// Two children at two schools: looking at the other one's school and
    /// coming back, with no signal by then.
    func testAnotherSchoolsClosingIsKept() async throws {
        let s = try store()
        defer { clean() }
        var offline = false
        s.fetch = { [old] r in
            if offline { throw URLError(.notConnectedToInternet) }
            let own = #"{"id":81,"status":"North School will be closed tomorrow, January 12.","publishing_at":"2027-01-11T15:00:00-05:00"}"#
            return (Data("{\"live_feeds\":[\(r.url?.lastPathComponent == "north" ? own + "," + old : old)]}".utf8), ok)
        }
        s.readStaff = { _, _ in [] }
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        await s.schoolChanged()
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"])
        UserDefaults.standard.set("west", forKey: "defaultSchoolId")
        await s.schoolChanged()
        XCTAssertEqual(s.activeAlerts, [], "that is the other school's")
        // Opened again with West picked: nothing to tell West about.
        let again = try store()
        again.fetch = s.fetch
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        _ = await s.checkAlerts()
        again.loadClosings()
        UserDefaults.standard.set("west", forKey: "defaultSchoolId")
        let told = await again.checkAlerts()
        XCTAssertEqual(told, [], "North's closing would be told as West's")
        offline = true
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        await s.schoolChanged()
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"], "the closing is gone")
    }

    /// The district edits its closing post into "open", or takes it down for
    /// another. Whoever saw the closing should be told.
    func testAClosingThatIsEditedIntoOpenIsNews() async throws {
        let s = try store()
        defer { clean() }
        var post = closing
        s.fetch = { [old] _ in (Data("{\"live_feeds\":[\(post),\(old)]}".utf8), ok) }
        _ = await s.checkAlerts()
        XCTAssertEqual(s.activeAlerts.map(\.kind), ["closed"])
        post = #"{"id":77,"status":"All schools will be open tomorrow, January 12.","publishing_at":"2027-01-11T15:00:00-05:00"}"#
        let new = await s.checkAlerts()
        XCTAssertEqual(new.map(\.kind), ["open"])
        XCTAssertEqual(s.activeAlerts.map(\.was), ["closed"])
        _ = await s.checkAlerts()
        XCTAssertEqual(s.activeAlerts.map(\.was), ["closed"], "and it stays news")
    }

    /// Picking the same district again reads it again. What the copy here knew
    /// about a break under way still counts.
    func testPickingTheSameDistrictAgainKeepsABreakUnderWay() async throws {
        let s = try store()
        defer { clean(); s.clearDistrict() }
        s.fetch = { [old] _ in (Data("{\"live_feeds\":[\(old)]}".utf8), ok) }
        let bare = district(901)
        var full = bare
        full.calendar.append(CalendarEntry(date: "2027-01-04", endDate: "2027-01-15", title: "Winter Break", rawTitle: "Winter Break", kind: "break",
                                           scope: "district", schoolIds: [], allDay: true, startTime: nil, url: ""))
        // A feed that lists only what is still to come.
        var coming = bare
        coming.calendar = bare.calendar.filter { $0.date > "2027-01-11" }
        let ref = DistrictRef(o: 901, n: "District 901", s: "NJ", u: nil, k: 2)
        s.readDistrict = { _, _, _ in full }
        _ = await s.useDistrict(ref)
        s.readDistrict = { _, _, _ in coming }
        _ = await s.useDistrict(ref)
        let engine = try XCTUnwrap(s.engine)
        XCTAssertEqual(engine.dayInfo(try XCTUnwrap(engine.parsePackDate("2027-01-12")), school: nil).kind, .closed)
    }

    /// The staff list of the school picked first can arrive last.
    func testASlowStaffListDoesNotReplaceTheNewSchools() async throws {
        let s = try store()
        defer { clean() }
        s.fetch = { [old] _ in (Data("{\"live_feeds\":[\(old)]}".utf8), ok) }
        let held = Held()
        s.readStaff = { schools, _ in
            if schools.first?.id == "north" { _ = try? await held.next() }
            return schools.map { StaffMember(schoolId: $0.id, name: "Pat Example", first: "Pat", last: "Example", title: "Teacher", department: "") }
        }
        UserDefaults.standard.set("north", forKey: "defaultSchoolId")
        let slow = Task { await s.refreshStaff() }
        await settle { held.waiting.count == 1 }
        UserDefaults.standard.set("west", forKey: "defaultSchoolId")
        await s.refreshStaff()
        held.waiting[0].resume(returning: Data())
        await slow.value
        XCTAssertEqual(s.liveStaff.map(\.schoolId), ["west"])
    }

    /// Picking a second district while the first is still being read, and an
    /// old district's refresh that finishes after both.
    func testOnlyTheLastDistrictPickedIsKept() async throws {
        let s = try store()
        defer { clean(); s.clearDistrict() }
        let held = Held()
        s.fetch = { [old] _ in (Data("{\"live_feeds\":[\(old)]}".utf8), ok) }
        s.readDistrict = { [self] info, _, _ in
            if info.orgId == 901 { _ = try await held.next() }
            return district(info.orgId)
        }
        let slow = Task { await s.useDistrict(DistrictRef(o: 901, n: "A", s: nil, u: nil, k: nil)) }
        await settle { held.waiting.count == 1 }
        let problem = await s.useDistrict(DistrictRef(o: 902, n: "B", s: nil, u: nil, k: nil))
        XCTAssertNil(problem)
        held.waiting[0].resume(returning: Data())
        _ = await slow.value
        XCTAssertEqual(s.chosenDistrictOrgId, 902)
        XCTAssertEqual(s.pack?.district.orgId, 902)
        let again = KnowledgeStore()
        again.load()
        XCTAssertTrue(again.pack == nil || again.pack?.district.orgId == 902, "the phone holds \(again.pack?.district.orgId ?? 0)")
    }
}
