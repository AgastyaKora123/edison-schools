//
//  DistrictPickerView.swift
//  EdisonParent
//
//  Choose a district. The app then reads that district's own published
//  calendar and answers from it.
//
//  Reading a calendar takes a few seconds and a hundred-school district takes
//  longer, so the wait says what it is doing rather than spinning. A parent
//  who can see "Reading the calendar (18 of 73)" waits; a parent looking at a
//  bare spinner decides the app is broken.
//

import SwiftUI

struct DistrictPickerView: View {

    @EnvironmentObject var store: KnowledgeStore
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var failure: String?

    private var results: [DistrictRef] {
        DistrictDirectory.search(query)
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.isBuildingDistrict {
                    building
                } else {
                    list
                }
            }
            .navigationTitle("Your district")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .disabled(store.isBuildingDistrict)
                }
            }
        }
    }

    // MARK: - Waiting

    private var building: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(store.buildStep ?? "Working")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("Reading the district's published calendar. This happens once.")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - The list

    private var list: some View {
        List {
            if DistrictDirectory.all.isEmpty {
                Section {
                    Text("The list of districts is missing from this build of the app.")
                        .foregroundStyle(.secondary)
                }
            }

            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }

            if !store.chosenDistrictName.isEmpty {
                Section("Currently") {
                    Text(store.chosenDistrictName)
                    Button("Go back to the district the app came with", role: .destructive) {
                        store.clearDistrict()
                        dismiss()
                        Task { await settle() }
                    }
                }
            }

            if query.isEmpty {
                Section {
                    Text("Type the name of your district. There are \(DistrictDirectory.all.count) of them.")
                        .foregroundStyle(.secondary)
                }
            } else if results.isEmpty {
                Section {
                    Text("No district here matches \"\(query)\".")
                        .foregroundStyle(.secondary)
                    Text("Check the spelling, or try just the town's name. If it still isn't listed, this app can't read that district yet.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Section {
                    if !DistrictDirectory.isExact(query, results) {
                        Text("Nothing is spelled exactly that way. These are close.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if results.contains(where: DistrictDirectory.sharesName) {
                        Text("Some districts share a name, and not every one has its state here. Settings lists the schools once you pick one, so you can tell if it's yours.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(results) { d in
                        Button {
                            choose(d)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.display)
                                    .foregroundStyle(.primary)
                                if d.schoolCount > 0 {
                                    Text(detail(d))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            if !query.trimmingCharacters(in: .whitespaces).isEmpty, let u = SchoolRequest.url(for: query) {
                Section {
                    Link("Request my school", destination: u)
                } footer: {
                    Text("Yours isn't here? This opens an email to \(SchoolRequest.address) with the name filled in. Nothing goes until you send it.")
                }
            }
        }
        .searchable(text: $query, prompt: "District name")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
    }

    /// "6 schools", and the one that was typed, where the district's own name
    /// doesn't say it is the right row.
    private func detail(_ d: DistrictRef) -> String {
        let has = DistrictDirectory.ownSchool(d, query)?.name ?? ""
        return "\(d.schoolCount) schools" + (has.isEmpty ? "" : ", including \(has)")
    }

    private func choose(_ d: DistrictRef) {
        failure = nil
        Task {
            if let problem = await store.useDistrict(d) {
                failure = problem
            } else {
                // A different district means a different calendar, so every
                // queued reminder is now about the wrong schools.
                dismiss()
                await settle()
            }
        }
    }

    /// Another district's calendar is in use from here on.
    private func settle() async {
        await store.rescheduleDayBeforeReminders()
        // Its closings and staff too, not at the next launch.
        let new = await store.schoolChanged()
        await ClosingNotifier.notify(new)
    }
}
