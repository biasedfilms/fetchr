import Foundation

public enum EngineEvent: Equatable, Sendable {
    case transfer(status: String, bytes: Int64?)
    case progress(TransferProgress)
    case candidate(path: String)

    static let structuredTemplate = "download:F_EVENT {" + [
        "status", "downloaded_bytes", "total_bytes", "total_bytes_estimate", "speed", "eta",
        "fragment_index", "fragment_count"
    ].map { #""\#($0)":%(progress.\#($0)|null)j"# }.joined(separator: ",") + "}"

    /// Decode one complete UTF-8 line. A candidate alone never proves success.
    public init?(line: String) {
        guard line.utf8.count <= 65_536 else { return nil }
        let fields = line.split(separator: " ", maxSplits: 1)
        guard fields.count == 2 else { return nil }
        func string(_ field: Substring) -> String? {
            try? JSONDecoder().decode(String.self, from: Data(field.utf8))
        }
        switch fields[0] {
        case "F_EVENT":
            guard let progress = try? JSONDecoder().decode(TransferProgress.self, from: Data(fields[1].utf8)) else { return nil }
            self = .progress(progress)
        case "F_PATH":
            guard let path = string(fields[1]), path.hasPrefix("/"), !path.contains("\0") else { return nil }
            self = .candidate(path: path)
        case "F_PROGRESS":
            let pair = fields[1].split(separator: " ", maxSplits: 1)
            guard pair.count == 2, let status = string(pair[0]), !status.isEmpty else { return nil }
            let count = Int64(pair[1])
            guard pair[1] == "null" || pair[1] == "NA" || (count ?? -1) >= 0 else { return nil }
            self = .transfer(status: status, bytes: count)
        default:
            return nil
        }
    }
}

public struct TransferProgress: Codable, Equatable, Sendable {
    public var status: String
    public var downloaded: Int64?
    public var total: Int64?
    public var estimated: Int64?
    public var speed: Double?
    public var eta: Double?
    public var fragment: Int?
    public var fragments: Int?

    public var fraction: Double? {
        guard let downloaded, let total = total ?? estimated, total > 0 else { return nil }
        return min(1, max(0, Double(downloaded) / Double(total)))
    }

    public init(status: String, downloaded: Int64? = nil, total: Int64? = nil, estimated: Int64? = nil,
                speed: Double? = nil, eta: Double? = nil, fragment: Int? = nil, fragments: Int? = nil) {
        self.status = status
        self.downloaded = downloaded
        self.total = total
        self.estimated = estimated
        self.speed = speed
        self.eta = eta
        self.fragment = fragment
        self.fragments = fragments
    }

    enum CodingKeys: String, CodingKey {
        case status, downloaded = "downloaded_bytes", total = "total_bytes", estimated = "total_bytes_estimate"
        case speed, eta, fragment = "fragment_index", fragments = "fragment_count"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(String.self, forKey: .status)
        func positive<T: Decodable & Comparable & AdditiveArithmetic>(_ type: T.Type, _ key: CodingKeys) -> T? {
            guard let value = try? values.decode(T.self, forKey: key), value >= .zero else { return nil }
            return value
        }
        downloaded = positive(Int64.self, .downloaded)
        total = positive(Int64.self, .total).flatMap { $0 > 0 ? $0 : nil }
        estimated = positive(Int64.self, .estimated).flatMap { $0 > 0 ? $0 : nil }
        speed = positive(Double.self, .speed)
        eta = positive(Double.self, .eta)
        fragment = positive(Int.self, .fragment)
        fragments = positive(Int.self, .fragments)
    }
}
