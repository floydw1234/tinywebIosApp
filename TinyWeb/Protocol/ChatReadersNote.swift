import Foundation

extension ChatReaders {
    /// What the two in the chat are told, above the message box; nil when
    /// nobody else reads it. `name` is nil for someone who runs the
    /// family's box without living in the house.
    public func note(name: (String) -> String?) -> String? {
        let people = readers.filter { !$0.isBox }.map { name($0.pubkey.twHex) ?? "a family helper" }
        let boxReads = readers.contains(where: \.isBox)
        guard let last = people.last else {
            return boxReads ? "The family box checks this chat for safety." : nil
        }
        let names = people.count == 1 ? last : people.dropLast().joined(separator: ", ") + " and " + last
        let sentence = "\(names.prefix(1).uppercased())\(names.dropFirst()) can also read this chat."
        return boxReads ? sentence + " The family box checks it for safety." : sentence
    }
}

/// Someone else reads the chat now than when the message was written, so
/// it was not sent: the person sees who first, and may try again.
public struct ChatReadersChanged: Error, Equatable {
    public static let plainMessage = "Not sent. More people can read this chat now. See who above the message box, then try again."
}
