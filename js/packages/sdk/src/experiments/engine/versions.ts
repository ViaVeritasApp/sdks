type TVersion = {main: number[]; pre: string[]};

const MAX_LENGTH = 256;

function parse(input: string): TVersion | null {
    if (input.length > MAX_LENGTH) return null;
    let text = input.trim();
    if (text.startsWith('v') || text.startsWith('V')) text = text.slice(1);
    text = text.split('+')[0];
    const dash = text.indexOf('-');
    const mainText = dash === -1 ? text : text.slice(0, dash);
    const preText = dash === -1 ? '' : text.slice(dash + 1);

    const parts = mainText.split('.');
    if (!parts.length || parts.some(it => !/^\d{1,9}$/.test(it))) return null;
    const pre = preText ? preText.split('.') : [];
    if (pre.some(it => !/^[0-9A-Za-z-]+$/.test(it))) return null;

    return {main: parts.map(Number), pre};
}

/**
 * How two versions compare (-1, 0, 1), semver's way with any number of parts (`2.1` is `2.1.0`) and a leading `v`
 * allowed; null when either isn't a version.
 */
export function compareVersions(a: string, b: string): number | null {
    const x = parse(a);
    const y = parse(b);
    if (!x || !y) return null;

    for (let i = 0; i < Math.max(x.main.length, y.main.length); i++) {
        const diff = (x.main[i] ?? 0) - (y.main[i] ?? 0);
        if (diff) return Math.sign(diff);
    }

    if (!x.pre.length || !y.pre.length) return x.pre.length === y.pre.length ? 0 : (x.pre.length ? -1 : 1);
    for (let i = 0; i < Math.max(x.pre.length, y.pre.length); i++) {
        const p = x.pre[i];
        const q = y.pre[i];
        if (p === undefined) return -1;
        if (q === undefined) return 1;
        const pn = /^\d+$/.test(p);
        const qn = /^\d+$/.test(q);
        if (pn && qn) {
            const diff = compareDigits(p, q);
            if (diff) return diff;
        } else if (pn !== qn) {
            return pn ? -1 : 1;
        } else if (p !== q) {
            return p < q ? -1 : 1;
        }
    }
    return 0;
}

// Exactly, however many digits: a number's parse would round long ones together.
function compareDigits(a: string, b: string): number {
    const x = a.replace(/^0+/, '');
    const y = b.replace(/^0+/, '');
    if (x.length !== y.length) return x.length < y.length ? -1 : 1;
    return x === y ? 0 : x < y ? -1 : 1;
}

export const isVersion = (value: string) => parse(value) !== null;
