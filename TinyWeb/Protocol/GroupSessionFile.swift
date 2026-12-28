import Foundation

/// A family's group chat state on disk. It holds the keys to the
/// chats and the text already read, so it is sealed under a key made
/// from this phone's own device key, which the Keychain never lets
/// off the phone: the copy a phone backup takes is unreadable
/// everywhere else, and still works when put back on this phone.
///
/// Builds before this one wrote the same JSON unsealed. Such a file
/// is read as it is and sealed the first time its family opens it.
public enum GroupSessionFile {
    /// What a sealed file starts with; JSON never does.
    static let seal = Data("TWGROUPFILE1\0".utf8)
    private static let nonceLength = 24

    public enum Failure: Error, Equatable {
        /// Sealed under none of the given keys, or not a state file.
        case unreadable
    }

    /// The key this phone's device key gives this file.
    public static func key(deviceSeed: Data) -> Data {
        Digests.sha256(seal + deviceSeed)
    }

    /// What the file holds, and whether it was sealed; nil when
    /// there is no file. A file that is there and could not be read
    /// throws, and never counts as an empty one.
    public static func read(
        _ url: URL, keys: [Data]
    ) throws -> (state: GroupSessionStoreFile, sealed: Bool)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.starts(with: seal) else {
            guard let state = try? JSONDecoder().decode(GroupSessionStoreFile.self, from: data)
            else { throw Failure.unreadable }
            return (state, false)
        }
        for key in keys {
            if let state = open(data, key: key) { return (state, true) }
        }
        throw Failure.unreadable
    }

    /// Seals `state` into the file. What was written is read back
    /// before it takes the place of what is there.
    public static func write(_ state: GroupSessionStoreFile, to url: URL, key: Data) throws {
        let nonce = try SodiumKit.randomBytes(count: nonceLength)
        let sealed = try seal + nonce + SodiumKit.aeadSeal(
            message: JSONEncoder().encode(state), key: key, nonce: nonce, additionalData: seal)
        guard open(sealed, key: key) == state else { throw Failure.unreadable }
        try sealed.write(
            to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func open(_ data: Data, key: Data) -> GroupSessionStoreFile? {
        let body = data.dropFirst(seal.count)
        guard let message = try? SodiumKit.aeadOpen(
            ciphertext: Data(body.dropFirst(nonceLength)), key: key,
            nonce: Data(body.prefix(nonceLength)), additionalData: seal)
        else { return nil }
        return try? JSONDecoder().decode(GroupSessionStoreFile.self, from: message)
    }
}
