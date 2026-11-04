import 'dart:convert';

/// 32-bit multiplication that stays exact when compiled to JavaScript, where ints are doubles.
int _imul(int a, int b) {
  final high = (a >>> 16) & 0xffff;
  final low = a & 0xffff;
  return ((low * b) + (((high * b) & 0xffff) << 16)) & 0xffffffff;
}

int _rotl(int x, int r) => ((x << r) | (x >>> (32 - r))) & 0xffffffff;

/// MurmurHash3 x86 32-bit of the string's UTF-8 bytes, unsigned: the hash every SDK buckets devices with.
///
/// Hashes [input] with [seed] (the engine uses 0) to 0 to 4294967295, the same on the VM and on the web.
int murmur3(String input, [int seed = 0]) {
  const c1 = 0xcc9e2d51;
  const c2 = 0x1b873593;
  final data = utf8.encode(input);
  final length = data.length;
  final blocks = length & ~3;
  var h = seed & 0xffffffff;

  for (var i = 0; i < blocks; i += 4) {
    var k = data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24);
    k = _imul(k & 0xffffffff, c1);
    k = _rotl(k, 15);
    k = _imul(k, c2);
    h ^= k;
    h = _rotl(h, 13);
    h = (_imul(h, 5) + 0xe6546b64) & 0xffffffff;
  }

  final rest = length & 3;
  if (rest > 0) {
    var k = 0;
    if (rest == 3) k ^= data[blocks + 2] << 16;
    if (rest >= 2) k ^= data[blocks + 1] << 8;
    k ^= data[blocks];
    k = _imul(k, c1);
    k = _rotl(k, 15);
    k = _imul(k, c2);
    h ^= k;
  }

  h ^= length;
  h ^= h >>> 16;
  h = _imul(h, 0x85ebca6b);
  h ^= h >>> 13;
  h = _imul(h, 0xc2b2ae35);
  h ^= h >>> 16;
  return h & 0xffffffff;
}

/// How rollouts are counted: hundredths of a percent, as buckets of 0–9999.
const coverageScale = 10000;

/// Where an id falls for a salt, 0 to 9999: in a rollout of coverage `c` when below `c`.
///
/// [salt] is the rollout's, experiment's, layer's or holdout's, [id] what the device is bucketed by, as text; the
/// bucket is `murmur3('salt:id') % 10000`.
int bucket(String salt, String id) => murmur3('$salt:$id') % coverageScale;
