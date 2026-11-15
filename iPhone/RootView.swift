import AuthenticationServices
import SwiftUI

/// Signing in, then Home, laid out like Granola's: spaces and folders behind
/// the folder button, recordings and the account at the top right, and the
/// record button floating at the bottom.
struct RootView: View {
    @Environment(Account.self) private var account
    @Environment(Library.self) private var library
    @Environment(Recordings.self) private var recordings
    @Environment(Recorder.self) private var recorder
    @Environment(\.scenePhase) private var scenePhase
    @State private var navigation = Navigation()
    @State private var sheet: Sheet?

    enum Sheet: Identifiable {
        case recordings, account
        var id: Self { self }
    }

    var body: some View {
        Group {
            if account.isSignedIn {
                home
            } else {
                SignInView()
            }
        }
        .overlay(alignment: .top) { Toast(message: library.toast) }
        .onChange(of: account.isSignedIn) { _, signedIn in
            if !signedIn {
                recorder.stop()
                library.clear()
                navigation.path = []
                sheet = nil
            }
        }
        // hobola://shared-note/<id> and hobola://record, from outside the app.
        .onOpenURL { url in
            guard account.isSignedIn else { return }
            switch AppLink(url) {
            case .note(let id):
                sheet = nil
                navigation.open(.note(id))
            case .record:
                Task {
                    await recorder.start()
                    if recorder.microphoneDenied { sheet = .recordings }
                }
            case nil:
                break
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            recorder.isVisible = phase == .active
        }
        .task(id: scenePhase) {
            guard scenePhase == .active, account.isSignedIn else { return }
            ContactsBook.shared.start()
            await library.refresh()
            // Keeps upload and transcription status current while the app is
            // open, and the lists every two minutes.
            var checks = 0
            while !Task.isCancelled {
                await recordings.check()
                try? await Task.sleep(for: .seconds(30))
                checks += 1
                if checks % 4 == 0 { await library.refresh() }
            }
        }
    }

    private var home: some View {
        NavigationStack(path: $navigation.path) {
            HomeView()
                .routes()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink(value: Route.places) {
                            Image(systemName: "folder")
                        }
                        .accessibilityLabel("Spaces")
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        NavigationLink(value: Route.search("")) {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("Search")
                        Button {
                            sheet = .recordings
                        } label: {
                            Image(systemName: "waveform")
                        }
                        .accessibilityLabel("Recordings")
                        Button {
                            sheet = .account
                        } label: {
                            Text(initial(library.me?.user.displayName ?? ""))
                                .font(Theme.footnoteBold)
                                .frame(width: 26, height: 26)
                                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 7))
                        }
                        .accessibilityLabel("Account")
                    }
                }
        }
        .environment(navigation)
        .overlay {
            // Stays put when the keyboard comes up, as in search, so it never
            // floats over what was typed for. The full-height frame is what
            // reaches under the keyboard; the button alone can't.
            Color.clear
                .allowsHitTesting(false)
                .overlay(alignment: .bottom) {
                    FloatingRecorder { sheet = .recordings }
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .recordings: RecordingsView()
            case .account: NavigationStack { AccountView() }
            }
        }
        #if DEBUG
            .onAppear(perform: openDebugScreen)
        #endif
    }

    #if DEBUG
        /// `HOBOLA_SCREEN` opens a screen at launch, for checking screens in
        /// the simulator: "places", "account", "recordings", "record:<seconds>", "note:<id>",
        /// "space:<id>", "folder:<space>:<folder>", "members:<space>" or "search:<words>".
        private func openDebugScreen() {
            guard let screen = ProcessInfo.processInfo.environment["HOBOLA_SCREEN"] else { return }
            let parts = screen.split(separator: ":").map(String.init)
            switch parts.first {
            case "places": navigation.path = [.places]
            case "search": navigation.path = [.search(parts.dropFirst().joined(separator: ":"))]
            case "account": sheet = .account
            case "recordings": sheet = .recordings
            case "record" where parts.count == 2:
                // Records for that many seconds, to check recording and uploading.
                sheet = .recordings
                Task {
                    await recorder.start()
                    try? await Task.sleep(for: .seconds(Double(parts[1]) ?? 5))
                    recorder.stop()
                }
            case "note" where parts.count == 2: navigation.path = [.note(parts[1])]
            case "space" where parts.count == 2: navigation.path = [.places, .space(parts[1])]
            case "folder" where parts.count == 3:
                navigation.path = [.places, .space(parts[1]), .folder(spaceId: parts[1], folderId: parts[2])]
            case "members" where parts.count == 2: navigation.path = [.places, .space(parts[1]), .members(parts[1])]
            default: break
            }
        }
    #endif
}

private struct SignInView: View {
    @Environment(Account.self) private var account
    @Environment(\.webAuthenticationSession) private var session

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image("Logo")
                .resizable()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            Text("Ebola")
                .font(Theme.pageTitle)
            Spacer()
            if let error = account.signInError {
                Text(error)
                    .font(Theme.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                Task { await account.signIn(with: session) }
            } label: {
                Text(account.isSigningIn ? "Waiting for Google…" : "Sign In with Google")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(account.isSigningIn)
        }
        .padding(24)
    }
}

/// Copied, moved and failed, shown for a moment at the top.
private struct Toast: View {
    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(Theme.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect()
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.snappy, value: message)
        }
    }
}
