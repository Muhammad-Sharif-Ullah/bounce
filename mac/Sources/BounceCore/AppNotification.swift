import Foundation

/// A notification mirrored from an Android app.
public struct AppNotification: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var app: String
    public var packageName: String
    public var title: String
    public var body: String
    public var receivedAt: Date
    public var notificationKey: String
    public var canReply: Bool
    public var iconData: Data?
    public var phoneID: String?
    public var device: String?

    public init(
        id: UUID = UUID(),
        app: String,
        packageName: String,
        title: String,
        body: String,
        receivedAt: Date = Date(),
        notificationKey: String = "",
        canReply: Bool = false,
        iconData: Data? = nil,
        phoneID: String? = nil,
        device: String? = nil
    ) {
        self.id = id
        self.app = app
        self.packageName = packageName
        self.title = title
        self.body = body
        self.receivedAt = receivedAt
        self.notificationKey = notificationKey
        self.canReply = canReply
        self.iconData = iconData
        self.phoneID = phoneID
        self.device = device
    }

    public var headline: String {
        title.isEmpty ? app : title
    }
}
