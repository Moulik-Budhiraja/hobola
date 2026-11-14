import Foundation

/// What people are called where they appear together, such as a note, a
/// transcript or a list of who was there: by first name, except that people
/// who share a first name are all called by their full names. A person's own
/// page, and lists for picking someone, show full names instead.
struct Names {
    private var names: [UUID: String] = [:]

    init(_ people: some Sequence<SpeakerProfile?>) {
        var everyone: [UUID: SpeakerProfile] = [:]
        for case let person? in people { everyone[person.id] = person }
        var count: [String: Int] = [:]
        for person in everyone.values { count[person.firstName.lowercased(), default: 0] += 1 }
        for person in everyone.values {
            names[person.id] = count[person.firstName.lowercased(), default: 0] > 1 ? person.displayName : person.firstName
        }
    }

    /// Their name here. Someone who isn't among the people gets their full name.
    func name(_ person: SpeakerProfile?) -> String {
        guard let person else { return "Unknown" }
        return names[person.id] ?? person.displayName
    }

    /// As transcripts show them: "Me" for the owner.
    func shortName(_ person: SpeakerProfile?) -> String {
        person?.isMe == true ? "Me" : name(person)
    }

    /// The first word of a name.
    static func first(of name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? name
    }
}

extension SpeakerProfile {
    /// The first word of their name. Unnamed voices keep their whole label,
    /// such as "Speaker 3".
    var firstName: String {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return displayName }
        return Names.first(of: name)
    }
}
