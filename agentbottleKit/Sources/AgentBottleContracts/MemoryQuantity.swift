import Foundation

/// A positive memory amount represented in canonical megabytes.
public struct MemoryQuantity: Codable, Hashable, Comparable, Sendable {
    public let megabytes: Int

    private enum CodingKeys: String, CodingKey {
        case megabytes
    }

    public init?(megabytes: Int) {
        guard megabytes > 0 else {
            return nil
        }
        self.megabytes = megabytes
    }

    public init?(gigabytes: Int) {
        let result = gigabytes.multipliedReportingOverflow(by: 1_024)
        guard !result.overflow, result.partialValue > 0 else {
            return nil
        }
        self.megabytes = result.partialValue
    }

    public var containerArgument: String {
        "\(megabytes)M"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let megabytes = try container.decode(Int.self, forKey: .megabytes)
        guard let value = Self(megabytes: megabytes) else {
            throw DecodingError.dataCorruptedError(
                forKey: .megabytes,
                in: container,
                debugDescription: "Memory must be a positive number of megabytes."
            )
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(megabytes, forKey: .megabytes)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.megabytes < rhs.megabytes
    }
}
