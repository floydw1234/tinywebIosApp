import Foundation

/// One thing that happened, as the family's box words it. `title` is
/// the family or the neighborhood it happened in.
public struct NodeNotice: Decodable, Equatable, Sendable {
    public let id: Int64
    public let title: String
    public let text: String
}

/// `POST /push/notices`: what is new, oldest first, and the number to
/// ask after next time.
public struct NoticesResponse: Decodable, Equatable, Sendable {
    public let notices: [NodeNotice]
    public let latest: Int64
}
