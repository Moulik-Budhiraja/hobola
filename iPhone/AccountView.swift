import SwiftUI

/// The account, and the Macs and iPhones signed in to it, as on the website.
/// One Mac is the home Mac, which transcribes this phone's recordings.
struct AccountView: View {
    @Environment(Account.self) private var account
    @Environment(Library.self) private var library
    @Environment(Recordings.self) private var recordings
    @State private var disconnecting: Device?
    @State private var signingOut = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let user = library.me?.user {
                Section {
                    HStack(spacing: 12) {
                        Face(name: user.displayName, color: Theme.color(forName: user.displayName), size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(user.displayName).font(Theme.headline)
                            Text(user.email).font(Theme.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            Section("Macs") {
                devices("mac")
            }
            Section("iPhones") {
                devices("phone")
            }
            Section {
                Link(destination: NotesServer.url("/")) {
                    Label("Open \(NotesServer.baseURL.host ?? "website")", systemImage: "safari")
                }
                Button("Sign Out", role: .destructive) { signingOut = true }
                    // On the button, so it points there and not at the top of the list.
                    .confirmationDialog("Sign out of Ebola?", isPresented: $signingOut, titleVisibility: .visible) {
                        Button("Sign Out", role: .destructive) { account.signOut() }
                    } message: {
                        let unsent = recordings.clips.filter { !$0.uploaded }.count
                        if unsent > 0 {
                            Text("\(plural(unsent, "recording")) on this iPhone haven't uploaded yet.")
                        }
                    }
            }
        }
        .navigationTitle("Account")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .refreshable {
            await library.loadDevices(announce: true)
            await library.loadMe(announce: true)
        }
        .task { await library.loadDevices() }
    }

    @ViewBuilder
    private func devices(_ kind: String) -> some View {
        if let devices = library.devices {
            let shown = devices.filter { $0.kind == kind }
            if shown.isEmpty {
                Text(kind == "mac" ? "No Macs signed in" : "No iPhones signed in").foregroundStyle(.secondary)
            }
            ForEach(shown) { device in
                HStack(spacing: 12) {
                    Image(systemName: kind == "mac" ? "laptopcomputer" : "iphone")
                        .foregroundStyle(.secondary)
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name).font(Theme.headline)
                        Text(detail(device))
                            .font(Theme.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if device.home {
                        Image(systemName: "house")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Home Mac")
                    }
                }
                .swipeActions {
                    // Not destructive: that takes the row away, and its question with it.
                    Button("Disconnect") { disconnecting = device }
                        .tint(.red)
                    if kind == "mac", !device.home {
                        Button("Make Home Mac") { Task { await library.makeHome(device.id) } }
                            .tint(Theme.live)
                    }
                }
                .contextMenu {
                    if kind == "mac", !device.home {
                        Button("Make Home Mac", systemImage: "house") { Task { await library.makeHome(device.id) } }
                    }
                    Button("Disconnect", systemImage: "xmark", role: .destructive) { disconnecting = device }
                }
                // On the row, so it points at the device it's about.
                .confirmationDialog(
                    "Disconnect \(device.name)?",
                    isPresented: Binding(
                        get: { disconnecting?.id == device.id }, set: { if !$0 { disconnecting = nil } }),
                    titleVisibility: .visible
                ) {
                    Button("Disconnect", role: .destructive) { Task { await library.disconnect(device.id) } }
                } message: {
                    Text("It stops syncing until you sign in on it again.")
                }
            }
        } else if library.failed.contains(.devices) {
            LoadFailed { await library.loadDevices(announce: true) }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    private func detail(_ device: Device) -> String {
        let used = device.lastUsedAt.map { "Last used \(Format.dayAndTime($0))" }
            ?? "Signed in \(Format.dayAndTime(device.createdAt))"
        return device.home ? "Home Mac · \(used)" : used
    }
}
