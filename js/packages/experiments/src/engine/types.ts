/** A feature's value: what `getJson` hands back is any of these. */
export type TFeatureValue = boolean | string | number | null | TFeatureValue[] | {[key: string]: TFeatureValue};
export type TFeatureValueType = 'boolean' | 'string' | 'number' | 'json';

/** How an attribute is compared: text, a number, yes or no, or a version (part by part). */
export type TAppAttributeType = 'string' | 'number' | 'boolean' | 'version';

export type TConditionOperator = 'eq' | 'neq' | 'in' | 'nin' | 'contains' | 'starts_with' | 'ends_with' | 'gt' | 'gte' | 'lt' | 'lte' | 'exists';
export type TAttributeCondition = {attribute: string; operator: TConditionOperator; value?: string | number | boolean | (string | number)[]};
export type TSegmentCondition = {operator: 'in_segment' | 'nin_segment'; segment_id: string};

/** An audience: conditions, and groups of them that all, any or none must hold. */
export type TConditionNode =
    | TAttributeCondition
    | TSegmentCondition
    | {all: TConditionNode[]}
    | {any: TConditionNode[]}
    | {not: TConditionNode};

export type TFeatureRuleType = 'force' | 'rollout' | 'experiment';

/**
 * A running experiment: a device it takes (the audience, out of the holdout, in its layer slice or under its traffic)
 * gets the variant its second hash falls in.
 */
export type TRulesetExperiment = {
    id: string;
    salt: string;
    traffic: number;
    variants: {key: string; value: TFeatureValue; weight: number}[];
    layer?: {salt: string; from: number; to: number};
};

export type TRulesetRule = {
    id: string;
    type: TFeatureRuleType;
    conditions: TConditionNode | null;
    value?: TFeatureValue;
    coverage?: number;
    salt?: string;
    bucket_by?: string;
    experiment?: TRulesetExperiment;
};

export type TRulesetFeature = {
    type: TFeatureValueType;
    default: TFeatureValue;
    enabled: boolean;
    prerequisites: {key: string; value: TFeatureValue}[];
    rules: TRulesetRule[];
};

/**
 * Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2): features
 * by key, segments by id, and the values test devices are forced to, by device id. The API's `engine/ruleset.ts`.
 */
export type TRuleset = {
    format: 2;
    app_id: string;
    /** The app's environment the key serves: one of its own, of kind production or development. */
    environment: {id: string; name: string; kind: 'development' | 'production'};
    attributes: Record<string, TAppAttributeType>;
    features: Record<string, TRulesetFeature>;
    segments: Record<string, TConditionNode>;
    overrides: Record<string, Record<string, TFeatureValue>>;
    holdout: {salt: string; coverage: number} | null;
};
