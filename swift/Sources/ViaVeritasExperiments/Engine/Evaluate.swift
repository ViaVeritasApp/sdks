import ViaVeritasCore

/// How a feature was decided for a device. An experiment's names the experiment and variant, which the exposure reports.
public struct Evaluation: Equatable, Sendable {
    public let value: JSONValue?
    /// `unknown`, `override`, `disabled`, `prerequisite`, `force`, `rollout`, `experiment`, `default` or `quota`.
    public let reason: String
    public let ruleId: String?
    public let experimentId: String?
    public let variant: String?

    public init(value: JSONValue?, reason: String, ruleId: String? = nil, experimentId: String? = nil, variant: String? = nil) {
        self.value = value
        self.reason = reason
        self.ruleId = ruleId
        self.experimentId = experimentId
        self.variant = variant
    }

    /// As the API answers it.
    public init?(json: JSONValue) {
        guard let object = json.objectValue, let reason = object["reason"]?.stringValue else { return nil }
        self.init(value: object["value"], reason: reason, ruleId: object["rule_id"]?.stringValue, experimentId: object["experiment_id"]?.stringValue, variant: object["variant"]?.stringValue)
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["value": value ?? .null, "reason": .string(reason)]
        if let ruleId { object["rule_id"] = .string(ruleId) }
        if let experimentId { object["experiment_id"] = .string(experimentId) }
        if let variant { object["variant"] = .string(variant) }
        return .object(object)
    }
}

/// A feature's value for a device: a test device's forced value, else the default while the feature is off or a
/// prerequisite fails, else the first rule that takes the device, else the default. A feature the ruleset doesn't serve
/// is `unknown`, nil: the app keeps the fallback its code holds.
public func evaluateFeature(_ ruleset: Ruleset, _ key: String, _ context: [String: JSONValue], chain: [String] = []) -> Evaluation {
    guard let feature = ruleset.features[key] else { return Evaluation(value: nil, reason: "unknown") }

    if case let .string(deviceId) = context["device_id"], let forced = ruleset.overrides[deviceId]?[key] {
        return Evaluation(value: forced, reason: "override")
    }

    if !feature.enabled { return Evaluation(value: feature.defaultValue, reason: "disabled") }

    for prerequisite in feature.prerequisites {
        let met = !chain.contains(prerequisite.key)
            && canonicalJSON(evaluateFeature(ruleset, prerequisite.key, context, chain: chain + [key]).value) == canonicalJSON(prerequisite.value)
        if !met { return Evaluation(value: feature.defaultValue, reason: "prerequisite") }
    }

    for rule in feature.rules {
        if !matches(rule.conditions, context, ruleset) { continue }
        if rule.type == "force" { return Evaluation(value: rule.value ?? .null, reason: "force", ruleId: rule.id) }

        let id: String
        switch context[rule.bucketBy ?? "device_id"] {
        case let .string(it) where !it.isEmpty: id = it
        case let .number(it): id = jsString(it)
        case let .bool(it): id = it ? "true" : "false"
        default: continue
        }

        if rule.type == "rollout" {
            if bucket(rule.salt ?? "", id) < (rule.coverage ?? 0) { return Evaluation(value: rule.value ?? .null, reason: "rollout", ruleId: rule.id) }
            continue
        }

        if let experiment = rule.experiment, let variant = assignVariant(ruleset, experiment, id) {
            return Evaluation(value: variant.value, reason: "experiment", ruleId: rule.id, experimentId: experiment.id, variant: variant.key)
        }
    }

    return Evaluation(value: feature.defaultValue, reason: "default")
}

/// The variant a device gets, or none when the experiment doesn't take it: held out, outside its layer slice, or above
/// its traffic. The variant comes from a second hash, so changing the traffic never moves a device to another variant.
public func assignVariant(_ ruleset: Ruleset, _ experiment: Ruleset.Experiment, _ id: String) -> (key: String, value: JSONValue, weight: Int)? {
    if let holdout = ruleset.holdout, bucket(holdout.salt, id) < holdout.coverage { return nil }

    if let layer = experiment.layer {
        let slot = bucket(layer.salt, id)
        if slot < layer.from || slot >= layer.to { return nil }
    } else if bucket(experiment.salt, id) >= experiment.traffic {
        return nil
    }

    let point = bucket("\(experiment.salt):variant", id)
    var reached = 0
    for variant in experiment.variants {
        reached += variant.weight
        if point < reached { return variant }
    }
    return experiment.variants.last
}

/// Every feature the ruleset serves, for one device.
public func evaluateAll(_ ruleset: Ruleset, _ context: [String: JSONValue]) -> [String: Evaluation] {
    Dictionary(uniqueKeysWithValues: ruleset.features.keys.map { ($0, evaluateFeature(ruleset, $0, context)) })
}
