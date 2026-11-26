// Deterministic seeded PRNG utilities (xmur3 seed hash + mulberry32 generator).
// Never uses Math.random() or wall-clock time.

/**
 * Hash an arbitrary string or number seed into a 32-bit unsigned integer.
 * @param {string | number} seed
 * @returns {number}
 */
export function hashSeed32(seed) {
  const str = String(seed);
  let h = 1779033703 ^ str.length;
  for (let i = 0; i < str.length; i++) {
    h = Math.imul(h ^ str.charCodeAt(i), 3432918353);
    h = (h << 13) | (h >>> 19);
  }
  h = Math.imul(h ^ (h >>> 16), 2246822507);
  h = Math.imul(h ^ (h >>> 13), 3266489909);
  return (h ^ (h >>> 16)) >>> 0;
}

/**
 * Compute an unsigned 64-bit FNV-1a hash as a 16-character lowercase hex string.
 * @param {string} input
 * @returns {string}
 */
export function fnv1a64Hex(input) {
  let hash = 0xcbf29ce484222325n;
  const prime = 0x100000001b3n;
  const mask = 0xffffffffffffffffn;
  const bytes = Buffer.from(input, "utf8");
  for (const byte of bytes) {
    hash ^= BigInt(byte);
    hash = (hash * prime) & mask;
  }
  return hash.toString(16).padStart(16, "0");
}

/**
 * Create a deterministic PRNG instance from a string or integer seed.
 * @param {string | number} seed
 */
export function createPrng(seed) {
  let state = hashSeed32(seed);

  /** Return a uniform float in [0, 1). */
  function next() {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  }

  /** Return a uniform integer in [min, max] inclusive. */
  function int(min, max) {
    if (!Number.isInteger(min) || !Number.isInteger(max) || max < min) {
      throw new RangeError(`Invalid integer range [${min}, ${max}]`);
    }
    return min + Math.floor(next() * (max - min + 1));
  }

  /** Pick one element uniformly from a non-empty array. */
  function pick(items) {
    if (!Array.isArray(items) || items.length === 0) {
      throw new RangeError("Cannot pick from an empty array");
    }
    return items[Math.floor(next() * items.length)];
  }

  /** Return true with probability p in [0, 1]. */
  function chance(p) {
    if (p <= 0) return false;
    if (p >= 1) return true;
    return next() < p;
  }

  /** Return a hex string of the given character length. */
  function hex(length) {
    const alphabet = "0123456789abcdef";
    let out = "";
    for (let i = 0; i < length; i++) {
      out += alphabet[Math.floor(next() * 16)];
    }
    return out;
  }

  /** Return a deterministic shuffled copy of an array (Fisher-Yates). */
  function shuffle(items) {
    const copy = items.slice();
    for (let i = copy.length - 1; i > 0; i--) {
      const j = Math.floor(next() * (i + 1));
      const tmp = copy[i];
      copy[i] = copy[j];
      copy[j] = tmp;
    }
    return copy;
  }

  /** Derive a deterministic child PRNG for an independent substream. */
  function fork(label) {
    return createPrng(`${seed}:${label}`);
  }

  return Object.freeze({ next, int, pick, chance, hex, shuffle, fork });
}
