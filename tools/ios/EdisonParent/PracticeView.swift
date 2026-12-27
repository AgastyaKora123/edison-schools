//
//  PracticeView.swift
//  Schoolo
//
//  The decks, making one, and studying it.
//
//  Three screens, deliberately plain. The work of learning is the recall,
//  not the interface, and anything that makes a card take longer to answer
//  is in the way.
//

import SwiftUI

// MARK: - The list of decks

struct PracticeView: View {

    @EnvironmentObject private var practice: PracticeStore
    @State private var showNew = false
    @State private var showPacks = false
    @State private var showLessons = false

    var body: some View {
        Group {
            if practice.decks.isEmpty {
                empty
            } else {
                list
            }
        }
        .navigationTitle("Practice")
        .navigationBarTitleDisplayMode(.inline)
        // A phone that is full used to lose the decks without a word.
        .safeAreaInset(edge: .top) {
            if let problem = practice.loadError {
                Text(problem)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.18))
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showNew = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New deck")
            }
        }
        .sheet(isPresented: $showNew) { NewDeckView().environmentObject(practice) }
        .sheet(isPresented: $showPacks) { PackPickerView().environmentObject(practice) }
        .sheet(isPresented: $showLessons) { LessonMakerView().environmentObject(practice) }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("Nothing to practice yet", systemImage: "rectangle.stack")
        } description: {
            Text("Paste your notes and this turns them into questions. It reads the way people already write them - \"Mitochondria - the powerhouse of the cell\".")
        } actions: {
            // Typing out notes is the slowest way in, so it is no longer the
            // first thing offered. Naming a topic takes seconds.
            if !LessonLibrary.all.isEmpty {
                Button { showLessons = true } label: {
                    Text("Name a topic and a grade").foregroundStyle(Color(.systemBackground))
                }
                    .buttonStyle(.borderedProminent)
            }
            Button("Add your notes") { showNew = true }
            // Somebody who opens this the night before a test with nothing
            // written down needs a way in that is not "go and write notes".
            if !PackLibrary.all.isEmpty {
                Button("Pick a ready-made set") { showPacks = true }
            }
        }
    }

    private var list: some View {
        List {
            ForEach(practice.decks) { deck in
                NavigationLink {
                    StudyView(deckId: deck.id).environmentObject(practice)
                } label: {
                    row(deck)
                }
            }
            .onDelete { idx in
                for i in idx { practice.remove(practice.decks[i]) }
            }

            Section {
                if !LessonLibrary.all.isEmpty {
                    Button {
                        showLessons = true
                    } label: {
                        Label("Name a topic and a grade", systemImage: "sparkles.rectangle.stack")
                    }
                }
                if !PackLibrary.all.isEmpty {
                    Button {
                        showPacks = true
                    } label: {
                        Label("Add a ready-made set", systemImage: "square.stack.3d.up")
                    }
                }
            }

            Section {
                Text("Decks are kept on this phone only. Nothing is uploaded, which also means losing the phone loses the decks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ deck: Deck) -> some View {
        let due = deck.due(on: Date()).count
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(deck.name).font(.system(.headline, design: .serif))
                Spacer()
                if due > 0 {
                    Text("\(due)")
                        .font(.caption.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor))
                        // The accent is pale in the dark, where white on it is hard to read.
                        .foregroundStyle(Color(.systemBackground))
                }
            }
            Text("\(deck.cards.count) cards · \(deck.learned) learned")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Making one

struct NewDeckView: View {

    @EnvironmentObject private var practice: PracticeStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var notes = ""

    private var parsed: NotesParser.Result { NotesParser.parse(notes) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Biology - cells", text: $name)
                }

                Section {
                    TextEditor(text: $notes)
                        .frame(minHeight: 180)
                        .font(.body)
                } header: {
                    Text("Your notes")
                } footer: {
                    Text("One per line, a term then its meaning. A dash, a colon or an equals sign between them all work.")
                }

                if !notes.isEmpty {
                    Section("Found \(parsed.cards.count) questions") {
                        ForEach(parsed.cards.prefix(6)) { c in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.front).font(.subheadline.weight(.semibold))
                                Text(c.back).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if parsed.cards.count > 6 {
                            Text("and \(parsed.cards.count - 6) more")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    // Said out loud rather than silently dropped: finding out
                    // at the test that half the notes never made it is the
                    // worst possible moment.
                    if !parsed.skipped.isEmpty {
                        Section("Couldn't read \(parsed.skipped.count)") {
                            ForEach(Array(parsed.skipped.prefix(4).enumerated()), id: \.offset) { _, line in
                                Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Text("These had no term and meaning in them - headings and notes-to-self usually. Add a dash or a colon if one should be a question.")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .navigationTitle("New deck")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let title = name.trimmingCharacters(in: .whitespaces)
                        practice.add(Deck(name: title.isEmpty ? "Untitled" : title,
                                          cards: parsed.cards))
                        dismiss()
                    }
                    .disabled(parsed.cards.isEmpty)
                }
            }
        }
    }
}

// MARK: - Studying

struct StudyView: View {

    @EnvironmentObject private var practice: PracticeStore
    let deckId: UUID

    @State private var queue: [Card] = []
    @State private var showingBack = false
    @State private var done = 0

    private var deck: Deck? { practice.deck(deckId) }

    var body: some View {
        Group {
            if let card = queue.first {
                studying(card)
            } else {
                finished
            }
        }
        .navigationTitle(deck?.name ?? "Practice")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if queue.isEmpty && done == 0 { queue = deck?.due(on: Date()) ?? [] } }
    }

    private func studying(_ card: Card) -> some View {
        VStack(spacing: 20) {
            Spacer()

            VStack(spacing: 18) {
                Text(card.front)
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if showingBack {
                    Divider()
                    Text(card.back)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(26)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )

            Spacer()

            if showingBack {
                // Two answers only. "Sort of" is the option everybody picks,
                // and it tells the scheduler nothing.
                HStack(spacing: 12) {
                    Button { answer(correct: false) } label: {
                        Label("Not yet", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)

                    Button { answer(correct: true) } label: {
                        Label("Got it", systemImage: "checkmark")
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            } else {
                Button { showingBack = true } label: {
                    Text("Show answer").foregroundStyle(Color(.systemBackground))
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
            }

            Text("\(queue.count) left")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(20)
    }

    private var finished: some View {
        ContentUnavailableView {
            Label(done > 0 ? "Done for now" : "Nothing due", systemImage: "checkmark.circle")
        } description: {
            Text(done > 0
                 ? "\(done) answered. The ones you got wrong come back today; the rest come back later."
                 : "Everything in this deck has been answered recently. Come back tomorrow.")
        }
    }

    private func answer(correct: Bool) {
        guard var card = queue.first, let deck else { return }
        if correct { card.markCorrect(on: Date()) } else { card.markWrong(on: Date()) }
        practice.update(card, in: deck)

        queue.removeFirst()
        // A card got wrong is not finished with: back to the end of today's
        // queue, so the session ends when you actually know them.
        if !correct { queue.append(card) }
        done += 1
        showingBack = false
    }
}

// MARK: - The ready-made sets

/// New in 1.3. Picking one copies it into this person's own decks - see the
/// note at the top of PracticePacks.swift for why it is a copy and not a
/// reference.
struct PackPickerView: View {

    @EnvironmentObject private var practice: PracticeStore
    @Environment(\.dismiss) private var dismiss

    private var packs: [PracticePack] { PackLibrary.all }

    private func alreadyAdded(_ pack: PracticePack) -> Bool {
        practice.decks.contains { $0.packId == pack.id }
    }

    var body: some View {
        NavigationStack {
            Group {
                if packs.isEmpty {
                    ContentUnavailableView {
                        Label("No ready-made sets", systemImage: "tray")
                    } description: {
                        Text("This copy of the app did not ship with any. Your own notes still work.")
                    }
                } else {
                    List {
                        ForEach(packs) { pack in
                            Button { add(pack) } label: { row(pack) }
                                .disabled(alreadyAdded(pack))
                        }

                        Section {
                            Text("Adding a set copies it into your own decks. Your progress is then yours and stays put, even when the app is updated.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Ready-made sets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func row(_ pack: PracticePack) -> some View {
        let added = alreadyAdded(pack)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(pack.subject.uppercased())
                    .font(.caption2.weight(.heavy))
                    .kerning(1.2)
                    .foregroundStyle(.secondary)
                Spacer()
                if added {
                    Label("Added", systemImage: "checkmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                }
            }
            Text(pack.name)
                .font(.system(.headline, design: .serif))
                .foregroundStyle(added ? .secondary : .primary)
            Text(pack.note)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(pack.cards.count) cards")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
        .multilineTextAlignment(.leading)
    }

    private func add(_ pack: PracticePack) {
        guard !alreadyAdded(pack) else { return }
        practice.add(PackLibrary.deck(from: pack))
        dismiss()
    }
}

// MARK: - Name a topic and a grade

/// The quickest way in. Type roughly what the topic is, say which grade, and
/// get a set of questions - maths worked out on the spot so it never runs out,
/// everything else written in advance.
struct LessonMakerView: View {

    @EnvironmentObject private var practice: PracticeStore
    @Environment(\.dismiss) private var dismiss

    /// Remembered between visits: a child is in one grade all year, and
    /// picking it every single time would be a small daily annoyance.
    @AppStorage("lessonGrade") private var grade: Int = 5
    @State private var typed = ""

    private var grades: [Int] { LessonLibrary.grades }

    private var matches: [LessonTopic] {
        LessonLibrary.search(typed, grade: grade)
    }

    private var nothingFound: String {
        let others = LessonLibrary.grades(for: typed)
        guard !others.isEmpty else {
            return "There is no set on \"\(typed)\" yet. Try a simpler word, or write your own notes."
        }
        let list = others.map(String.init).joined(separator: ", ")
        return "\"\(typed)\" is here for \(others.count == 1 ? "grade" : "grades") \(list). Change the grade to see it."
    }

    var body: some View {
        NavigationStack {
            Group {
                if LessonLibrary.all.isEmpty {
                    ContentUnavailableView {
                        Label("No topics", systemImage: "tray")
                    } description: {
                        Text("This copy of the app did not ship with any. Your own notes still work.")
                    }
                } else {
                    List {
                        Section {
                            Picker("Grade", selection: $grade) {
                                ForEach(grades, id: \.self) { g in
                                    Text("Grade \(g)").tag(g)
                                }
                            }
                        }

                        if matches.isEmpty {
                            Section {
                                Text(nothingFound)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Section {
                                ForEach(matches) { topic in
                                    Button { add(topic) } label: { row(topic) }
                                }
                            }
                        }

                        Section {
                            Text("A topic becomes a deck of your own, so your progress stays put even when the app is updated. Math topics make different questions every time you ask.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .searchable(text: $typed, prompt: "fractions, planets, times tables…")
                }
            }
            .navigationTitle("Make a lesson")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func row(_ topic: LessonTopic) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(topic.subject.uppercased())
                .font(.caption2.weight(.heavy))
                .kerning(1.2)
                .foregroundStyle(.secondary)
            Text(topic.name)
                .font(.system(.headline, design: .serif))
            Text(topic.make != nil
                 ? "20 questions, different every time"
                 : "\((topic.cards ?? []).count) cards")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let note = topic.note {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
        .multilineTextAlignment(.leading)
    }

    private func add(_ topic: LessonTopic) {
        // A fresh seed each time, so asking twice gives two different sets.
        let seed = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970))
        guard let made = LessonLibrary.make(topicId: topic.id,
                                            grade: grade,
                                            count: 20,
                                            seed: seed == 0 ? 1 : seed),
              !made.cards.isEmpty else { return }
        practice.add(LessonLibrary.deck(from: made))
        dismiss()
    }
}
