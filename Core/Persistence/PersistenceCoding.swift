import Foundation

/// The only encoder and decoder for persisted data (D6).
///
/// Every `Date` is written as ISO 8601 in UTC with milliseconds, for example `2026-12-04T10:15:30.250Z`.
/// Decoding accepts that form and the form without fractional seconds.
/// Encoders never use `.prettyPrinted`: one record must stay on one line.
public enum PersistenceCoding {
    /// Encoder for records and metadata. Sorted keys, unescaped slashes, one line per value.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date))
        }
        return encoder
    }

    /// Decoder for records and metadata. Accepts ISO 8601 with or without fractional seconds.
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle().parse(text) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date")
        }
        return decoder
    }
}
