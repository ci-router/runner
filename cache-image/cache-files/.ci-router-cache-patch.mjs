// src/patch-main.ts
import { readFileSync, writeFileSync } from "node:fs";

// src/patch.ts
var RENAMES = [
  { from: "ACTIONS_CACHE_SERVICE_V2", to: "CI_ROUTER_CACHE_V2_OFF_" },
  { from: "ACTIONS_CACHE_URL", to: "CIR_CACHE_SRV_URL" }
].map((r) => ({ from: r.from, to: r.to.padEnd(r.from.length, "_") }));
for (const r of RENAMES) {
  if (r.to.length !== r.from.length || !/^[A-Za-z0-9_]+$/.test(r.to)) {
    throw new Error(`bad rename for ${r.from}`);
  }
}
var utf16 = (s) => Buffer.from(s, "utf16le");
function offsetsOf(file2, needle) {
  const out = [];
  let at = file2.indexOf(needle);
  while (at !== -1) {
    out.push(at);
    at = file2.indexOf(needle, at + 1);
  }
  return out;
}
function isWholeEntry(file2, at, chars) {
  const len = 2 * chars + 1;
  if (len >= 128 || at < 1 || file2[at - 1] !== len) return false;
  const terminal = file2[at + 2 * chars];
  return terminal === 0 || terminal === 1;
}
function checkUnpatched(file2) {
  const offsets = [];
  for (const r of RENAMES) {
    if (offsetsOf(file2, utf16(r.to)).length > 0) return { ok: false, reason: "already_patched" };
    const found = offsetsOf(file2, utf16(r.from));
    if (found.length !== 1) return { ok: false, reason: "count" };
    if (!isWholeEntry(file2, found[0], r.from.length))
      return { ok: false, reason: "not_whole_entry" };
    offsets.push(found[0]);
  }
  return { ok: true, offsets };
}
function checkPatched(file2) {
  return RENAMES.every((r) => {
    const found = offsetsOf(file2, utf16(r.to));
    return found.length === 1 && isWholeEntry(file2, found[0], r.to.length) && offsetsOf(file2, utf16(r.from)).length === 0;
  });
}
function applyPatch(file2) {
  const check = checkUnpatched(file2);
  if (!check.ok) return check;
  const patched = Buffer.from(file2);
  for (const r of RENAMES) {
    utf16(r.to).copy(patched, offsetsOf(file2, utf16(r.from))[0]);
  }
  return { ok: true, patched };
}

// src/patch-main.ts
var [cmd, file] = process.argv.slice(2);
if (!file || cmd !== "apply" && cmd !== "verify") {
  process.stderr.write("usage: ci-router-cache-patch apply|verify <file>\n");
  process.exit(2);
}
try {
  const bytes = readFileSync(file);
  if (cmd === "verify") process.exit(checkPatched(bytes) ? 0 : 1);
  const res = applyPatch(bytes);
  if (!res.ok) {
    process.stderr.write(`ci-router: cache patch refused (${res.reason})
`);
    process.exit(1);
  }
  writeFileSync(file, res.patched);
} catch {
  process.exit(1);
}
