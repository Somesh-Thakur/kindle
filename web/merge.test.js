// Run: node merge.test.js
const assert = require("assert");
const { mergeItems } = require("./merge.js");

const base = { id: "a", text: "milk", rev: 1, updated: 100, created: 1 };

// add on both sides -> both kept
let m = mergeItems([base, { id: "k", text: "kindle", rev: 1, updated: 200, created: 2 }],
                   [base, { id: "w", text: "web", rev: 1, updated: 150, created: 3 }]);
assert.deepStrictEqual(m.map(i => i.id), ["a", "k", "w"]);

// delete on one side (rev 2) vs untouched other side -> stays deleted
m = mergeItems([{ ...base, rev: 2, deleted: true, updated: 300 }], [base]);
assert.strictEqual(m[0].deleted, true);

// delete on web (rev 2, t=300) vs edit on Kindle with a wrong clock (rev 2, t=50) -> newer timestamp wins
m = mergeItems([{ ...base, rev: 2, text: "oat milk", updated: 50 }], [{ ...base, rev: 2, deleted: true, updated: 300 }]);
assert.strictEqual(m[0].deleted, true);

// more edits win even if clock is behind
m = mergeItems([{ ...base, rev: 5, text: "x", updated: 1 }], [{ ...base, rev: 2, updated: 999 }]);
assert.strictEqual(m[0].text, "x");

// "409 retry": merging local again onto a newer remote keeps both changes
const remoteAfterConflict = [{ ...base, rev: 2, done: true, updated: 400 }, { id: "n", text: "new", rev: 1, updated: 401, created: 9 }];
m = mergeItems([base, { id: "k2", text: "mine", rev: 1, updated: 402, created: 10 }], remoteAfterConflict);
assert.deepStrictEqual(m.map(i => i.id), ["a", "n", "k2"]);
assert.strictEqual(m[0].done, true);

// Lua's {} for empty list
assert.deepStrictEqual(mergeItems({}, []), []);
console.log("merge tests ok");
