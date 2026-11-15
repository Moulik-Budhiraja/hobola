import Contacts
import Observation
import UIKit

/// The phone's contacts, for putting faces on the people in notes.
///
/// The Mac names people after its contacts, but their pictures never leave
/// it. So the phone looks for each person among its own contacts, by the
/// account's full name or the name the owner gave them, and shows the
/// picture when exactly one contact has that name. Nothing read here is sent
/// anywhere.
@MainActor
@Observable
final class ContactsBook {
    static let shared = ContactsBook()

    /// Changes when the contacts load, so faces showing pictures update.
    private(set) var loaded = 0
    @ObservationIgnored private var photoData: [String: Data] = [:]
    @ObservationIgnored private var images: [String: UIImage] = [:]
    /// Folded name to the one contact with it, or nil when several share it.
    @ObservationIgnored private var idByName: [String: String?] = [:]
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var isLoading = false
    @ObservationIgnored private var needsReload = false

    /// Loads the contacts if access was given before, and keeps them current.
    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.load() }
        }
        #if DEBUG
            // `HOBOLA_FAKE_CONTACTS=Name One,Name Two` stands in for real contacts in a test run.
            if let names = ProcessInfo.processInfo.environment["HOBOLA_FAKE_CONTACTS"] {
                return loadFake(names.split(separator: ",").map(String.init))
            }
        #endif
        load()
    }

    /// Asks for access the first time a note with people in it is opened.
    func requestAccess() {
        #if DEBUG
            if ProcessInfo.processInfo.environment["HOBOLA_FAKE_CONTACTS"] != nil { return }
        #endif
        guard CNContactStore.authorizationStatus(for: .contacts) == .notDetermined else { return }
        Task {
            _ = try? await CNContactStore().requestAccess(for: .contacts)
            load()
        }
    }

    /// The picture of the one contact with the first of these names that
    /// exactly one contact has.
    func photo(names: [String?]) -> UIImage? {
        // Read so views showing pictures update when the contacts load.
        guard loaded > 0 else { return nil }
        for name in names {
            guard let name, case .some(.some(let id)) = idByName[Self.fold(name)], let image = photo(id) else { continue }
            return image
        }
        return nil
    }

    /// Never by `name`, which is often only a first name and would match
    /// someone else.
    func photo(for person: SharedNote.Person) -> UIImage? {
        photo(names: [person.fullName, person.label])
    }

    func photo(for face: SharedNoteSummary.Face) -> UIImage? {
        // Old servers send only first names, which match too loosely.
        guard face.fullName != nil || face.label != nil else { return nil }
        return photo(names: [face.fullName, face.label])
    }

    private func photo(_ id: String) -> UIImage? {
        if let image = images[id] { return image }
        guard let data = photoData[id], let image = UIImage(data: data) else { return nil }
        images[id] = image
        return image
    }

    private func load() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .authorized || status == .limited else { return }
        guard !isLoading else {
            needsReload = true
            return
        }
        isLoading = true
        Task {
            let read = await Task.detached(priority: .utility) { Self.read() }.value
            isLoading = false
            if let read {
                photoData = read.photos
                images = [:]
                idByName = Self.index(read.people)
                loaded += 1
            }
            if needsReload {
                needsReload = false
                load()
            }
        }
    }

    private nonisolated static func read() -> (people: [(id: String, name: String)], photos: [String: Data])? {
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactIdentifierKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor,
        ]
        var people: [(id: String, name: String)] = []
        var photos: [String: Data] = [:]
        do {
            try CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
                guard let name = CNContactFormatter.string(from: contact, style: .fullName), !name.isEmpty else { return }
                people.append((contact.identifier, name))
                if let data = contact.thumbnailImageData { photos[contact.identifier] = data }
            }
        } catch {
            print("Couldn't read contacts: \(error)")
            return nil
        }
        return (people, photos)
    }

    private nonisolated static func index(_ people: [(id: String, name: String)]) -> [String: String?] {
        var byName: [String: String?] = [:]
        for person in people {
            let key = fold(person.name)
            guard !key.isEmpty else { continue }
            byName[key] = byName[key] == nil ? .some(person.id) : .some(nil)
        }
        return byName
    }

    /// Case, accents and runs of spaces don't matter.
    nonisolated static func fold(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    #if DEBUG
        private func loadFake(_ names: [String]) {
            let people = names.enumerated().map { (id: "fake-\($0.offset)", name: $0.element) }
            for person in people {
                let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
                    UIColor(hue: CGFloat(abs(person.name.hashValue % 100)) / 100, saturation: 0.5, brightness: 0.8, alpha: 1)
                        .setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                    UIColor.white.setFill()
                    UIBezierPath(ovalIn: CGRect(x: 20, y: 28, width: 24, height: 24)).fill()
                }
                images[person.id] = image
            }
            idByName = Self.index(people)
            loaded += 1
        }
    #endif
}
