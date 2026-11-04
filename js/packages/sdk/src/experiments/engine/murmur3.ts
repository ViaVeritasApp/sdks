const C1 = 0xcc9e2d51;
const C2 = 0x1b873593;
const encoder = new TextEncoder();

/** MurmurHash3 x86 32-bit of the string's UTF-8 bytes, unsigned: the hash every SDK buckets devices with. */
export function murmur3(input: string, seed = 0): number {
    const data = encoder.encode(input);
    const length = data.length;
    const blocks = length & ~3;
    let h = seed >>> 0;

    for (let i = 0; i < blocks; i += 4) {
        let k = data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24);
        k = Math.imul(k, C1);
        k = (k << 15) | (k >>> 17);
        k = Math.imul(k, C2);
        h ^= k;
        h = (h << 13) | (h >>> 19);
        h = (Math.imul(h, 5) + 0xe6546b64) | 0;
    }

    const rest = length & 3;
    if (rest) {
        let k = 0;
        if (rest === 3) k ^= data[blocks + 2] << 16;
        if (rest >= 2) k ^= data[blocks + 1] << 8;
        k ^= data[blocks];
        k = Math.imul(k, C1);
        k = (k << 15) | (k >>> 17);
        k = Math.imul(k, C2);
        h ^= k;
    }

    h ^= length;
    h ^= h >>> 16;
    h = Math.imul(h, 0x85ebca6b);
    h ^= h >>> 13;
    h = Math.imul(h, 0xc2b2ae35);
    h ^= h >>> 16;
    return h >>> 0;
}
