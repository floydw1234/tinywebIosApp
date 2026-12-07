import Foundation
import XCTest
@testable import TinyWeb

/// Decode hardening (BRIEF-decode-hardening): `HouseholdMember.parents`
/// tolerates absence (older boxes omit the key) but not corruption.
final class DecodeHardeningTests: XCTestCase {

    private func decodeMember(_ json: String) throws -> HouseholdMember {
        try JSONDecoder().decode(HouseholdMember.self, from: Data(json.utf8))
    }

    func testHouseholdMemberDecodesWithParentsAbsent() throws {
        let member = try decodeMember("""
            {"member":"aa","username":"Mum","devices":[]}
            """)
        XCTAssertEqual(member.member, "aa")
        XCTAssertEqual(member.username, "Mum")
        XCTAssertEqual(member.parents, [])
        XCTAssertEqual(member.devices, [])
    }

    func testHouseholdMemberDecodesWithParentsPresent() throws {
        let member = try decodeMember("""
            {"member":"aa","username":null,"parents":["bb","cc"],\
            "devices":[{"device_pubkey":"dd","label":"Phone","status":"active",\
            "issued_at":1,"expires_at":0,"revoked_at":null}]}
            """)
        XCTAssertEqual(member.parents, ["bb", "cc"])
        XCTAssertNil(member.username)
        XCTAssertEqual(member.devices.count, 1)
        XCTAssertEqual(member.devices[0].device_pubkey, "dd")
    }

    func testHouseholdMemberRejectsWrongTypedParents() throws {
        XCTAssertThrowsError(try decodeMember("""
            {"member":"aa","parents":"bb","devices":[]}
            """))
        XCTAssertThrowsError(try decodeMember("""
            {"member":"aa","parents":[1,2],"devices":[]}
            """))
        XCTAssertThrowsError(try decodeMember("""
            {"member":"aa","parents":{"p":"bb"},"devices":[]}
            """))
    }
}
