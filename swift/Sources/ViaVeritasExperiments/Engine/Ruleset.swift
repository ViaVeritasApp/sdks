import ViaVeritasCore

/// Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2):
/// features by key, segments by id, and the values test devices are forced to. Conditions stay JSON, read as they are
/// matched, as the API's engine reads them.
public struct Ruleset: Sendable {
    public struct Experiment: Sendable {
        public let id: String
        public let salt: String
        public let traffic: Int
        public let variants: [(key: String, value: JSONValue, weight: Int)]
        public let layer: (salt: String, from: Int, to: Int)?
    }

    public struct Rule: Sendable {
        public let id: String
        public let type: String
        public let conditions: JSONValue?
        public let value: JSONValue?
        public let coverage: Int?
        public let salt: String?
        public let bucketBy: String?
        public let experiment: Experiment?
    }

    public struct Feature: Sendable {
        public let type: String
        public let defaultValue: JSONValue
        public let enabled: Bool
        public let prerequisites: [(key: String, value: JSONValue)]
        public let rules: [Rule]
    }

    public let format: Int
    public let appId: String
    /// The app's environment the key serves: one of its own, of kind `production` or `development`.
    public let environment: (id: String, name: String, kind: String)
    public let attributes: [String: String]
    public let features: [String: Feature]
    public let segments: [String: JSONValue]
    public let overrides: [String: [String: JSONValue]]
    public let holdout: (salt: String, coverage: Int)?

    /// Reads a ruleset; nil for a format this SDK doesn't know, or a shape it can't read.
    public init?(json: JSONValue) {
        guard let root = json.objectValue, root["format"]?.numberValue == 2 else { return nil }
        let int = { (value: JSONValue?) in value?.numberValue.map { Int($0) } }
        format = 2
        appId = root["app_id"]?.stringValue ?? ""
        let environment = root["environment"]?.objectValue ?? [:]
        self.environment = (environment["id"]?.stringValue ?? "", environment["name"]?.stringValue ?? "", environment["kind"]?.stringValue ?? "")
        attributes = (root["attributes"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
        segments = root["segments"]?.objectValue ?? [:]
        overrides = (root["overrides"]?.objectValue ?? [:]).compactMapValues(\.objectValue)
        if let holdout = root["holdout"]?.objectValue, let salt = holdout["salt"]?.stringValue, let coverage = int(holdout["coverage"]) {
            self.holdout = (salt, coverage)
        } else {
            holdout = nil
        }
        features = (root["features"]?.objectValue ?? [:]).compactMapValues { raw in
            guard let feature = raw.objectValue else { return nil }
            let rules: [Rule] = (feature["rules"]?.arrayValue ?? []).compactMap { raw in
                guard let rule = raw.objectValue, let id = rule["id"]?.stringValue, let type = rule["type"]?.stringValue else { return nil }
                var experiment: Experiment?
                if let it = rule["experiment"]?.objectValue, let id = it["id"]?.stringValue, let salt = it["salt"]?.stringValue {
                    let layer = it["layer"]?.objectValue.flatMap { layer -> (String, Int, Int)? in
                        guard let salt = layer["salt"]?.stringValue, let from = int(layer["from"]), let to = int(layer["to"]) else { return nil }
                        return (salt, from, to)
                    }
                    experiment = Experiment(
                        id: id,
                        salt: salt,
                        traffic: int(it["traffic"]) ?? 0,
                        variants: (it["variants"]?.arrayValue ?? []).compactMap { raw in
                            guard let variant = raw.objectValue, let key = variant["key"]?.stringValue else { return nil }
                            return (key, variant["value"] ?? .null, int(variant["weight"]) ?? 0)
                        },
                        layer: layer
                    )
                }
                return Rule(
                    id: id,
                    type: type,
                    conditions: rule["conditions"] == .some(.null) ? Optional<JSONValue>.none : rule["conditions"],
                    value: rule["value"],
                    coverage: int(rule["coverage"]),
                    salt: rule["salt"]?.stringValue,
                    bucketBy: rule["bucket_by"]?.stringValue,
                    experiment: experiment
                )
            }
            return Feature(
                type: feature["type"]?.stringValue ?? "json",
                defaultValue: feature["default"] ?? .null,
                enabled: feature["enabled"]?.boolValue ?? false,
                prerequisites: (feature["prerequisites"]?.arrayValue ?? []).compactMap { raw in
                    guard let it = raw.objectValue, let key = it["key"]?.stringValue else { return nil }
                    return (key, it["value"] ?? .null)
                },
                rules: rules
            )
        }
    }
}
