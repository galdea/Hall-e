import test from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {advanceArchiveHash} from "../src/archive-sha256.mjs";

const utf8 = new TextEncoder();
const empty = new Uint8Array();
const reference = bytes => createHash("sha256").update(bytes).digest("hex");

function stream(bytes, widths) {
  let state = null, offset = 0, step = 0;
  while (offset < bytes.length) {
    const end = Math.min(offset + widths[step % widths.length], bytes.length);
    const checkpoint = advanceArchiveHash(state, bytes.subarray(offset, end));
    assert.deepEqual(Object.keys(checkpoint), ["state"]);
    assert.ok(checkpoint.state.length <= 210);
    state = JSON.parse(JSON.stringify(checkpoint)).state;
    offset = end;
    step++;
  }
  return advanceArchiveHash(state, empty, true);
}

test("checkpointed SHA-256 matches the NIST known-answer vectors", () => {
  const vectors = [
    ["", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"],
    ["abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"],
    ["abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"],
    ["a".repeat(1_000_000), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"],
  ];
  for (const [message, digest] of vectors) {
    const bytes = utf8.encode(message);
    assert.equal(advanceArchiveHash(null, bytes, true).digest, digest);
    assert.equal(stream(bytes, [1, 17, 4093]).digest, digest);
  }
});

test("rehydrates every tail length and both SHA-256 padding boundaries", () => {
  const fixture = Uint8Array.from({length: 513}, (_, index) => (index * 19 + 23) & 255);
  for (let length = 0; length <= fixture.length; length++) {
    const bytes = fixture.subarray(0, length);
    assert.equal(stream(bytes, [1, 62, 64, 65]).digest, reference(bytes));
  }
  const first = utf8.encode("leading fragment");
  const second = utf8.encode("first continuation"), third = utf8.encode("second continuation");
  const {state} = advanceArchiveHash(null, first);
  for (const ending of [second, third]) {
    const result = advanceArchiveHash(state, ending, true);
    assert.equal(result.digest, reference(Buffer.concat([first, ending])));
    assert.deepEqual(advanceArchiveHash(state, ending, true), result);
    assert.equal(advanceArchiveHash(result.state, empty, true).digest, result.digest);
  }
});

test("hashes the uploaded UTF-8 bytes across codepoint and 64KiB chunk boundaries", () => {
  const input = utf8.encode('{"texto":"Reunión 🎙️ 東京 e\u0301"}\n'.repeat(80_000));
  for (const widths of [[65_536], [65_535, 65_537], [53, 32771, 1, 4093]]) {
    assert.equal(stream(input, widths).digest, reference(input));
  }
});

test("rejects malformed persisted state and unsafe byte counts before accepting input", () => {
  const {state} = advanceArchiveHash(null, utf8.encode("a"));
  const initialWords = state.split(":")[2];
  for (const bad of [undefined, {}, 1, "", "2:1:" + initialWords + ":61", state + "\n",
    "1:01:" + initialWords + ":61", "1:-1:" + initialWords + ":61", "1:2:" + initialWords + ":61",
    "1:1:" + initialWords + ":xp", "1:1:" + initialWords.slice(2) + ":61", "1:1:" + "0".repeat(64) + ":61",
    "1:0:" + initialWords + ":" + "00".repeat(64), "1:9007199254740992:" + initialWords + ":", "0".repeat(4096)]) {
    assert.throws(() => advanceArchiveHash(bad, empty), /invalid_archive_hash_state/);
  }
  const lastSafe = "1:9007199254740991:" + initialWords + ":" + "01".repeat(63);
  assert.throws(() => advanceArchiveHash(lastSafe, Uint8Array.of(42)), /archive_hash_too_large/);
  assert.throws(() => advanceArchiveHash(null, "text"), /invalid_archive_hash_input/);
  assert.throws(() => advanceArchiveHash(null, empty, "true"), /invalid_archive_hash_input/);
});
