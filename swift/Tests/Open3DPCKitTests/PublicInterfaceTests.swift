import CoreGraphics
import XCTest
// Not @testable: what an app can reach.
import Open3DPCKit

final class PublicInterfaceTests: XCTestCase {
    private func picture(_ name: String) throws -> Grey {
        try Grey(pgm: Repository.root.appendingPathComponent("spec/fixtures/\(name).pgm")).turned(degrees: 8)
    }
    private let label = Open3DPC.Geometry(height: 3, width: 5), number = Open3DPC.Geometry(height: 4, width: 6)

    func testAnalyzeGivesTheCodesThatReadGives() throws {
        for name in ["number-9999-4x6", "bits9-3x5", "two-sided-number-9999-5x5-behind"] {
            let image = try picture(name).image
            let seen = Open3DPCReader().analyze(image)
            XCTAssertEqual(seen.compactMap(\.reading), Open3DPCReader().read(image), name)
            let code = try XCTUnwrap(seen.first { $0.isAccepted }, name)
            XCTAssertEqual(code.stage, .validated)
            XCTAssertEqual(code.rejection, .none)
            XCTAssertEqual(code.code?.corners, code.corners)
            XCTAssertEqual(code.code?.trackID, code.trackID)
        }
    }

    func testAnUnacceptedCodeIsSeenAndNotRead() throws {
        let image = try picture("number-9999-4x6").image
        let reader = Open3DPCReader(options: .init(payloadLengths: [9]))
        let seen = try XCTUnwrap(reader.analyze(image).first { $0.stage == .validated })
        XCTAssertEqual(seen.code?.bits, "10011100001111")
        XCTAssertFalse(seen.isAccepted)
        XCTAssertNil(seen.reading)
        XCTAssertEqual(Open3DPCReader(options: reader.options).read(image), [])
    }

    /// A frame with nothing inside, and one whose cells were changed: refused with the gate or the stage that says why.
    func testARefusalSaysWhy() throws {
        var empty = Grey(width: 400, height: 300)
        empty.fill(80, 80, 240, 140, 17)
        let refused = Open3DPCReader().analyze(empty.image)
        XCTAssertFalse(refused.isEmpty)
        for seen in refused {
            XCTAssertEqual(seen.stage, .frame, seen.detail)
            XCTAssertNotEqual(seen.rejection, .none)
            XCTAssertFalse(seen.detail.isEmpty || seen.rejection.debugLabel.isEmpty)
            XCTAssertNil(seen.code)
        }

        // 9999 on 4 × 6 with the first cell of its second row changed.
        let rows = try XCTUnwrap(Open3DPC.encode(payload: bits("10011100001111"), geometry: number)).rows
        var text = rows.map { row in row.map { $0 == .orientation ? "O" : $0 == .one ? "1" : "0" }.joined() }
        text[1] = (text[1].hasPrefix("1") ? "0" : "1") + text[1].dropFirst()
        let matrix = try XCTUnwrap(Open3DPC.Matrix(textRows: text))
        let changed = Open3DPCReader().analyze(Grey(matrix, module: 24, margin: 4).turned(degrees: 8).image)
        XCTAssertTrue(changed.contains { $0.stage == .crc && $0.rejection == .none && $0.code == nil }, "\(changed)")
    }

    func testEachShapeHasItsOwnLengths() throws {
        let four = try picture("number-9999-4x6").image, three = try picture("bits9-3x5").image
        func read(_ lengths: [Open3DPC.Geometry: Set<Int>], _ image: CGImage) -> [String] {
            Open3DPCReader(options: .init(payloadLengthsByGeometry: lengths)).read(image).map(\.bits)
        }
        XCTAssertEqual(read([label: [9], number: [14, 18]], four), ["10011100001111"])
        XCTAssertEqual(read([label: [9], number: [14, 18]], three), ["010011011"])
        XCTAssertEqual(read([label: [14], number: [9]], four), [])
        XCTAssertEqual(read([label: [14], number: [9]], three), [])
        XCTAssertEqual(read([label: [9]], four), [])
        XCTAssertEqual(read([:], four), [])
        XCTAssertEqual(Open3DPCReader(options: .init(payloadLengthsByGeometry: [number: [14]], requireTwoSided: true)).read(four), [])
    }
}
