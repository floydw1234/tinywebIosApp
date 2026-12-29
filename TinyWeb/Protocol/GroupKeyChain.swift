import Foundation

/// The keys of one group session, worked out from the chain key of one
/// of its messages: that message's own and every later one's, in any
/// order and as often as they are asked for.
struct GroupKeyChain: Equatable {
    /// How many messages one session is followed for. A sender starts a
    /// new one long before; a made-up number must not keep a phone busy.
    static let longest: UInt64 = 200_000
    /// Every so many chain keys one is kept, so that an old message costs
    /// a few steps and not all of them from the first.
    private static let stride: UInt64 = 64

    /// The first message this can open.
    let first: UInt64
    private var marks: [Data]

    init?(chainKey: Data, first: UInt64) {
        guard chainKey.count == 32 else { return nil }
        self.first = first
        marks = [chainKey]
    }

    mutating func chainKey(at index: UInt64) -> Data? {
        guard index >= first, index - first <= Self.longest else { return nil }
        let steps = index - first
        while UInt64(marks.count) <= steps / Self.stride {
            marks.append(Self.walk(marks[marks.count - 1], Self.stride))
        }
        return Self.walk(marks[Int(steps / Self.stride)], steps % Self.stride)
    }

    mutating func messageKey(at index: UInt64) -> Data? {
        chainKey(at: index).map(Ratchet.messageKey(chainKey:))
    }

    private static func walk(_ chainKey: Data, _ steps: UInt64) -> Data {
        var key = chainKey
        for _ in 0..<steps { key = Ratchet.nextChainKey(chainKey: key) }
        return key
    }
}

/// How the keys before the first one a phone can work out are sealed: it
/// is for the session's writer, whose app kept each of those apart.
enum EarlierGroupKeys {
    static func seal(_ keys: [Data], under chainKey: Data) throws -> Data {
        guard !keys.isEmpty else { return Data() }
        let nonce = try SodiumKit.randomBytes(count: 24)
        return try nonce + SodiumKit.secretBoxSeal(
            message: keys.reduce(into: Data()) { $0.append($1) },
            secretKey: secret(chainKey), nonce: nonce)
    }

    /// The keys by message. One that was missing when they were sealed is
    /// all zeros, and left out.
    static func open(_ sealed: Data, under chainKey: Data) throws -> [UInt64: Data] {
        guard !sealed.isEmpty else { return [:] }
        let sealed = Data(sealed)
        let opened = try SodiumKit.secretBoxOpen(
            authenticatedCipherText: Data(sealed.dropFirst(24)),
            secretKey: secret(chainKey), nonce: Data(sealed.prefix(24)))
        var keys: [UInt64: Data] = [:]
        for index in 0..<opened.count / 32 {
            let key = Data(opened[index * 32..<(index + 1) * 32])
            if key.contains(where: { $0 != 0 }) { keys[UInt64(index)] = key }
        }
        return keys
    }

    private static func secret(_ chainKey: Data) -> Data {
        Digests.sha256(Data("TWSAVEDKEYS\0".utf8) + chainKey)
    }
}
