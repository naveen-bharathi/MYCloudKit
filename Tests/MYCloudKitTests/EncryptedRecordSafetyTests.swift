import CloudKit
import XCTest
@testable import MYCloudKit

/// What must hold so that a value marked as encrypted never reaches CloudKit as plain text, or goes missing.
final class EncryptedRecordSafetyTests: XCTestCase {
    private var directoryURL: URL!

    override func setUp() {
        super.setUp()
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MYCloudKitTests")
            .appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directoryURL)
        super.tearDown()
    }

    func testMisusedEncryptionIsFound() {
        let keys = MYSyncEngine.unencryptableKeys(in: [
            "reference": .encrypted(.reference(Item(properties: [:]), deleteRule: .none)),
            "referenceArray": .encrypted(.array([.reference(Item(properties: [:]), deleteRule: .none)])),
            "codableArray": .encrypted(.array([.codable("a")])),
            "assetArray": .encrypted(.array([.asset(Data())])),
            "nestedArray": .encrypted(.array([.array([.string("a")])])),
            "twice": .encrypted(.encrypted(.string("a"))),
            "insideArray": .array([.encrypted(.string("a"))])
        ])

        XCTAssertEqual(keys, [
            "assetArray", "codableArray", "insideArray", "nestedArray", "reference", "referenceArray", "twice"
        ])
    }

    func testSupportedValuesAreAccepted() {
        var properties = Self.everyKind
        properties["asset"] = .encrypted(.asset(Data()))
        properties["file"] = .encrypted(.fileURL(directoryURL))
        properties["plainReference"] = .reference(Item(properties: [:]), deleteRule: .none)
        properties["plainArray"] = .array([.string("a")])

        XCTAssertEqual(MYSyncEngine.unencryptableKeys(in: properties), [])
    }

    #if !DEBUG
    // Debug builds stop at an assertion instead. Run with `swift test -c release -Xswiftc -enable-testing`.
    func testMisusedEncryptionIsNotQueuedInRelease() {
        let cache = makeCache()
        for value: MYRecordValue in [
            .encrypted(.reference(Item(properties: [:]), deleteRule: .none)),
            .encrypted(.encrypted(.string("Secret"))),
            .array([.encrypted(.string("Secret"))])
        ] {
            XCTAssertNil(MYSyncEngine.createUpdateTransaction(for: Item(properties: ["key": value]), using: cache))
        }
    }
    #endif

    /// Goes through the queue file, as an upload after a relaunch does.
    func testEveryKindOfValueIsEncryptedAndReadBack() throws {
        let record = try ckRecord(for: Item(properties: Self.everyKind))

        XCTAssertEqual(Set(record.encryptedValues.allKeys()), Set(Self.everyKind.keys))
        for key in Self.everyKind.keys {
            XCTAssertNil(record[key], "\(key) is readable as a plain field")
        }

        let fetched = MYSyncEngine.FetchedRecord(record: record)
        XCTAssertEqual(fetched.value(for: "int"), 3)
        XCTAssertEqual(fetched.value(for: "double"), 1.25)
        XCTAssertEqual(fetched.value(for: "bool"), true)
        XCTAssertEqual(fetched.value(for: "date"), Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(fetched.value(for: "string"), "Secret")
        XCTAssertEqual(fetched.value(for: "empty"), "")
        XCTAssertEqual(fetched.value(for: "codable"), ["price": 9])
        XCTAssertEqual(fetched.value(for: "strings"), ["a", "b"])
        XCTAssertEqual(fetched.value(for: "ints"), [1, 2])
    }

    /// CloudKit only clears a field that the upload lists as changed.
    func testClearingAnEncryptedFieldIsSentAsAChange() throws {
        let properties: [String: MYRecordValue] = [
            "string": .encrypted(.string(nil)),
            "int": .encrypted(.int(nil)),
            "date": .encrypted(.date(nil)),
            "codable": .encrypted(.codable(nil))
        ]
        let cache = makeCache()
        let uploaded = try ckRecord(for: Item(properties: Self.everyKind), using: cache)
        cache.saveEncodedSystemFields(data: uploaded.encodedSystemFields, for: uploaded.recordID.recordName)

        let record = try ckRecord(for: Item(properties: properties), using: cache)

        XCTAssertEqual(Set(record.encryptedValues.changedKeys()), Set(properties.keys))
        let fetched = MYSyncEngine.FetchedRecord(record: record)
        let string: String? = fetched.value(for: "string")
        XCTAssertNil(string)
    }

    /// Sharing by parent keeps working: only the fields are encrypted.
    func testAChildKeepsItsParentAndZone() throws {
        let record = try ckRecord(for: Item(parentID: "group", properties: Self.everyKind))

        XCTAssertEqual(record.parent?.recordID.recordName, "group")
        XCTAssertEqual(record.parent?.recordID.zoneID, record.recordID.zoneID)
        XCTAssertEqual(record.recordID.zoneID.zoneName, "Zone")
    }

    private static let everyKind: [String: MYRecordValue] = [
        "int": .encrypted(.int(3)),
        "double": .encrypted(.double(1.25)),
        "float": .encrypted(.float(1.5)),
        "bool": .encrypted(.bool(true)),
        "date": .encrypted(.date(Date(timeIntervalSince1970: 1_000))),
        "string": .encrypted(.string("Secret")),
        "empty": .encrypted(.string("")),
        "codable": .encrypted(.codable(["price": 9])),
        "strings": .encrypted(.array([.string("a"), .string("b")])),
        "ints": .encrypted(.array([.int(1), .int(2)]))
    ]

    private func ckRecord(for item: Item, using cache: MYSyncEngine.Cache? = nil) throws -> CKRecord {
        let cache = cache ?? makeCache()
        let transaction = try XCTUnwrap(MYSyncEngine.createUpdateTransaction(for: item, using: cache))
        cache.cacheTransactionQueue([transaction])
        let queued = try XCTUnwrap(cache.retrieveTransactionQueue().first)
        return try XCTUnwrap(queued.asCKRecord(using: cache))
    }

    private func makeCache() -> MYSyncEngine.Cache {
        .init(cacheDirectoryURL: directoryURL, logger: .init(currentLevel: .none))
    }
}

private struct Item: MYRecordConvertible {
    var parentID: String?
    let properties: [String: MYRecordValue]

    var myRecordID: String { "item" }
    var myRecordType: String { "Item" }
    var myRootGroupID: String? { "Zone" }
    var myParentID: String? { parentID }
    var myProperties: [String: MYRecordValue] { properties }
}
