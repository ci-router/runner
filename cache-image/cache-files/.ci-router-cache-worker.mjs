// src/worker-main.ts
import { execFileSync, spawn } from "node:child_process";
import { constants, closeSync, existsSync, fstatSync, openSync, writeSync } from "node:fs";
import * as http2 from "node:http";
import { isIPv4 } from "node:net";
import { networkInterfaces, tmpdir } from "node:os";
import { join } from "node:path";

// src/boot.ts
function parseBoot(text) {
  try {
    const raw = JSON.parse(Buffer.from(text.trim(), "base64").toString("utf8"));
    if (!raw || typeof raw !== "object") return null;
    const b = raw;
    if (typeof b.api !== "string" || typeof b.region !== "string" || typeof b.token !== "string" || !b.token || !Number.isSafeInteger(b.repositoryId) || !Number.isSafeInteger(b.runId) || !Number.isSafeInteger(b.runAttempt)) {
      return null;
    }
    const api = new URL(b.api);
    const loopback = api.hostname === "127.0.0.1" || api.hostname === "localhost";
    if (api.protocol !== "https:" && !(api.protocol === "http:" && loopback)) return null;
    return {
      api: b.api.replace(/\/+$/, ""),
      region: b.region,
      token: b.token,
      repositoryId: b.repositoryId,
      runId: b.runId,
      runAttempt: b.runAttempt
    };
  } catch {
    return null;
  }
}

// src/server.ts
import { createHash, timingSafeEqual } from "node:crypto";
import * as http from "node:http";
import * as https from "node:https";
import { Transform, pipeline } from "node:stream";
var API_TIMEOUT_MS = 5e3;
var COMPLETE_TIMEOUT_MS = 3e4;
var LOOPBACK = /* @__PURE__ */ new Set(["127.0.0.1", "::1", "::ffff:127.0.0.1"]);
var PART_IDLE_TIMEOUT_MS = 6e4;
var TWIRP = "/twirp/github.actions.results.api.v1.CacheService";
var PART_UNIT = 5 * 1024 * 1024;
var MAX_PART_BYTES = 5 * 1024 * 1024 * 1024;
var MAX_UPLOADS = 16;
var MAX_TRACKED_UPLOADS = 256;
var UPLOAD_IDLE_MS = 10 * 6e4;
var MAX_JSON_BYTES = 64 * 1024;
var MAX_BUFFERED_PART_BYTES = 64 * 1024 * 1024;
var MAX_BUFFERED_TOTAL_BYTES = 192 * 1024 * 1024;
var PART_RETRY_BUDGET_MS = 45e3;
var PART_ATTEMPTS = 3;
var PART_RETRY_MS = 250;
var FINALIZE_ATTEMPTS = 3;
var sleep = (ms) => new Promise((r) => setTimeout(r, ms));
var CACHE_KEY_PATTERN = /^[0-9a-f]{64}$/;
var BRIDGE_CONTROL_PROTOCOL_REVISION = 1;
var send = (res, status, body) => {
  if (res.headersSent) {
    res.destroy();
    return;
  }
  if (body === void 0) {
    res.writeHead(status).end();
    return;
  }
  const text = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json",
    "content-length": Buffer.byteLength(text)
  }).end(text);
};
async function readJson(req) {
  const chunks = [];
  let size = 0;
  for await (const c of req) {
    size += c.length;
    if (size > MAX_JSON_BYTES) return null;
    chunks.push(c);
  }
  try {
    const v = JSON.parse(Buffer.concat(chunks).toString("utf8"));
    return v && typeof v === "object" && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}
function createWorker(opts) {
  const { boot } = opts;
  const apiOrigin = new URL(boot.api).origin;
  const apiTimeout = opts.apiTimeoutMs ?? API_TIMEOUT_MS;
  const insecureOk = new URL(boot.api).protocol === "http:";
  let runtimeTokenHash = null;
  let nextId = 1e3 + Math.floor(Math.random() * 1e6);
  const uploads = /* @__PURE__ */ new Map();
  let pendingReserves = 0;
  let bufferedBytes = 0;
  async function api(path, body, timeoutMs = apiTimeout) {
    try {
      const res = await fetch(boot.api + path, {
        method: "POST",
        redirect: "error",
        headers: { authorization: `Bearer ${boot.token}`, "content-type": "application/json" },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(timeoutMs)
      });
      if (!res.ok) return null;
      const v = await res.json();
      return v && typeof v === "object" ? v : null;
    } catch {
      return null;
    }
  }
  const keyBytes = Buffer.from(opts.key);
  const keyOk = (given) => {
    const b = Buffer.from(given);
    return b.length === keyBytes.length && timingSafeEqual(b, keyBytes);
  };
  const authorised = (req) => {
    const m = /^Bearer (.+)$/.exec(req.headers.authorization ?? "");
    if (!m) return false;
    const hash = createHash("sha256").update(m[1]).digest("hex");
    runtimeTokenHash ??= hash;
    return runtimeTokenHash === hash;
  };
  function putBuffer(target, data) {
    return new Promise((resolve) => {
      const mod = target.protocol === "https:" ? https : http;
      const out = mod.request(
        target,
        { method: "PUT", headers: { "content-length": String(data.length) } },
        (res) => {
          res.resume();
          const etag = res.headers.etag;
          resolve(res.statusCode && res.statusCode < 300 && typeof etag === "string" ? etag : null);
        }
      );
      out.setTimeout(PART_IDLE_TIMEOUT_MS, () => out.destroy());
      out.on("error", () => resolve(null));
      out.end(data);
    });
  }
  async function putPart(url, req, length) {
    let target;
    try {
      target = new URL(url);
    } catch {
      return null;
    }
    if (target.protocol !== "https:" && !(insecureOk && target.protocol === "http:")) return null;
    if (length > MAX_BUFFERED_PART_BYTES || bufferedBytes + 2 * length > MAX_BUFFERED_TOTAL_BYTES) {
      return putStream(target, req, length);
    }
    bufferedBytes += 2 * length;
    try {
      return await putBuffered(target, req, length);
    } finally {
      bufferedBytes -= 2 * length;
    }
  }
  async function putBuffered(target, req, length) {
    const chunks = [];
    let seen = 0;
    try {
      for await (const c of req) {
        seen += c.length;
        if (seen > length) return null;
        chunks.push(c);
      }
    } catch {
      return null;
    }
    if (seen !== length) return null;
    const data = Buffer.concat(chunks, length);
    const began = Date.now();
    for (let attempt = 0; attempt < PART_ATTEMPTS; attempt++) {
      if (attempt > 0) {
        if (Date.now() - began > PART_RETRY_BUDGET_MS) return null;
        await sleep(PART_RETRY_MS * 4 ** (attempt - 1));
      }
      const etag = await putBuffer(target, data);
      if (etag) return etag;
    }
    return null;
  }
  function putStream(target, req, length) {
    return new Promise((resolve) => {
      const mod = target.protocol === "https:" ? https : http;
      const out = mod.request(
        target,
        { method: "PUT", headers: { "content-length": String(length) } },
        (res) => {
          res.resume();
          const etag = res.headers.etag;
          resolve(res.statusCode && res.statusCode < 300 && typeof etag === "string" ? etag : null);
        }
      );
      out.setTimeout(PART_IDLE_TIMEOUT_MS, () => out.destroy());
      out.on("error", () => resolve(null));
      let seen = 0;
      const exact = new Transform({
        transform(chunk2, _enc, cb) {
          seen += chunk2.length;
          if (seen > length) return cb(new Error("chunk longer than its range"));
          cb(null, chunk2);
        },
        flush(cb) {
          cb(seen === length ? null : new Error("chunk shorter than its range"));
        }
      });
      pipeline(req, exact, out, (err) => {
        if (err) out.destroy();
      });
    });
  }
  async function lookup(url, res) {
    const keys = (url.searchParams.get("keys") ?? "").split(",").filter(Boolean);
    const version = url.searchParams.get("version") ?? "";
    if (keys.length === 0 || !version) return send(res, 204);
    const got = await api(`${TWIRP}/GetCacheEntryDownloadURL`, {
      key: keys[0],
      restore_keys: keys.slice(1),
      version
    });
    const location = got?.signed_download_url;
    if (got?.ok !== true || typeof location !== "string") return send(res, 204);
    send(res, 200, {
      cacheKey: typeof got.matched_key === "string" ? got.matched_key : keys[0],
      scope: "ci-router",
      creationTime: (/* @__PURE__ */ new Date()).toISOString(),
      archiveLocation: location
    });
  }
  const drain = (req) => new Promise((resolve) => {
    const timer = setTimeout(resolve, PART_IDLE_TIMEOUT_MS);
    const done = () => {
      clearTimeout(timer);
      resolve();
    };
    req.on("end", done);
    req.on("close", done);
    req.on("error", done);
    req.resume();
  });
  const sweep = (now) => {
    for (const [id, up] of uploads) if (now - up.at > UPLOAD_IDLE_MS) uploads.delete(id);
    while (uploads.size >= MAX_TRACKED_UPLOADS) {
      const oldest = uploads.keys().next().value;
      if (oldest === void 0) break;
      uploads.delete(oldest);
    }
  };
  const discardUpload = (key, version, now) => {
    sweep(now);
    const id = nextId++;
    uploads.set(id, {
      key,
      version,
      uploadPath: "",
      parts: /* @__PURE__ */ new Map(),
      done: false,
      discard: true,
      at: now
    });
    return id;
  };
  async function reserve(req, res) {
    const body = await readJson(req);
    const key = body?.key;
    const version = body?.version;
    if (typeof key !== "string" || typeof version !== "string") {
      return send(res, 409, { message: "not saved" });
    }
    const now = Date.now();
    sweep(now);
    const live = [...uploads.values()].filter((u) => !u.discard).length + pendingReserves;
    let got = null;
    if (live < MAX_UPLOADS) {
      pendingReserves++;
      try {
        got = await api(`${TWIRP}/CreateCacheEntry`, { key, version });
      } finally {
        pendingReserves--;
      }
    }
    const signed = got?.signed_upload_url;
    let uploadPath = null;
    if (got?.ok === true && typeof signed === "string") {
      try {
        const u = new URL(signed);
        if (u.origin === apiOrigin && /^\/v1\/cache\/uploads\/[A-Za-z0-9_-]+$/.test(u.pathname)) {
          uploadPath = u.pathname;
        }
      } catch {
        uploadPath = null;
      }
    }
    if (uploadPath === null) {
      opts.onDiscard?.("reserve_refused");
      return send(res, 201, { cacheId: discardUpload(key, version, now) });
    }
    const id = nextId++;
    uploads.set(id, {
      key,
      version,
      uploadPath,
      parts: /* @__PURE__ */ new Map(),
      done: false,
      discard: false,
      at: now
    });
    send(res, 201, { cacheId: id });
  }
  async function chunk(id, req, res) {
    const up = uploads.get(id);
    if (!up || up.done) {
      await drain(req);
      return send(res, 204);
    }
    up.at = Date.now();
    if (up.discard) {
      await drain(req);
      return send(res, 204);
    }
    const range = /^bytes (\d+)-(\d+)\/(?:\*|\d+)$/.exec(
      String(req.headers["content-range"] ?? "")
    );
    const start = range ? Number(range[1]) : -1;
    const length = range ? Number(range[2]) - start + 1 : 0;
    if (!Number.isSafeInteger(start) || length < 1 || length > MAX_PART_BYTES || req.headers["content-length"] !== void 0 && Number(req.headers["content-length"]) !== length) {
      up.discard = true;
      opts.onDiscard?.("bad_chunk");
      await drain(req);
      return send(res, 204);
    }
    const partNumber = Math.floor(start / PART_UNIT) + 1;
    const clash = [...up.parts.values()].find(
      (p) => p.partNumber === partNumber && p.start !== start
    );
    const url = clash ? null : await api(`${up.uploadPath}/parts`, { partNumber, contentLength: length });
    const target = url?.url;
    if (typeof target !== "string") {
      up.discard = true;
      opts.onDiscard?.("part_url");
      await drain(req);
      return send(res, 204);
    }
    const etag = await putPart(target, req, length);
    if (!etag) {
      up.discard = true;
      opts.onDiscard?.("part_put");
      return send(res, 204);
    }
    up.parts.set(start, { partNumber, start, length, etag });
    send(res, 204);
  }
  async function commit(id, req, res) {
    const up = uploads.get(id);
    const body = await readJson(req);
    const size = body?.size;
    if (!up || up.done || typeof size !== "number" || !Number.isSafeInteger(size) || size < 1) {
      return send(res, 204);
    }
    up.done = true;
    uploads.delete(id);
    if (up.discard) return send(res, 204);
    const parts = [...up.parts.values()].sort((a, b) => a.start - b.start);
    let at = 0;
    let whole = true;
    for (const p of parts) {
      if (p.start !== at) whole = false;
      at += p.length;
    }
    if (!whole || at !== size) {
      opts.onDiscard?.("incomplete");
      return send(res, 204);
    }
    const completed = await api(
      `${up.uploadPath}/complete`,
      { parts: parts.map((p) => ({ partNumber: p.partNumber, etag: p.etag })) },
      opts.apiTimeoutMs ?? COMPLETE_TIMEOUT_MS
    );
    if (completed?.ok !== true) {
      opts.onDiscard?.("complete");
      return send(res, 204);
    }
    for (let attempt = 0; attempt < FINALIZE_ATTEMPTS; attempt++) {
      if (attempt > 0) await sleep(PART_RETRY_MS * 4 ** (attempt - 1));
      const done = await api(`${TWIRP}/FinalizeCacheEntryUpload`, {
        key: up.key,
        version: up.version,
        size_bytes: String(size)
      });
      if (done !== null) {
        if (done.ok !== true) opts.onDiscard?.("finalize");
        break;
      }
      if (attempt === FINALIZE_ATTEMPTS - 1) opts.onDiscard?.("finalize");
    }
    send(res, 204);
  }
  return (req, res) => {
    req.on("error", () => {
    });
    void (async () => {
      try {
        const url = new URL(req.url ?? "/", "http://worker");
        if (url.pathname === "/_ci_router/ping") {
          if (req.method === "GET") {
            return send(res, 200, { ci_router_cache_worker: 1, bridge: null });
          }
          if (req.method === "POST" && req.socket.localAddress === "127.0.0.1" && req.socket.remoteAddress === "127.0.0.1" && opts.refreshBridge) {
            req.resume();
            return send(res, 200, {
              ci_router_cache_worker: 1,
              bridgeProtocol: BRIDGE_CONTROL_PROTOCOL_REVISION,
              ...await opts.refreshBridge()
            });
          }
          return send(res, 404, { message: "not found" });
        }
        if (url.pathname === "/_ci_router/stop" && req.method === "POST") {
          if (!LOOPBACK.has(req.socket.localAddress ?? ""))
            return send(res, 404, { message: "not found" });
          send(res, 200, {});
          opts.onStop?.();
          return;
        }
        const miss = req.method === "GET" ? 204 : 409;
        const keyed = /^\/k\/([0-9a-f]{64})(\/_apis\/artifactcache\/.*)$/.exec(url.pathname);
        const m = /^\/_apis\/artifactcache\/(cache|caches)(?:\/(\d+))?\/?$/.exec(
          keyed?.[2] ?? url.pathname
        );
        if (!m) {
          req.resume();
          return send(res, 404, { message: "not found" });
        }
        if (!keyed || !keyOk(keyed[1]) || !authorised(req)) {
          req.resume();
          return send(res, miss, miss === 204 ? void 0 : { message: "not available" });
        }
        const id = m[2] ? Number(m[2]) : null;
        if (req.method === "GET" && m[1] === "cache") return await lookup(url, res);
        if (req.method === "GET" && m[1] === "caches") {
          req.resume();
          return send(res, 200, { totalCount: 0, artifactCaches: [] });
        }
        if (req.method === "POST" && m[1] === "caches" && id === null)
          return await reserve(req, res);
        if (req.method === "PATCH" && m[1] === "caches" && id !== null)
          return await chunk(id, req, res);
        if (req.method === "POST" && m[1] === "caches" && id !== null)
          return await commit(id, req, res);
        req.resume();
        send(res, 404, { message: "not found" });
      } catch {
        req.resume();
        if (req.method === "GET") send(res, 204);
        else send(res, 409, { message: "not available" });
      }
    })();
  };
}

// src/worker-main.ts
var PORT = Number(process.env.CI_ROUTER_CACHE_PORT) || 47391;
var START_WAIT_MS = 1e4;
var CONTROL_TIMEOUT_MS = 1e3;
var BRIDGE_BIND_TIMEOUT_MS = 500;
var SUPERVISOR = `blob=$(cat)
n=0
t0=$(date +%s)
while :; do
  printf '%s' "$blob" | "$1" "$2" serve
  [ "$?" -eq 0 ] && exit 0
  now=$(date +%s)
  if [ $((now - t0)) -ge 60 ]; then n=0; t0=$now; fi
  n=$((n + 1))
  [ "$n" -le 10 ] || exit 1
  sleep 0.05
done`;
var cacheKey = () => {
  const key = process.env.CI_ROUTER_CACHE_KEY ?? "";
  return CACHE_KEY_PATTERN.test(key) ? key : null;
};
var IP_BINARIES = ["/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip", "/bin/ip"];
var IP_TIMEOUT_MS = 200;
var docker0FromIp = () => {
  const ip = IP_BINARIES.find((p) => existsSync(p));
  if (!ip) return null;
  try {
    const out = execFileSync(ip, ["-4", "-o", "addr", "show", "dev", "docker0"], {
      encoding: "utf8",
      env: { LC_ALL: "C" },
      stdio: ["ignore", "pipe", "ignore"],
      timeout: IP_TIMEOUT_MS
    });
    return /^\d+:\s+docker0\s+inet\s+(\d{1,3}(?:\.\d{1,3}){3})\//m.exec(out)?.[1] ?? null;
  } catch {
    return null;
  }
};
var bridgeAddress = () => {
  const docker0 = networkInterfaces().docker0;
  const address = docker0 ? docker0.find((a) => a.family === "IPv4")?.address : docker0FromIp() ?? void 0;
  return address && isIPv4(address) && address !== "0.0.0.0" && !address.startsWith("127.") ? address : null;
};
var ping = (method = "GET") => new Promise((resolve) => {
  const req = http2.request(
    {
      host: "127.0.0.1",
      port: PORT,
      path: "/_ci_router/ping",
      method,
      signal: AbortSignal.timeout(CONTROL_TIMEOUT_MS)
    },
    (res) => {
      res.on("error", () => resolve(null));
      let body = "";
      res.on("data", (c) => {
        body += c;
      });
      res.on("end", () => {
        try {
          const v = JSON.parse(body);
          if (res.statusCode !== 200 || v.ci_router_cache_worker !== 1) return resolve(null);
          let refusalStatus;
          if (v.bridgeProtocol === BRIDGE_CONTROL_PROTOCOL_REVISION && v.bridge === null) {
            if (v.bridgeUnavailable === true) refusalStatus = 42;
            else if (v.bridgeUnavailable === void 0) refusalStatus = 41;
          }
          resolve({
            bridge: typeof v.bridge === "string" ? v.bridge : null,
            ...v.bridgeUnavailable === true ? { bridgeUnavailable: true } : {},
            ...refusalStatus === void 0 ? {} : { refusalStatus }
          });
        } catch {
          resolve(null);
        }
      });
    }
  );
  req.on("error", () => resolve(null));
  req.end();
});
async function readStdin() {
  const chunks = [];
  for await (const c of process.stdin) chunks.push(c);
  return Buffer.concat(chunks).toString("utf8");
}
async function serve(boot, key) {
  process.on("uncaughtException", () => {
  });
  process.on("unhandledRejection", () => {
  });
  let stopping = false;
  let bound;
  let pending;
  const onStop = () => {
    stopping = true;
    pending?.controller.abort();
    bound?.server.close();
    loopback.close();
    setTimeout(() => process.exit(0), 100).unref();
  };
  const unavailable = { bridge: null, bridgeUnavailable: true };
  const refreshBridge = async () => {
    if (stopping) return unavailable;
    if (pending) return pending.ready;
    if (bound) {
      if (bound.server.listening && bound.host === bridgeAddress()) return { bridge: bound.host };
      bound.server.close();
      return unavailable;
    }
    const host = bridgeAddress();
    if (!host) return { bridge: null };
    const server = http2.createServer(listener);
    const controller = new AbortController();
    const ready = (async () => {
      const deadline = performance.now() + BRIDGE_BIND_TIMEOUT_MS;
      const timer = setTimeout(() => controller.abort(), BRIDGE_BIND_TIMEOUT_MS);
      try {
        const listening = await new Promise((resolve) => {
          controller.signal.addEventListener("abort", () => resolve(false), { once: true });
          server.on("error", () => resolve(false));
          server.listen({ port: PORT, host, signal: controller.signal }, () => resolve(true));
        });
        const address = server.address();
        if (listening && !stopping && !controller.signal.aborted && performance.now() < deadline && address && typeof address !== "string" && address.address === host && address.port === PORT && host === bridgeAddress()) {
          bound = { host, server };
          return { bridge: host };
        }
        return unavailable;
      } finally {
        clearTimeout(timer);
        if (bound?.server !== server) controller.abort();
        pending = void 0;
      }
    })();
    pending = { controller, ready };
    return ready;
  };
  const logPath = join(tmpdir(), "ci-router-cache-worker.log");
  const onDiscard = (reason) => {
    try {
      const fd = openSync(
        logPath,
        constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT | constants.O_NOFOLLOW | constants.O_NONBLOCK,
        384
      );
      try {
        const st = fstatSync(fd);
        if (st.isFile() && st.size < 64 * 1024) {
          writeSync(fd, `${(/* @__PURE__ */ new Date()).toISOString()} save discarded: ${reason}
`);
        }
      } finally {
        closeSync(fd);
      }
    } catch {
    }
  };
  const listener = createWorker({ boot, key, onStop, refreshBridge, onDiscard });
  const loopback = http2.createServer(listener);
  if ((await refreshBridge()).bridgeUnavailable) throw new Error("cache bridge bind failed");
  await new Promise((resolve, reject) => {
    loopback.once("error", reject);
    loopback.listen(PORT, "127.0.0.1", resolve);
  });
}
async function main() {
  const cmd = process.argv[2];
  if (cmd === "serve") {
    const key = cacheKey();
    const boot = parseBoot(await readStdin());
    if (!boot || !key) return 1;
    await serve(boot, key);
    return -1;
  }
  if (cmd === "start") {
    const blob = await readStdin();
    if (!parseBoot(blob) || !cacheKey()) return 1;
    const child = spawn(
      "/bin/sh",
      ["-c", SUPERVISOR, "ci-router-cache-supervisor", process.execPath, process.argv[1]],
      {
        stdio: ["pipe", "ignore", "ignore"]
      }
    );
    let gone = false;
    child.on("error", () => {
      gone = true;
    });
    child.on("exit", () => {
      gone = true;
    });
    child.stdin.on("error", () => {
    });
    child.stdin.end(blob);
    const deadline = Date.now() + START_WAIT_MS;
    while (Date.now() < deadline && !gone) {
      if (await ping()) return 0;
      await new Promise((r) => setTimeout(r, 100));
    }
    child.kill();
    return 1;
  }
  if (cmd === "ping") return await ping() ? 0 : 1;
  if (cmd === "stop") {
    await new Promise((resolve) => {
      const req = http2.request(
        { host: "127.0.0.1", port: PORT, path: "/_ci_router/stop", method: "POST", timeout: 1e3 },
        (res) => {
          res.resume();
          res.on("end", () => resolve());
        }
      );
      req.on("error", () => resolve());
      req.on("timeout", () => req.destroy());
      req.end();
    });
    return 0;
  }
  if (cmd === "env") {
    const key = cacheKey();
    if (!key) return 3;
    const up = await ping("POST");
    if (!up) return 4;
    if (up.bridgeUnavailable || !up.bridge && existsSync(process.env.CI_ROUTER_DOCKER_SOCK ?? "/var/run/docker.sock"))
      return up.refusalStatus ?? 5;
    process.stdout.write(
      `ACTIONS_CACHE_URL=http://${up.bridge ?? "127.0.0.1"}:${PORT}/k/${key}/
`
    );
    return 0;
  }
  return 2;
}
main().then(
  (code) => {
    if (code >= 0) process.exit(code);
  },
  () => process.exit(1)
);
