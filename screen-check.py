# Temporary. Runs only inside the "screen-check" build, on a throwaway copy:
# makes the app open straight on one screen so each can be photographed.
import re, sys
root = "tools/ios/EdisonParent/"

def edit(name, pairs):
    p = root + name
    s = open(p, encoding="utf-8").read()
    for a, b in pairs:
        if s.count(a) != 1:
            sys.exit(f"{name}: expected one match for {a!r}, found {s.count(a)}")
        s = s.replace(a, b)
    open(p, "w", encoding="utf-8").write(s)

edit("EdisonParentApp.swift", [("            HomeView()\n", "            ShotRoot()\n")])
with open(root + "EdisonParentApp.swift", "a", encoding="utf-8") as f:
    f.write(r'''
enum Shot {
    static let name = ProcessInfo.processInfo.environment["SHOT"] ?? ""
    static let text = ProcessInfo.processInfo.environment["SHOT_TEXT"] ?? ""
}

struct ShotRoot: View {
    @EnvironmentObject var store: KnowledgeStore
    @EnvironmentObject var practice: PracticeStore
    @State private var deckId: UUID?
    @State private var note = ""

    var body: some View {
        Group {
            switch Shot.name {
            case "ask":      NavigationStack { ContentView() }
            case "calendar": NavigationStack { CalendarView() }
            case "practice": NavigationStack { PracticeView() }
            case "study":
                if let deckId { NavigationStack { StudyView(deckId: deckId) } } else { ProgressView() }
            case "packs":    PackPickerView()
            case "lessons":  LessonMakerView()
            case "settings": SettingsView()
            case "picker":   DistrictPickerView()
            case "time":     ScrollView { Text(note).font(.callout.monospaced()).padding() }
            default:         HomeView()
            }
        }
        .safeAreaInset(edge: .bottom) { if !note.isEmpty && Shot.name != "time" { Text(note).font(.caption) } }
        .task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Shot.name == "study" || Shot.text == "decks", let p = PackLibrary.all.first {
                let d = PackLibrary.deck(from: p)
                practice.add(d)
                deckId = d.id
            }
            if Shot.name == "time" {
                func ms(_ what: String, _ work: () -> Void) {
                    let t = Date(); work()
                    note += "\(Int(Date().timeIntervalSince(t) * 1000)) ms  \(what)\n"
                }
                ms("load the list of districts") { _ = DistrictDirectory.all.count }
                ms("search magnet") { _ = DistrictDirectory.search("magnet") }
                ms("search hogsmeade") { _ = DistrictDirectory.search("hogsmeade") }
                ms("short names of districts") { _ = DistrictDirectory.places.count }
                if let e = store.engine {
                    for q in ["Is there school tomorrow?", "Is there school on March 31, 2027 in Edison Township?",
                              "Is there school on March 31, 2027 at Edison Academy?",
                              "Is there school on March 31, 2027 in Edison Township?",
                              "Is there school at Edison Academy and JPS on March 31, 2027?"] {
                        ms(q) { _ = e.answer(q, today: Date(), defaultSchoolId: "") }
                    }
                } else { note += "no engine\n" }
            }
            if Shot.name == "district" {
                if let ref = DistrictDirectory.search(Shot.text).first {
                    note = await store.useDistrict(ref) ?? ""
                } else { note = "no such district" }
            }
        }
    }
}
''')

edit("ContentView.swift", [(
    "        .safeAreaInset(edge: .bottom) { composer }\n",
    "        .safeAreaInset(edge: .bottom) { composer }\n"
    "        .task {\n"
    "            guard Shot.name == \"ask\", !Shot.text.isEmpty else { return }\n"
    "            try? await Task.sleep(nanoseconds: 3_000_000_000)\n"
    "            for q in Shot.text.components(separatedBy: \"|\") { ask(q) }\n"
    "        }\n")])
edit("CalendarView.swift", [(
    "        .navigationTitle(\"Calendar\")\n",
    "        .navigationTitle(\"Calendar\")\n"
    "        .task {\n"
    "            guard Shot.name == \"calendar\", !Shot.text.isEmpty else { return }\n"
    "            try? await Task.sleep(nanoseconds: 2_000_000_000)\n"
    "            let f = DateFormatter()\n"
    "            f.calendar = cal\n"
    "            f.timeZone = cal.timeZone\n"
    "            f.locale = Locale(identifier: \"en_US_POSIX\")\n"
    "            f.dateFormat = \"yyyy-MM-dd\"\n"
    "            if let d = f.date(from: Shot.text) { month = d; selected = d }\n"
    "        }\n")])
edit("DistrictPickerView.swift", [("@State private var query = \"\"", "@State private var query = Shot.name == \"picker\" ? Shot.text : \"\"")])
edit("PracticeView.swift", [("@State private var typed = \"\"", "@State private var typed = Shot.name == \"lessons\" ? Shot.text : \"\"")])
print("ready")
