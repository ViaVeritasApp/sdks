/** A feature's value: any JSON value. What `getJson` hands back is any of these. */
export type TFeatureValue = boolean | string | number | null | TFeatureValue[] | {[key: string]: TFeatureValue};
/** The type a feature is declared with in the portal: what its default and its rules' values are. */
export type TFeatureValueType = 'boolean' | 'string' | 'number' | 'json';

/** How an attribute is compared: text, a number, yes or no, or a version (part by part). */
export type TAppAttributeType = 'string' | 'number' | 'boolean' | 'version';

/**
 * How a condition compares an attribute with its value: equal or not, in a list or not, text that contains, starts or
 * ends with it, greater or less (numbers and versions only), or whether the attribute is there at all. A comparison with
 * an attribute the device didn't send never holds, `neq` and `nin` included.
 */
export type TConditionOperator = 'eq' | 'neq' | 'in' | 'nin' | 'contains' | 'starts_with' | 'ends_with' | 'gt' | 'gte' | 'lt' | 'lte' | 'exists';
/** A condition on one attribute of the device: `{attribute: 'country', operator: 'in', value: ['GR', 'CY']}`. */
export type TAttributeCondition = {attribute: string; operator: TConditionOperator; value?: string | number | boolean | (string | number)[]};
/** Whether the device is in (or not in) one of the app's segments, by its id in {@link TRuleset.segments}. */
export type TSegmentCondition = {operator: 'in_segment' | 'nin_segment'; segment_id: string};

/** An audience: conditions, and groups of them that all, any or none must hold. */
export type TConditionNode =
    | TAttributeCondition
    | TSegmentCondition
    | {all: TConditionNode[]}
    | {any: TConditionNode[]}
    | {not: TConditionNode};

/** What a rule does with a device its conditions match: `force` gives its value, `rollout` gives it to a share of devices, `experiment` assigns a variant. */
export type TFeatureRuleType = 'force' | 'rollout' | 'experiment';

/**
 * A running experiment: a device it takes (the audience, out of the holdout, in its layer slice or under its traffic)
 * gets the variant its second hash falls in.
 */
export type TRulesetExperiment = {
    /** The experiment's id, which its exposures name. */
    id: string;
    /** What its buckets are hashed with. */
    salt: string;
    /** The share of devices it takes, in hundredths of a percent (0–10000). */
    traffic: number;
    /** Its variants, each with its value and its weight in hundredths of a percent. */
    variants: {key: string; value: TFeatureValue; weight: number}[];
    /** The slice of a layer it runs in, `[from, to)` of 0–10000, so experiments in one layer never share a device. */
    layer?: {salt: string; from: number; to: number};
};

/** One of a feature's rules, tried in order: the first that takes the device decides its value. */
export type TRulesetRule = {
    /** The rule's id, which an evaluation names as `rule_id`. */
    id: string;
    /** What the rule does. */
    type: TFeatureRuleType;
    /** Who the rule is for; null for everyone. */
    conditions: TConditionNode | null;
    /** The value a `force` or `rollout` rule gives. */
    value?: TFeatureValue;
    /** A rollout's share of devices, in hundredths of a percent (0–10000). */
    coverage?: number;
    /** What a rollout's buckets are hashed with. */
    salt?: string;
    /** The attribute devices are bucketed by; `device_id` when left out (`user_id` to keep a user's devices together). */
    bucket_by?: string;
    /** An `experiment` rule's experiment. */
    experiment?: TRulesetExperiment;
};

/** One feature as the rules hold it. */
export type TRulesetFeature = {
    /** The type its values are of. */
    type: TFeatureValueType;
    /** Its value when it is off, a prerequisite fails, or no rule takes the device. */
    default: TFeatureValue;
    /** Its kill switch: off, every device gets the default. */
    enabled: boolean;
    /** Other features that must have the given values first. */
    prerequisites: {key: string; value: TFeatureValue}[];
    /** Its rules, in order. */
    rules: TRulesetRule[];
};

/**
 * Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2): features
 * by key, segments by id, and the values test devices are forced to, by device id. The API's `engine/ruleset.ts`.
 */
export type TRuleset = {
    /** The ruleset's format; an SDK refuses one it doesn't know and keeps the ruleset it holds. */
    format: 2;
    /** The app's id. */
    app_id: string;
    /** The app's environment the key serves: one of its own, of kind production or development. */
    environment: {id: string; name: string; kind: 'development' | 'production'};
    /** Every attribute the rules may read, by name, with the type it is compared as. */
    attributes: Record<string, TAppAttributeType>;
    /** Every feature, by key. */
    features: Record<string, TRulesetFeature>;
    /** Every segment's conditions, by id. */
    segments: Record<string, TConditionNode>;
    /** The values test devices are forced to: by device id, then by feature key. */
    overrides: Record<string, Record<string, TFeatureValue>>;
    /** The share of devices held out of every experiment, or null. */
    holdout: {salt: string; coverage: number} | null;
};
