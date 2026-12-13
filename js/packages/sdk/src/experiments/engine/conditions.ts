import {TAppAttributeType, TConditionNode, TRuleset} from './types.js';
import {compareVersions} from './versions.js';

export type TEvaluationContext = Record<string, unknown>;

type TScalar = string | number | boolean;

// The longest text a context takes: a value an SDK's app passes beyond it is absent there as here.
const MAX_TEXT = 1024;

/** An attribute as its type reads it; undefined when missing, empty, too long, or not of that type. */
export function attributeValue(type: TAppAttributeType | undefined, raw: unknown): TScalar | undefined {
    if (raw === undefined || raw === null || raw === '' || (typeof raw === 'string' && raw.length > MAX_TEXT)) return undefined;
    switch (type) {
        case 'number': {
            const value = typeof raw === 'number' ? raw : typeof raw === 'string' ? Number(raw) : NaN;
            return Number.isFinite(value) ? value : undefined;
        }
        case 'boolean':
            if (typeof raw === 'boolean') return raw;
            return raw === 'true' ? true : raw === 'false' ? false : undefined;
        case 'string':
        case 'version':
            return typeof raw === 'string' || typeof raw === 'number' || typeof raw === 'boolean' ? String(raw) : undefined;
        default:
            return undefined;
    }
}

function compare(type: TAppAttributeType, actual: TScalar, expected: unknown): number | null {
    if (type === 'version') return typeof expected === 'string' ? compareVersions(String(actual), expected) : null;
    if (type === 'number') {
        const other = attributeValue('number', expected);
        return typeof other === 'number' ? Math.sign((actual as number) - other) : null;
    }
    const other = attributeValue(type, expected);
    return other === undefined ? null : actual === other ? 0 : null;
}

const equals = (type: TAppAttributeType, actual: TScalar, expected: unknown) => compare(type, actual, expected) === 0;

/**
 * Whether the context is in the node's audience. A comparison with an attribute the device didn't send never holds
 * (`neq` included); `exists` is how to ask for one, and `not` for its absence.
 */
export function matches(node: TConditionNode | null | undefined, context: TEvaluationContext, ruleset: Pick<TRuleset, 'attributes' | 'segments'>): boolean {
    return match(node, context, ruleset, 0) === true;
}

// null: a node deeper than 8 levels, which fails the whole condition, so `not` and `nin_segment` can't turn it around.
function match(node: TConditionNode | null | undefined, context: TEvaluationContext, ruleset: Pick<TRuleset, 'attributes' | 'segments'>, depth: number): boolean | null {
    if (!node) return true;
    if (depth > 8) return null;

    if ('all' in node) {
        for (const it of node.all) {
            const result = match(it, context, ruleset, depth + 1);
            if (result !== true) return result;
        }
        return true;
    }
    if ('any' in node) {
        for (const it of node.any) {
            const result = match(it, context, ruleset, depth + 1);
            if (result !== false) return result;
        }
        return false;
    }
    if ('not' in node) {
        const result = match(node.not, context, ruleset, depth + 1);
        return result === null ? null : !result;
    }

    if ('segment_id' in node) {
        const segment = ruleset.segments[node.segment_id];
        if (!segment) return false;
        const inside = match(segment, context, ruleset, depth + 1);
        if (inside === null) return null;
        return node.operator === 'in_segment' ? inside : !inside;
    }

    const type = ruleset.attributes[node.attribute];
    const actual = attributeValue(type, context[node.attribute]);
    if (node.operator === 'exists') return actual !== undefined;
    if (actual === undefined || !type) return false;

    const expected = node.value;
    switch (node.operator) {
        case 'eq':
            return equals(type, actual, expected);
        case 'neq':
            return !equals(type, actual, expected);
        case 'in':
            return Array.isArray(expected) && expected.some(it => equals(type, actual, it));
        case 'nin':
            return Array.isArray(expected) && !expected.some(it => equals(type, actual, it));
        case 'contains':
            return type === 'string' && typeof expected === 'string' && (actual as string).includes(expected);
        case 'starts_with':
            return type === 'string' && typeof expected === 'string' && (actual as string).startsWith(expected);
        case 'ends_with':
            return type === 'string' && typeof expected === 'string' && (actual as string).endsWith(expected);
        case 'gt':
        case 'gte':
        case 'lt':
        case 'lte': {
            if (type !== 'number' && type !== 'version') return false;
            const order = compare(type, actual, expected);
            if (order === null) return false;
            return node.operator === 'gt' ? order > 0 : node.operator === 'gte' ? order >= 0 : node.operator === 'lt' ? order < 0 : order <= 0;
        }
        default:
            return false;
    }
}
