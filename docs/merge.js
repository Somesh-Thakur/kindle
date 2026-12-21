// Item-level merge shared in spirit with the Kindle plugin (kindledesk.koplugin/main.lua: merge).
// Each item: {id, text, rev, updated, deleted?, done?, color?}. Higher rev wins, then newer `updated`.
// Deletes are tombstones (deleted: true) so they don't resurrect on the next sync.
function toList(x) {
  if (!x) return [];
  if (Array.isArray(x)) return x;
  return Object.values(x); // Lua's JSON encoder may emit {} for an empty list
}

function newer(a, b) {
  if ((a.rev || 0) !== (b.rev || 0)) return (a.rev || 0) > (b.rev || 0) ? a : b;
  return (a.updated || 0) >= (b.updated || 0) ? a : b;
}

function mergeItems(local, remote) {
  const byId = new Map();
  for (const it of toList(remote)) byId.set(it.id, it);
  for (const it of toList(local)) {
    const r = byId.get(it.id);
    byId.set(it.id, r ? newer(it, r) : it);
  }
  return [...byId.values()].sort((a, b) => (a.created || 0) - (b.created || 0));
}

if (typeof module !== "undefined") module.exports = { mergeItems, toList };
