import SwiftUI

/// The menu bar panel: what Hobola is doing, today's live transcript, and the
/// way into the main window. It is drawn like the window: the same surfaces,
/// icon buttons and pill.
struct MenuContentView: View {
    let model: AppModel

    @AppStorage(AppModel.showLiveTranscriptKey) private var showsTranscript = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if DEBUG
            let _ = DebugCounters.panelBodies += 1
        #endif
        VStack(spacing: 0) {
            header
            let arrived = model.arrivedSpeakers.prefix(2)
            if !arrived.isEmpty {
                VStack(spacing: 8) {
                    ForEach(Array(arrived)) { speaker in
                        BriefCard(
                            model: model, speaker: speaker,
                            dismiss: { model.dismissArrival(speaker.id) },
                            open: { id in
                                dismiss()
                                MainWindowController.shared.show(model, route: .note(id))
                            })
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            let lines = model.todayLines
            if showsTranscript && (!lines.isEmpty || model.partialText != nil) {
                Theme.separator.frame(height: 1)
                TranscriptTextView(
                    lines: lines,
                    partialText: model.partialText,
                    menu: { line, editSpeaker in lineMenu(line: line, model: model, editSpeaker: editSpeaker) },
                    editor: { AnyView(SpeakerEditor(speaker: $0, model: model)) }
                )
                .frame(height: 320)
                .background(Theme.paneBackground)
            }
            Theme.separator.frame(height: 1)
            footer
        }
        .frame(width: 410)
        .background(Theme.windowBackground)
        .onAppear { model.sawArrivals() }
    }

    private var header: some View {
        let state = headerState
        return HStack(spacing: 10) {
            Circle()
                .fill(state.dot)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.title)
                    .font(Theme.headline)
                    .lineLimit(1)
                if let subtitle = state.subtitle {
                    Text(subtitle)
                        .font(Theme.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                switch model.status {
                case .needsMicrophoneAccess:
                    IconButton(symbol: "mic.slash", help: "Open Microphone Settings") { model.openMicrophoneSettings() }
                case .loadingModels, .failed:
                    IconButton(symbol: "pause.fill", help: "Pause") {}
                        .disabled(true)
                default:
                    IconButton(
                        symbol: model.isUserPaused ? "play.fill" : "pause.fill",
                        help: model.isUserPaused ? "Resume" : "Pause"
                    ) { model.togglePause() }
                }
                ForgetMenu(model: model)
                MicrophoneMenu(model: model, debugName: "mic") { isOpen in
                    IconButtonLabel(symbol: "mic", isActive: isOpen)
                }
                .help("Microphone")
                IconButton(symbol: "gearshape", help: "Settings") {
                    dismiss()
                    MainWindowController.shared.show(model, route: .settings(.general))
                }
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .frame(height: 52)
    }

    /// How much was heard today, and the way into the main window.
    private var footer: some View {
        HStack {
            let seconds = model.library.todaySeconds
            if seconds > 0 {
                Text("\(Format.duration(seconds)) today")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            PillButton("Open Ebola") {
                dismiss()
                MainWindowController.shared.show(model)
            }
            // ⌘K here opens the main window with the palette: this is too narrow for its two panes.
            .background {
                Button("") {
                    dismiss()
                    MainWindowController.shared.show(model)
                    model.palette.openRoot()
                }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .frame(height: 44)
    }

    private var headerState: (dot: Color, title: String, subtitle: String?) {
        if let forgotten = model.forgotten {
            return (.secondary, "Forgotten", "The last \(ForgetMenu.name(forgotten.seconds))")
        }
        switch model.status {
        case .loadingModels(let progress):
            let subtitle = progress.flatMap { $0 < 1 ? "Downloading \(Int($0 * 100))%" : nil }
            return (.secondary, "Loading models", subtitle)
        case .needsMicrophoneAccess:
            return (.secondary, "No microphone access", nil)
        case .failed(let message):
            return (.secondary, "Couldn't start", message)
        case .paused:
            let reason: String? =
                if model.isUserPaused { nil } else if model.pauseReasons.contains(.screenLocked) {
                    "Screen is locked"
                } else { "Asleep" }
            return (.secondary, "Paused", reason)
        case .onCall(let title):
            let since = model.detectedCall.map { "Since \(Format.time($0.startedAt))" }
            return (Theme.live, "Recording \(title) call", since)
        case .listening, .hearingSpeech:
            guard let live = model.library.live, let conversation = live.conversations.last else {
                return (Theme.live, "Listening", nil)
            }
            if live.isUnsorted {
                return (Theme.live, "Listening", "Since \(Format.time(conversation.start))")
            }
            let today = live.conversations.first { Calendar.current.isDateInToday($0.start) } ?? conversation
            return (Theme.live, live.title, "Listening since \(Format.time(today.start))")
        }
    }
}

/// Deletes what was just heard, for when someone asks to go off the record.
private struct ForgetMenu: View {
    let model: AppModel

    static let choices: [TimeInterval] = [5 * 60, 15 * 60, 60 * 60]

    static func name(_ seconds: TimeInterval) -> String {
        seconds >= 3600 ? "hour" : "\(Int(seconds / 60)) minutes"
    }

    var body: some View {
        ThemedMenu(width: 200, debugName: "forget") { close in
            VStack(spacing: 0) {
                MenuSectionLabel(title: "Forget the last")
                ForEach(Self.choices, id: \.self) { seconds in
                    MenuRow(title: Self.name(seconds).capitalized, symbol: "eraser", isDestructive: true) {
                        close()
                        model.forget(last: seconds)
                    }
                }
            }
        } label: { isOpen in
            IconButtonLabel(symbol: "eraser", isActive: isOpen)
        }
        .help("Forget")
    }
}

/// Which microphone Hobola listens with, as a themed menu under any button.
struct MicrophoneMenu<Label: View>: View {
    let model: AppModel
    var debugName: String?
    @ViewBuilder let label: (_ isOpen: Bool) -> Label

    var body: some View {
        ThemedMenu(width: 280, debugName: debugName) { close in
            MicrophoneItems(model: model, close: close)
        } label: { isOpen in
            label(isOpen)
        }
    }
}

/// The system default, then every connected microphone, as themed rows.
private struct MicrophoneItems: View {
    let model: AppModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            MenuSectionLabel(title: "Microphone")
            MenuRow(
                title: "System Default", symbol: "mic", trailing: model.defaultInput?.name,
                checked: model.inputDeviceUID == nil
            ) {
                choose(nil)
            }
            MenuDivider()
            ForEach(model.inputDevices) { device in
                MenuRow(title: device.name, symbol: "mic", checked: model.inputDeviceUID == device.uid) {
                    choose(device.uid)
                }
            }
            if let uid = model.inputDeviceUID, !model.inputDevices.contains(where: { $0.uid == uid }) {
                MenuRow(title: "Not Connected", symbol: "mic.slash", checked: true) {}
            }
        }
    }

    private func choose(_ uid: String?) {
        close()
        model.chooseInputDevice(uid)
    }
}

/// The right-click menu for one transcript line: move the line to another
/// speaker, or edit the speaker it belongs to.
@MainActor
func lineMenu(line: TranscriptLine, model: AppModel, editSpeaker: @escaping () -> Void) -> NSMenu {
    let speaker = line.speaker
    let menu = NSMenu()
    let speakers = model.activeSpeakers.filter { !$0.isProvisional }

    menu.addItem(.sectionHeader(title: "Assign line to"))
    for target in speakers {
        menu.addItem(
            ClosureMenuItem(target.displayName, checked: target.id == speaker?.id) {
                model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: target.id)
            })
    }
    menu.addItem(
        ClosureMenuItem("New speaker") {
            model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: nil)
        })

    if let speaker {
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: speaker.displayName))

        let merge = NSMenuItem(title: "Merge into", action: nil, keyEquivalent: "")
        let mergeMenu = NSMenu()
        for target in speakers where target.id != speaker.id {
            mergeMenu.addItem(ClosureMenuItem(target.displayName) { model.merge(speaker.id, into: target.id) })
        }
        merge.submenu = mergeMenu
        merge.isEnabled = !mergeMenu.items.isEmpty
        menu.addItem(merge)

        menu.addItem(ClosureMenuItem("Rename…", handler: editSpeaker))
        menu.addItem(
            ClosureMenuItem(speaker.isMe ? "This isn't me" : "This is me") {
                model.setMe(speaker.id, !speaker.isMe)
            })
        if !speaker.isMe {
            menu.addItem(ClosureMenuItem("Discard Voice") { model.setDiscarded(speaker.id, true) })
        }
    }

    menu.addItem(.separator())
    menu.addItem(ClosureMenuItem("Play Clip") { model.play(line.segmentId, turnIndex: line.turnIndex) })
    menu.addItem(
        ClosureMenuItem("Copy Line") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(line.text, forType: .string)
        })
    return menu
}

/// Name a speaker, mark them as the owner, or merge them into someone else.
struct SpeakerEditor: View {
    let speaker: SpeakerProfile
    let model: AppModel
    @State private var name = ""
    /// The contact the name was picked from, until the name is typed over.
    @State private var picked: ContactsBook.Person?
    /// The name as last saved here. `speaker` can be the one the editor
    /// opened with, so it doesn't say what was saved since.
    @State private var saved: String?
    /// The suggestion the arrow keys are on.
    @State private var highlighted: Int?

    /// Contacts matching what's being typed. None once one is picked, or
    /// while the name is still the one they already have.
    private var suggestions: [ContactsBook.Person] {
        guard picked?.name != name, name != (saved ?? speaker.name ?? "") else { return [] }
        return ContactsBook.shared.matches(name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                TextField(speaker.number.map { "Speaker \($0)" } ?? "Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if let highlighted, suggestions.indices.contains(highlighted) {
                            pick(suggestions[highlighted])
                        } else {
                            saveName()
                        }
                    }
                    .onKeyPress(.downArrow) { moveHighlight(1) }
                    .onKeyPress(.upArrow) { moveHighlight(-1) }
                    .onChange(of: name) { highlighted = nil }
                let shown = suggestions
                if !shown.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, person in
                            MenuRow(
                                title: person.name, icon: AnyView(ContactFace(person: person)),
                                isActive: highlighted == index
                            ) {
                                pick(person)
                            }
                        }
                    }
                }
            }

            Toggle(
                "This is me",
                isOn: Binding(get: { speaker.isMe }, set: { model.setMe(speaker.id, $0) }))
            .toggleStyle(.hobola)
            .font(Theme.body)

            if !speaker.isMe, !speaker.isProvisional, let members = model.sharing.me?.members {
                let linked = members.first { $0.id == speaker.memberId }
                ThemedMenu(width: 240, alignment: .leading) { close in
                    let matches = model.sharing.members(matching: name.isEmpty ? speaker.displayName : name)
                    VStack(spacing: 0) {
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(matches) { member in
                                    MenuRow(
                                        title: member.displayName, symbol: "person.crop.circle",
                                        checked: member.id == speaker.memberId
                                    ) {
                                        close()
                                        model.linkMember(speaker.id, to: member.id)
                                    }
                                }
                            }
                        }
                        .scrollIndicators(.never)
                        .frame(height: min(CGFloat(matches.count) * 28, 280))
                        if linked != nil {
                            MenuDivider()
                            MenuRow(title: "Unlink", symbol: "link.badge.plus") {
                                close()
                                model.linkMember(speaker.id, to: nil)
                            }
                        }
                    }
                } label: { isOpen in
                    PillLabel(
                        title: linked.map { "Account: \($0.displayName)" } ?? "Link to Account…",
                        symbol: "person.crop.circle", isOpen: isOpen)
                }
            }

            SpeakerMergeMenu(model: model, speaker: speaker) { isOpen, _ in
                PillLabel(title: "Merge into…", symbol: "arrow.triangle.merge", isOpen: isOpen)
            }
        }
        .padding(16)
        .frame(width: 240)
        .onAppear {
            name = speaker.name ?? ""
            ContactsBook.shared.requestAccess()
        }
        .onDisappear(perform: saveName)
    }

    private func saveName() {
        if name != (saved ?? speaker.name ?? "") {
            saved = name
            model.rename(speaker.id, to: name, contactId: picked?.name == name ? picked?.id : nil)
        }
    }

    private func pick(_ person: ContactsBook.Person) {
        picked = person
        name = person.name
        saved = person.name
        highlighted = nil
        model.rename(speaker.id, to: person.name, contactId: person.id)
    }

    private func moveHighlight(_ step: Int) -> KeyPress.Result {
        let count = suggestions.count
        guard count > 0 else { return .ignored }
        highlighted = ((highlighted ?? (step > 0 ? -1 : count)) + step + count) % count
        return .handled
    }
}

/// A contact's picture, or their initial, beside their name in suggestions.
private struct ContactFace: View {
    let person: ContactsBook.Person

    var body: some View {
        Circle()
            .fill(Theme.fill)
            .frame(width: 18, height: 18)
            .overlay {
                if let photo = ContactsBook.shared.photo(person.id) {
                    Image(nsImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 18, height: 18)
                        .clipShape(Circle())
                } else {
                    Text(String(person.name.prefix(1)).uppercased())
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
    }
}

/// Speakers to merge one into, as a themed menu: you first, then everyone else.
struct SpeakerMergeMenu<Label: View>: View {
    let model: AppModel
    let speaker: SpeakerProfile
    @ViewBuilder let label: (_ isOpen: Bool, _ isEmpty: Bool) -> Label

    var body: some View {
        let targets = model.activeSpeakers.filter { $0.id != speaker.id && !$0.isProvisional }
        ThemedMenu(width: 240, alignment: .leading) { close in
            VStack(spacing: 0) {
                if let me = targets.first(where: \.isMe) {
                    MenuRow(title: "Me", symbol: "person") {
                        close()
                        model.merge(speaker.id, into: me.id)
                    }
                    MenuDivider()
                }
                let others = targets.filter { !$0.isMe }
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(others) { target in
                            MenuRow(title: target.displayName, symbol: "person") {
                                close()
                                model.merge(speaker.id, into: target.id)
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(others.count) * 28, 280))
            }
        } label: { isOpen in
            label(isOpen, targets.isEmpty)
        }
        .disabled(targets.isEmpty)
    }
}
