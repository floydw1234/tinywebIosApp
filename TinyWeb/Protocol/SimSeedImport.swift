#if DEBUG
import Foundation

/// DEBUG-only lab seed import for the iOS Simulator. Loads a
/// lab-test identity that was already enrolled in the LAB
/// household from `tw-lab-seed.json` in Documents. Enrolls
/// nothing and makes no network calls; compiled out of release.
public struct SimSeedImportFile: Codable, Equatable {
    public var username: String
    public var memberSeedHex: String
    public var deviceSeedHex: String
    public var memberPubkey: String
    public var devicePubkey: String
    public var nodeURLString: String
    public var tlsCertSha256: String?

    public init(
        username: String,
        memberSeedHex: String,
        deviceSeedHex: String,
        memberPubkey: String,
        devicePubkey: String,
        nodeURLString: String,
        tlsCertSha256: String? = nil
    ) {
        self.username = username
        self.memberSeedHex = memberSeedHex
        self.deviceSeedHex = deviceSeedHex
        self.memberPubkey = memberPubkey
        self.devicePubkey = devicePubkey
        self.nodeURLString = nodeURLString
        self.tlsCertSha256 = tlsCertSha256
    }
}

public enum SimSeedImportError: Error, Equatable {
    case invalidSeedHex(field: String)
    case invalidSeedLength(field: String, count: Int)
    case memberPubkeyMismatch(stated: String, derived: String)
    case devicePubkeyMismatch(stated: String, derived: String)
}

public enum SimSeedImportResult: Equatable {
    case noSeedFile
    case imported(memberPubkey: String)
    case alreadyPresent(memberPubkey: String)
    case failed(reason: String)
}

public enum SimSeedImporter {
    public static let seedFileName = "tw-lab-seed.json"
    public static let importedFileName = "tw-lab-seed.imported.json"

    private static func log(_ message: String) {
        print("[TinyWeb SimSeedImport] \(message)")
    }

    private static func seedData(hex: String, field: String) throws -> Data {
        let data: Data
        do {
            data = try TinyWebHex.decode(hex)
        } catch {
            throw SimSeedImportError.invalidSeedHex(field: field)
        }
        guard data.count == 32 else {
            throw SimSeedImportError.invalidSeedLength(field: field, count: data.count)
        }
        return data
    }

    /// Builds the `FamilyRecord` for a parsed seed file, deriving
    /// both keypairs exactly as `EnrollmentManager.identity()` does.
    /// Throws when either derived pubkey differs from the stated one.
    public static func record(from file: SimSeedImportFile) throws -> FamilyRecord {
        let memberSeed = try seedData(hex: file.memberSeedHex, field: "memberSeedHex")
        let deviceSeed = try seedData(hex: file.deviceSeedHex, field: "deviceSeedHex")
        let member = try SodiumKit.signKeyPair(seed: memberSeed)
        let device = try SodiumKit.signKeyPair(seed: deviceSeed)
        let derivedMember = member.publicKey.twHex
        let derivedDevice = device.publicKey.twHex
        guard derivedMember == file.memberPubkey.lowercased() else {
            throw SimSeedImportError.memberPubkeyMismatch(
                stated: file.memberPubkey, derived: derivedMember)
        }
        guard derivedDevice == file.devicePubkey.lowercased() else {
            throw SimSeedImportError.devicePubkeyMismatch(
                stated: file.devicePubkey, derived: derivedDevice)
        }
        let meta = EnrollmentMeta(
            displayName: file.username,
            deviceLabel: "simulator",
            memberPubkey: derivedMember,
            devicePubkey: derivedDevice,
            phase: .enrolled,
            tlsCertSha256: TlsPinning.normalizeFingerprint(file.tlsCertSha256)
        )
        return FamilyRecord(
            nodeURLString: file.nodeURLString,
            meta: meta,
            memberSeed: memberSeed,
            deviceSeed: deviceSeed
        )
    }

    public static func record(fromJSONData data: Data) throws -> FamilyRecord {
        let file = try JSONDecoder().decode(SimSeedImportFile.self, from: data)
        return try record(from: file)
    }

    @discardableResult
    public static func importIfPresent(
        documentsDirectory: URL,
        familyStore: FamilyStore,
        fileManager: FileManager = .default
    ) -> SimSeedImportResult {
        let seedURL = documentsDirectory.appendingPathComponent(seedFileName)
        guard fileManager.fileExists(atPath: seedURL.path) else {
            return .noSeedFile
        }
        let record: FamilyRecord
        do {
            let data = try Data(contentsOf: seedURL)
            record = try Self.record(fromJSONData: data)
        } catch let error as SimSeedImportError {
            switch error {
            case .memberPubkeyMismatch(let stated, let derived):
                log("member pubkey mismatch: stated \(stated), derived \(derived); skipping import")
            case .devicePubkeyMismatch(let stated, let derived):
                log("device pubkey mismatch: stated \(stated), derived \(derived); skipping import")
            default:
                log("could not build record from \(seedFileName): \(error); skipping import")
            }
            return .failed(reason: "\(error)")
        } catch {
            log("could not read/parse \(seedFileName): \(error); skipping import")
            return .failed(reason: "\(error)")
        }
        if familyStore.families.contains(where: {
            $0.meta.memberPubkey.lowercased() == record.meta.memberPubkey.lowercased()
        }) {
            log("family with member pubkey \(record.meta.memberPubkey) already present; skipping import")
            return .alreadyPresent(memberPubkey: record.meta.memberPubkey)
        }
        do {
            _ = try familyStore.addFamily(record, makeActive: true)
        } catch {
            log("FamilyStore.addFamily failed: \(error); skipping import")
            return .failed(reason: "\(error)")
        }
        let importedURL = documentsDirectory.appendingPathComponent(importedFileName)
        do {
            if fileManager.fileExists(atPath: importedURL.path) {
                try fileManager.removeItem(at: importedURL)
            }
            try fileManager.moveItem(at: seedURL, to: importedURL)
        } catch {
            log("imported but could not rename \(seedFileName) to \(importedFileName): \(error)")
        }
        log("imported lab seed identity \(record.meta.displayName) (\(record.meta.memberPubkey))")
        return .imported(memberPubkey: record.meta.memberPubkey)
    }
}
#endif
