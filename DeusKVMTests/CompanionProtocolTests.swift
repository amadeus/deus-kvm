import Foundation
import XCTest

final class CompanionProtocolTests: XCTestCase {
    func testPointerCalibrationUsesLogicalPointsAndSurvivesRotation() throws {
        let panel = CGSize(width: 599.3, height: 329.5)
        let density = try XCTUnwrap(EdgeDisplay.density(points: CGSize(width: 2560, height: 1440), millimeters: panel))
        XCTAssertEqual(density, 108.5, accuracy: 0.01)
        XCTAssertEqual(EdgeDisplay.density(points: CGSize(width: 1440, height: 2560), millimeters: panel), density)
        XCTAssertEqual(EdgeDisplay.density(points: CGSize(width: 1280, height: 720), millimeters: panel), density / 2)
        XCTAssertNil(EdgeDisplay.density(points: panel, millimeters: .zero))
        let config = PCConfiguration(edge: 1, monitor: "pc", density: density, matchPointer: true)
        let encoded = try JSONEncoder().encode(config)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(fields["macPointsPerInch"] as? Double, density)
        XCTAssertEqual(fields["scrollPointsPerInch"] as? Double, density)
    }

    func testScrollDensitySurvivesRelativePointerModeAndIsOptional() throws {
        let relative = PCConfiguration(edge: 1, monitor: "pc", density: 94, matchPointer: false)
        let encoded = try JSONEncoder().encode(relative)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(fields["macPointsPerInch"])
        XCTAssertEqual(fields["scrollPointsPerInch"] as? Double, 94)
        let missing = PCConfiguration(edge: 1, monitor: "pc", density: nil, matchPointer: true)
        let data = try JSONEncoder().encode(missing)
        XCTAssertFalse(data.contains(Data("scrollPointsPerInch".utf8)))
        XCTAssertEqual(try JSONDecoder().decode(PCConfiguration.self, from: data), missing)
    }

    func testProblemReportMessagesAndHelloCapability() throws {
        XCTAssertEqual(CompanionProtocol.Message(rawValue: 0x30), .reportRequest)
        XCTAssertEqual(CompanionProtocol.Message(rawValue: 0x31), .report)
        let current = #"{"v":1,"role":"pc","name":"DeusKVM Companion","report":1}"#
        let older = #"{"v":1,"role":"pc","name":"DeusKVM Companion"}"#
        XCTAssertEqual(try JSONDecoder().decode(CompanionHello.self, from: Data(current.utf8)).report, 1)
        XCTAssertNil(try JSONDecoder().decode(CompanionHello.self, from: Data(older.utf8)).report)
    }

    func testClipboardCapabilityIsOptionalForExistingCompanions() throws {
        let legacy = Data(#"{"v":1,"role":"pc","name":"Companion"}"#.utf8)
        let current = Data(#"{"v":1,"role":"pc","name":"Companion","clipboard":1}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(CompanionHello.self, from: legacy).clipboard)
        XCTAssertEqual(try JSONDecoder().decode(CompanionHello.self, from: current).clipboard, 1)
    }

    func testResumeCapabilityIsOptionalForExistingCompanions() throws {
        let legacy = Data(#"{"v":1,"role":"pc","name":"Companion"}"#.utf8)
        let current = Data(#"{"v":1,"role":"pc","name":"Companion","resume":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(CompanionHello.self, from: legacy).resume)
        XCTAssertEqual(try JSONDecoder().decode(CompanionHello.self, from: current).resume, true)
        XCTAssertEqual(CompanionProtocol.Message.resume.rawValue, 0x16)
    }
}
