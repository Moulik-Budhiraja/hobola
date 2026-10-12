import SwiftUI

struct PeopleView: View {
    let model: AppModel
    let library: Library

    @State private var showsPassing = false

    var body: some View {
        let speakers = model.activeSpeakers
        let unnamed = speakers
            .filter { $0.number != nil && $0.name == nil && !$0.isMe }
            .sorted { stats($0).seconds > stats($1).seconds }
        let named = speakers
            .filter { $0.number != nil && ($0.name != nil || $0.isMe) }
            .sorted { ($0.isMe ? 1 : 0, lastHeard($0)) > ($1.isMe ? 1 : 0, lastHeard($1)) }
        let passing = speakers.filter(\.isProvisional).sorted { lastHeard($0) > lastHeard($1) }

        Page {
            Text("People")
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .padding(.top, 12)

            if !unnamed.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Not named yet")
                        .font(Theme.headline)
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: 3),
                        alignment: .leading, spacing: 16
                    ) {
                        ForEach(unnamed) { speaker in
                            UnnamedCard(model: model, speaker: speaker, stats: stats(speaker))
                        }
                    }
                }
                .padding(.top, 40)
            }

            if !named.isEmpty {
                PeopleTable(model: model, library: library, speakers: named) {
                    Text("Named").font(Theme.headline)
                }
                .padding(.top, 40)
            }

            if !passing.isEmpty {
                HStack(spacing: 12) {
                    Text("\(passing.count) passing voice\(passing.count == 1 ? "" : "s")")
                        .font(Theme.subheadline)
                        .foregroundStyle(.tertiary)
                    LinkButton(showsPassing ? "Hide" : "Show", font: Theme.subheadline) { showsPassing.toggle() }
                }
                .padding(.top, 16)
                if showsPassing {
                    PeopleTable(model: model, library: library, speakers: passing) {
                        Text("Passing voices").font(Theme.headline)
                    }
                    .padding(.top, 16)
                }
            }
        }
    }

    private func stats(_ speaker: SpeakerProfile) -> Library.PersonStats {
        library.people[speaker.id] ?? Library.PersonStats(seconds: speaker.speechSeconds, lastHeard: speaker.lastSeen)
    }

    private func lastHeard(_ speaker: SpeakerProfile) -> Date {
        max(stats(speaker).lastHeard, speaker.lastSeen)
    }
}

private struct UnnamedCard: View {
    let model: AppModel
    let speaker: SpeakerProfile
    let stats: Library.PersonStats

    @State private var isNaming = false
    @Environment(Navigation.self) private var navigation

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                navigation.push(.person(speaker.id))
            } label: {
                HStack(spacing: 8) {
                    Avatar(speaker: speaker, size: 24)
                    Text(speaker.displayName)
                        .font(Theme.headline)
                    Spacer(minLength: 4)
                    Text("\(stats.notes) note\(stats.notes == 1 ? "" : "s") · \(Format.minutes(max(stats.seconds, speaker.speechSeconds)))")
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let quote = stats.quote {
                HStack(alignment: .top, spacing: 8) {
                    PlayButton { model.play(quote.segmentId, turnIndex: quote.turnIndex) }
                    Text("\"\(quote.text)\"")
                        .font(Theme.body)
                        .lineSpacing(3)
                        .foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(3)
                        .padding(.top, 3)
                }
            }

            HStack(spacing: 16) {
                LinkButton("Name…") { isNaming = true }
                    .popover(isPresented: $isNaming, arrowEdge: .bottom) {
                        SpeakerEditor(speaker: speaker, model: model)
                    }
                MergeMenu(model: model, speaker: speaker)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct PeopleTable<Header: View>: View {
    let model: AppModel
    let library: Library
    let speakers: [SpeakerProfile]
    @ViewBuilder let header: () -> Header

    @Environment(Navigation.self) private var navigation

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                header()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    Text("Notes").frame(width: 120, alignment: .trailing)
                    Text("Talk time").frame(width: 120, alignment: .trailing)
                    Text("Last heard").frame(width: 140, alignment: .trailing)
                }
                .font(Theme.caption)
                .foregroundStyle(.tertiary)
            }
            .frame(height: 28)
            .overlay(alignment: .bottom) { Theme.separator.frame(height: 1) }

            ForEach(speakers) { speaker in
                let stats = library.people[speaker.id] ?? Library.PersonStats()
                let lastHeard = max(stats.lastHeard, speaker.lastSeen)
                Button {
                    navigation.push(.person(speaker.id))
                } label: {
                    HStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Avatar(speaker: speaker, size: 24)
                            Text(speaker.name ?? speaker.displayName)
                                .font(Theme.body)
                            if speaker.isMe { MeTag() }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Group {
                            Text("\(stats.notes)").frame(width: 120, alignment: .trailing)
                            Text(Format.duration(max(stats.seconds, speaker.speechSeconds)))
                                .frame(width: 120, alignment: .trailing)
                            Text(isNow(lastHeard) ? "Now" : Format.lastTalked(lastHeard))
                                .frame(width: 140, alignment: .trailing)
                        }
                        .font(Theme.body)
                        .foregroundStyle(.primary.opacity(0.8))
                    }
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) { Theme.rowSeparator.frame(height: 1) }
            }
        }
    }

    private func isNow(_ date: Date) -> Bool {
        library.live != nil && Date().timeIntervalSince(date) < Library.liveWindow
    }
}

struct PersonView: View {
    let model: AppModel
    let library: Library
    let speaker: SpeakerProfile

    @State private var isRenaming = false
    @Environment(Navigation.self) private var navigation

    var body: some View {
        let stats = library.people[speaker.id] ?? Library.PersonStats()
        let threads = library.threads.filter { $0.contains(speaker.id) }
        let firstName = speaker.displayName

        Page(showsBack: true, backTitle: navigation.backTitle(library, model)) {
            HStack(alignment: .center, spacing: 16) {
                Avatar(speaker: speaker, size: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(speaker.displayName)
                        .font(Theme.pageTitle)
                        .tracking(-0.68)
                    Text(subtitle(stats))
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                HStack(spacing: 8) {
                    Button {
                        if let quote = stats.quote { model.play(quote.segmentId, turnIndex: quote.turnIndex) }
                    } label: {
                        Label("Voice", systemImage: "play.fill")
                    }
                    .disabled(stats.quote == nil)
                    Button("Rename") { isRenaming = true }
                        .popover(isPresented: $isRenaming, arrowEdge: .bottom) {
                            SpeakerEditor(speaker: speaker, model: model)
                        }
                    Menu("Merge into…") {
                        ForEach(mergeTargets) { target in
                            Button(target.displayName) { model.merge(speaker.id, into: target.id) }
                        }
                    }
                    .menuIndicator(.hidden)
                    .disabled(mergeTargets.isEmpty)
                    .fixedSize()
                }
            }
            .padding(.top, 12)

            NoteTable(threads: threads, peopleTitle: "Also there", excluding: speaker.id) {
                Text("Notes with \(firstName)")
                    .font(Theme.headline)
                    .foregroundStyle(.primary)
            }
            .padding(.top, 40)
        }
    }

    private var mergeTargets: [SpeakerProfile] {
        model.activeSpeakers.filter { $0.id != speaker.id && !$0.isProvisional }
    }

    private func subtitle(_ stats: Library.PersonStats) -> String {
        let notes = "\(stats.notes) note\(stats.notes == 1 ? "" : "s")"
        let talk = Format.duration(max(stats.seconds, speaker.speechSeconds))
        if speaker.isMe { return "\(notes) · \(talk)" }
        let lastHeard = max(stats.lastHeard, speaker.lastSeen)
        return "\(notes) · \(talk) together · last heard \(Format.lastTalked(lastHeard).lowercasedFirstWord)"
    }
}

/// A "Merge into…" link with a menu of speakers.
private struct MergeMenu: View {
    let model: AppModel
    let speaker: SpeakerProfile

    var body: some View {
        let targets = model.activeSpeakers.filter { $0.id != speaker.id && !$0.isProvisional }
        Menu {
            if let me = targets.first(where: \.isMe) {
                Button("Me") { model.merge(speaker.id, into: me.id) }
                Divider()
            }
            ForEach(targets.filter { !$0.isMe }) { target in
                Button(target.displayName) { model.merge(speaker.id, into: target.id) }
            }
        } label: {
            Text("Merge into…")
                .font(Theme.body)
                .foregroundStyle(targets.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Theme.live))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(targets.isEmpty)
    }
}

private struct MeTag: View {
    var body: some View {
        Text("Me")
            .font(Theme.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 1)
            .padding(.horizontal, 6)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct PlayButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 8))
                .foregroundStyle(.primary)
                .frame(width: 24, height: 24)
                .background(Theme.windowBackground, in: Circle())
                .shadow(color: .black.opacity(0.12), radius: 0.5)
                .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
        }
        .buttonStyle(.plain)
        .help("Play clip")
    }
}

struct ReviewView: View {
    let model: AppModel
    let library: Library

    @Environment(Navigation.self) private var navigation

    var body: some View {
        Page {
            Text("To review")
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .padding(.top, 12)

            if library.reviews.isEmpty {
                Text("Nothing to review")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
                    .padding(.top, 32)
            } else {
                VStack(alignment: .leading, spacing: 32) {
                    ForEach(library.reviews) { review in
                        VStack(alignment: .leading, spacing: 12) {
                            if let thread = library.thread(review.threadId) {
                                Button {
                                    navigation.push(.note(thread.id))
                                } label: {
                                    Text(thread.title).font(Theme.headline)
                                }
                                .buttonStyle(.plain)
                            }
                            ReviewCard(model: model, review: review)
                        }
                        .frame(maxWidth: 600, alignment: .leading)
                    }
                }
                .padding(.top, 32)
            }
        }
    }
}

private extension String {
    /// "Yesterday" → "yesterday", for use mid-sentence.
    var lowercasedFirstWord: String { self == "Yesterday" ? "yesterday" : self }
}
