import XCTest
@testable import ScorebugCore

final class PhoneNameTests: XCTestCase {
    func testTheFirstNameAndTheModel() {
        XCTAssertEqual(PhoneName.make(personName: "JD Conley", model: "iPhone"), "JD's iPhone")
        XCTAssertEqual(PhoneName.make(personName: "  Riley  Martinez ", model: "iPad"), "Riley's iPad")
        XCTAssertEqual(PhoneName.make(personName: "Sam", model: "iPhone"), "Sam's iPhone")
    }

    func testTheModelAloneWithoutAName() {
        XCTAssertEqual(PhoneName.make(personName: nil, model: "iPhone"), "iPhone")
        XCTAssertEqual(PhoneName.make(personName: "", model: "iPhone"), "iPhone")
        XCTAssertEqual(PhoneName.make(personName: "   ", model: "iPhone"), "iPhone")
        XCTAssertEqual(PhoneName.make(personName: "JD", model: " "), "JD's iPhone")
    }

    func testItFitsTheServersLimit() {
        let long = PhoneName.make(personName: String(repeating: "A", count: 80), model: "iPhone")
        XCTAssertEqual(long.count, PhoneName.maxLength)
        XCTAssertTrue(long.hasSuffix("'s iPhone"))
    }
}
