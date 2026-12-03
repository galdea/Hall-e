// Exact upstream fast-sha256 1.3.0, https://github.com/dchest/fast-sha256-js (Unlicense).
// The pinned SHA-256 implementation exposes its eight chaining words for saving at block
// boundaries. Its distribution and license are included for offline Worker builds.
import sha256 from "./vendor/fast-sha256-1.3.0.cjs";

const blockSize = sha256.blockSize;
const stateFormat = /^1:(0|[1-9][0-9]{0,15}):([0-9a-f]{64}):((?:[0-9a-f]{2}){0,63})$/;

function hex(bytes) {
  return Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
}

function chainingWords(hash) {
  const words = new Uint32Array(8);
  hash._saveState(words);
  return Array.from(words, word => word.toString(16).padStart(8, "0")).join("");
}

const initialWords = chainingWords(new sha256.Hash());

function restore(hash, state) {
  if (typeof state !== "string" || state.length > 210) throw new Error("invalid_archive_hash_state");
  const fields = stateFormat.exec(state);
  if (!fields || fields[0] !== state) throw new Error("invalid_archive_hash_state");
  const count = Number(fields[1]);
  const words = fields[2];
  const pending = fields[3];
  if (!Number.isSafeInteger(count) || pending.length !== 2 * (count % blockSize) ||
      (count < blockSize && words !== initialWords)) throw new Error("invalid_archive_hash_state");
  const compressed = Uint32Array.from(words.match(/.{8}/g), value => parseInt(value, 16));
  hash._restoreState(compressed, count - pending.length / 2);
  const tail = Uint8Array.from(pending.match(/../g) ?? [], value => parseInt(value, 16));
  hash.update(tail);
}

// State belongs exclusively to the authenticated owner's private D1 upload row. It
// contains up to 63 residual input bytes. Never accept it from a client or log it.
// Replaying the same input and prior state yields the same new state and digest.
export function advanceArchiveHash(state, bytes, final = false) {
  if (!(bytes instanceof Uint8Array) || typeof final !== "boolean") throw new TypeError("invalid_archive_hash_input");
  const hash = new sha256.Hash();
  if (state !== null) restore(hash, state);
  if (!Number.isSafeInteger(hash.bytesHashed + bytes.length)) throw new RangeError("archive_hash_too_large");
  hash.update(bytes);
  const tail = hash.buffer.subarray(0, hash.bufferLength);
  const nextState = "1:" + hash.bytesHashed + ":" + chainingWords(hash) + ":" + hex(tail);
  return final ? {state: nextState, digest: hex(hash.digest())} : {state: nextState};
}
