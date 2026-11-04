import {TFeatureValue, TRuleset, TRulesetExperiment} from './types.js';
import {bucket} from './bucket.js';
import {matches, TEvaluationContext} from './conditions.js';
import {canonicalJson} from './canonical.js';

// `quota`: the device came after the month's allowance ran out, and gets the defaults.
export const EvaluationReasons = ['unknown', 'override', 'disabled', 'prerequisite', 'force', 'rollout', 'experiment', 'default', 'quota'] as const;
export type TEvaluationReason = typeof EvaluationReasons[number];

/** An experiment's value names the experiment and variant, which the app sends back with its exposure. */
export type TEvaluation = {value: TFeatureValue | null; reason: TEvaluationReason; rule_id?: string; experiment_id?: string; variant?: string};

/**
 * A feature's value for a device: a test device's forced value, else the default while the feature is off or a
 * prerequisite fails, else the first rule that takes the device, else the default. A feature the ruleset doesn't
 * serve is `unknown`, null: the app keeps the default its code holds.
 */
export function evaluateFeature(ruleset: TRuleset, key: string, context: TEvaluationContext, chain: string[] = []): TEvaluation {
    const feature = ruleset.features[key];
    if (!feature) return {value: null, reason: 'unknown'};

    const deviceId = context.device_id;
    if (typeof deviceId === 'string' && ruleset.overrides[deviceId]?.[key] !== undefined) {
        return {value: ruleset.overrides[deviceId][key], reason: 'override'};
    }

    if (!feature.enabled) return {value: feature.default, reason: 'disabled'};

    for (const prerequisite of feature.prerequisites) {
        const met = !chain.includes(prerequisite.key)
            && canonicalJson(evaluateFeature(ruleset, prerequisite.key, context, [...chain, key]).value) === canonicalJson(prerequisite.value);
        if (!met) return {value: feature.default, reason: 'prerequisite'};
    }

    for (const rule of feature.rules) {
        if (!matches(rule.conditions, context, ruleset)) continue;
        if (rule.type === 'force') return {value: rule.value ?? null, reason: 'force', rule_id: rule.id};

        const raw = context[rule.bucket_by ?? 'device_id'];
        if (raw === undefined || raw === null || raw === '') continue;
        const id = String(raw);

        if (rule.type === 'rollout') {
            if (bucket(rule.salt ?? '', id) < (rule.coverage ?? 0)) return {value: rule.value ?? null, reason: 'rollout', rule_id: rule.id};
            continue;
        }

        const variant = rule.experiment && assignVariant(ruleset, rule.experiment, id);
        if (variant) return {value: variant.value, reason: 'experiment', rule_id: rule.id, experiment_id: rule.experiment!.id, variant: variant.key};
    }

    return {value: feature.default, reason: 'default'};
}

/**
 * The variant a device gets, or none when the experiment doesn't take it: held out, outside its layer slice, or above
 * its traffic. The variant comes from a second hash, so changing the traffic never moves a device to another variant.
 */
export function assignVariant(ruleset: TRuleset, experiment: TRulesetExperiment, id: string) {
    if (ruleset.holdout && bucket(ruleset.holdout.salt, id) < ruleset.holdout.coverage) return undefined;

    if (experiment.layer) {
        const slot = bucket(experiment.layer.salt, id);
        if (slot < experiment.layer.from || slot >= experiment.layer.to) return undefined;
    } else if (bucket(experiment.salt, id) >= experiment.traffic) {
        return undefined;
    }

    const point = bucket(`${experiment.salt}:variant`, id);
    let reached = 0;
    for (const variant of experiment.variants) {
        reached += variant.weight;
        if (point < reached) return variant;
    }
    return experiment.variants.at(-1);
}

/** Every feature the ruleset serves, for one device. */
export function evaluateAll(ruleset: TRuleset, context: TEvaluationContext): Record<string, TEvaluation> {
    return Object.fromEntries(Object.keys(ruleset.features).map(key => [key, evaluateFeature(ruleset, key, context)]));
}
