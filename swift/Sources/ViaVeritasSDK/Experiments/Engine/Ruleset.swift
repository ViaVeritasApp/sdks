/// Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2):
/// features by key, segments by id, and the values test devices are forced to. Conditions stay JSON, read as they are
/// matched, as the API's engine reads them.
///
/// Shares (coverage, traffic, weights) are hundredths of a percent, 0 to 10000.
public struct Ruleset: Sendable {
    /// A running experiment: a device it takes gets the variant its second hash falls in.
    public struct Experiment: Sendable {
        /// The experiment's id, which its exposures name.
        public let id: String
        /// What its buckets are hashed with.
        public let salt: String
        /// The share of devices it takes (0–10000), when it isn't in a ``layer``.
        public let traffic: Int
        /// Its variants, in order: each with its key, the value it gives and its share of the devices (0–10000).
        public let variants: [(key: String, value: JSONValue, weight: Int)]
        /// The slice of a layer it runs in (`from` up to, not including, `to`), so experiments in one layer never share
        /// a device; nil when it isn't in one.
        public let layer: (salt: String, from: Int, to: Int)?
    }

    /// One of a feature's rules, tried in order: the first that takes the device decides its value.
    public struct Rule: Sendable {
        /// The rule's id, which an evaluation names as its rule.
        public let id: String
        /// `force` (gives ``value``), `rollout` (gives ``value`` to ``coverage`` of the devices) or `experiment`
        /// (assigns a variant of ``experiment``).
        public let type: String
        /// Who the rule is for, as JSON; nil for everyone.
        public let conditions: JSONValue?
        /// The value a `force` or `rollout` rule gives.
        public let value: JSONValue?
        /// A rollout's share of devices (0–10000).
        public let coverage: Int?
        /// What a rollout's buckets are hashed with.
        public let salt: String?
        /// The attribute devices are bucketed by; `device_id` when nil.
        public let bucketBy: String?
        /// An `experiment` rule's experiment.
        public let experiment: Experiment?
    }

    /// One feature as the rules hold it.
    public struct Feature: Sendable {
        /// The type its values are of: `boolean`, `string`, `number` or `json`.
        public let type: String
        /// Its value when it is off, a prerequisite fails, or no rule takes the device.
        public let defaultValue: JSONValue
        /// Its kill switch: off, every device gets ``defaultValue``.
        public let enabled: Bool
        /// Other features that must have the given values first.
        public let prerequisites: [(key: String, value: JSONValue)]
        /// Its rules, in order.
        public let rules: [Rule]
    }

    /// The ruleset's format: always 2, the only one this SDK reads.
    public let format: Int
    /// The app's id.
    public let appId: String
    /// The app's environment the key serves: one of its own, of kind `production` or `development`.
    public let environment: (id: String, name: String, kind: String)
    /// Every attribute the rules may read, by name, with the type it is compared as: `string`, `number`, `boolean` or
    /// `version`.
    public let attributes: [String: String]
    /// Every feature, by key.
    public let features: [String: Feature]
    /// Every segment's conditions, by id.
    public let segments: [String: JSONValue]
    /// The values test devices are forced to: by device id, then by feature key.
    public let overrides: [String: [String: JSONValue]]
    /// The share of devices held out of every experiment, or nil.
    public let holdout: (salt: String, coverage: Int)?

    /// Reads a ruleset as `GET experiments/v1/config` answers it (its `ruleset`).
    ///
    /// - Parameter json: The ruleset's JSON.
    /// - Returns: nil for a format this SDK doesn't know (only `2`), a shape it can't read, or a share that isn't a whole
    ///   number from 0 to 10000.
    public init?(json: JSONValue) {
        guard let root = json.objectValue, root["format"]?.numberValue == 2 else { return nil }
        do {
            try self.init(root)
        } catch {
            return nil
        }
    }

    private struct Malformed: Error {}

    private init(_ root: [String: JSONValue]) throws {
        let int = { (value: JSONValue?) throws -> Int? in
            guard let value, value != .null else { return nil }
            guard case let .number(it) = value, it.rounded() == it, it >= 0, it <= 10_000 else { throw Malformed() }
            return Int(it)
        }
        format = 2
        appId = root["app_id"]?.stringValue ?? ""
        let environment = root["environment"]?.objectValue ?? [:]
        self.environment = (environment["id"]?.stringValue ?? "", environment["name"]?.stringValue ?? "", environment["kind"]?.stringValue ?? "")
        attributes = (root["attributes"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
        segments = root["segments"]?.objectValue ?? [:]
        overrides = (root["overrides"]?.objectValue ?? [:]).compactMapValues(\.objectValue)
        if let holdout = root["holdout"]?.objectValue, let salt = holdout["salt"]?.stringValue, let coverage = try int(holdout["coverage"]) {
            self.holdout = (salt, coverage)
        } else {
            holdout = nil
        }
        features = try (root["features"]?.objectValue ?? [:]).compactMapValues { raw in
            guard let feature = raw.objectValue else { return nil }
            let rules: [Rule] = try (feature["rules"]?.arrayValue ?? []).compactMap { raw in
                guard let rule = raw.objectValue, let id = rule["id"]?.stringValue, let type = rule["type"]?.stringValue else { return nil }
                var experiment: Experiment?
                if let it = rule["experiment"]?.objectValue, let id = it["id"]?.stringValue, let salt = it["salt"]?.stringValue {
                    let layer = try it["layer"]?.objectValue.flatMap { layer -> (String, Int, Int)? in
                        guard let salt = layer["salt"]?.stringValue, let from = try int(layer["from"]), let to = try int(layer["to"]) else { return nil }
                        return (salt, from, to)
                    }
                    experiment = Experiment(
                        id: id,
                        salt: salt,
                        traffic: try int(it["traffic"]) ?? 0,
                        variants: try (it["variants"]?.arrayValue ?? []).compactMap { raw in
                            guard let variant = raw.objectValue, let key = variant["key"]?.stringValue else { return nil }
                            return (key, variant["value"] ?? .null, try int(variant["weight"]) ?? 0)
                        },
                        layer: layer
                    )
                }
                return Rule(
                    id: id,
                    type: type,
                    conditions: rule["conditions"] == .some(.null) ? Optional<JSONValue>.none : rule["conditions"],
                    value: rule["value"],
                    coverage: try int(rule["coverage"]),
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
