import XCTest

@testable import Hobola

final class NamesTests: XCTestCase {
    private func person(_ name: String?, number: Int? = 1, isMe: Bool = false) -> SpeakerProfile {
        SpeakerProfile(
            id: UUID(), number: number, name: name, isMe: isMe, centroid: [], speechSeconds: 100,
            firstSeen: Date(timeIntervalSince1970: 0), lastSeen: Date(timeIntervalSince1970: 0), mergedInto: nil)
    }

    func testFirstNames() {
        let neha = person("Neha Kasoju")
        let moulik = person("Moulik Budhiraja", isMe: true)
        let names = Names([neha, moulik])
        XCTAssertEqual(names.name(neha), "Neha")
        XCTAssertEqual(names.name(moulik), "Moulik")
        XCTAssertEqual(names.shortName(moulik), "Me")
    }

    func testSharedFirstNamesAreWhole() {
        let neha = person("Neha Kasoju")
        let other = person("neha Shah")
        let alone = person("Neha")
        let liam = person("Liam Park")
        let names = Names([neha, other, alone, liam, nil])
        XCTAssertEqual(names.name(neha), "Neha Kasoju")
        XCTAssertEqual(names.name(other), "neha Shah")
        XCTAssertEqual(names.name(alone), "Neha")
        XCTAssertEqual(names.name(liam), "Liam")
    }

    func testUnnamedVoicesKeepTheirLabel() {
        let numbered = person(nil, number: 3)
        let provisional = person(nil, number: nil)
        let names = Names([numbered, provisional])
        XCTAssertEqual(names.name(numbered), "Speaker 3")
        XCTAssertEqual(names.name(provisional), "Unknown voice")
        XCTAssertEqual(names.name(nil), "Unknown")
    }

    func testSomeoneElseGetsTheirFullName() {
        XCTAssertEqual(Names([person("Liam Park")]).name(person("Lucas Ito")), "Lucas Ito")
    }
}
