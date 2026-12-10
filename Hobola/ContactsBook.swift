import AppKit
import Contacts
import ImageIO
import Observation
import UniformTypeIdentifiers

/// The owner's contacts, for naming the people Hobola hears.
///
/// Naming someone suggests contacts as the name is typed, and a person named
/// after a contact gets that contact's picture. Someone already named gets a
/// picture too when exactly one contact has their name. Names and pictures
/// are only read on this Mac and never leave it: published notes keep the
/// plain coloured circles.
@MainActor
@Observable
final class ContactsBook {
    static let shared = ContactsBook()

    struct Person: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
    }

    /// Everyone with a name, in alphabetical order. Empty without access.
    private(set) var people: [Person] = []
    @ObservationIgnored private var photoData: [String: Data] = [:]
    @ObservationIgnored private var images: [String: NSImage] = [:]
    /// Lowercased name to the one contact with it, or nil when several share it.
    @ObservationIgnored private var idByName: [String: String?] = [:]
    @ObservationIgnored private var meId: String?
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var needsReload = false

    /// Loads the contacts if access was given before, and keeps them current.
    func start() {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: .CNContactStoreDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.load() }
            }
        }
        if people.isEmpty || photoData.isEmpty { load() }
    }

    /// Drops cached contact thumbnails and decoded images while the window is
    /// shut, saving several megabytes when running in the menu bar.
    func releasePhotos() {
        photoData.removeAll(keepingCapacity: false)
        images.removeAll(keepingCapacity: false)
    }

    /// Asks for access the first time someone is being named.
    func requestAccess() {
        #if DEBUG
            // Test runs never ask for anything on the owner's screen.
            if DebugRun.usesTestData || DebugRun.isOffline { return }
        #endif
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else { return }
        Task {
            _ = try? await CNContactStore().requestAccess(for: .contacts)
            load()
        }
    }

    /// Contacts whose name, or a word in it, starts with what was typed.
    func matches(_ typed: String, limit: Int = 5) -> [Person] {
        let query = Self.fold(typed.trimmingCharacters(in: .whitespaces))
        guard !query.isEmpty else { return [] }
        var starts: [Person] = []
        var words: [Person] = []
        for person in people {
            let name = Self.fold(person.name)
            if name.hasPrefix(query) {
                starts.append(person)
            } else if name.split(separator: " ").contains(where: { $0.hasPrefix(query) }) {
                words.append(person)
            }
            if starts.count >= limit { break }
        }
        return Array((starts + words).prefix(limit))
    }

    /// The picture of the contact this speaker was named after, of the one
    /// contact with their name, or of the owner's own card.
    func photo(for speaker: SpeakerProfile?) -> NSImage? {
        // Read so views showing pictures update when the contacts load.
        guard let speaker, !people.isEmpty || meId != nil else { return nil }
        let named = speaker.name.flatMap { idByName[Self.fold($0)] ?? nil }
        guard let id = speaker.contactId ?? named ?? (speaker.isMe ? meId : nil) else { return nil }
        return photo(id)
    }

    func photo(_ contactId: String) -> NSImage? {
        if let image = images[contactId] { return image }
        guard let data = photoData[contactId], let image = NSImage(data: data) else { return nil }
        images[contactId] = image
        return image
    }

    private func load() {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return }
        guard !isLoading else {
            needsReload = true
            return
        }
        isLoading = true
        Task {
            let loaded = await Task.detached(priority: .utility) { Self.read() }.value
            isLoading = false
            if let loaded {
                photoData = loaded.photos
                images = [:]
                meId = loaded.meId
                var byName: [String: String?] = [:]
                for person in loaded.people {
                    let key = Self.fold(person.name)
                    byName[key] = byName[key] == nil ? .some(person.id) : .some(nil)
                }
                idByName = byName
                people = loaded.people
            }
            if needsReload {
                needsReload = false
                load()
            }
        }
    }

    private nonisolated static func read() -> (people: [Person], photos: [String: Data], meId: String?)? {
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactIdentifierKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor,
        ]
        var people: [Person] = []
        var photos: [String: Data] = [:]
        do {
            try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
                guard let name = CNContactFormatter.string(from: contact, style: .fullName)?
                    .trimmingCharacters(in: .whitespaces), !name.isEmpty
                else { return }
                people.append(Person(id: contact.identifier, name: name))
                if let data = contact.thumbnailImageData.flatMap(Self.small) { photos[contact.identifier] = data }
            }
        } catch {
            print("Couldn't read contacts: \(error)")
            return nil
        }
        people.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let me = try? store.unifiedMeContactWithKeys(toFetch: [CNContactIdentifierKey as CNKeyDescriptor])
        return (people, photos, me?.identifier)
    }

    /// Largest side of a kept picture, in pixels: the biggest face is 56
    /// points, twice that on a Retina screen, with a little to spare.
    nonisolated static let photoPixels = 160

    /// A contact's picture shrunk to `photoPixels`. Contacts' "thumbnails"
    /// can be over a megabyte each, and there's one for everyone in the book.
    nonisolated static func small(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: photoPixels,
            ] as CFDictionary)
        else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    private nonisolated static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    #if DEBUG
        /// `HOBOLA_FAKE_CONTACTS=Name One,Name Two` stands in for real contacts in a test run.
        func loadFake(_ names: [String]) {
            people = names.enumerated().map { Person(id: "fake-\($0.offset)", name: $0.element) }.sorted { $0.name < $1.name }
            for person in people {
                idByName[Self.fold(person.name)] = .some(person.id)
                let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
                    NSColor(hue: CGFloat(abs(person.name.hashValue % 100)) / 100, saturation: 0.5, brightness: 0.8, alpha: 1).setFill()
                    rect.fill()
                    NSColor.white.setFill()
                    NSBezierPath(ovalIn: rect.insetBy(dx: 20, dy: 20).offsetBy(dx: 0, dy: 8)).fill()
                    return true
                }
                images[person.id] = image
            }
        }
    #endif
}
