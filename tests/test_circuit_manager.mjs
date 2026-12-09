import assert from "node:assert/strict";
import { once } from "node:events";
import { spawn, spawnSync } from "node:child_process";
import { createInterface } from "node:readline";
import { test } from "node:test";

import { countReadyCircuits, sdkOperation } from "../server.mjs";

const project = new URL("../", import.meta.url);

test("readiness requires an initialized manager and a fresh, built GENERAL circuit", () => {
  const built = { status: "BUILT", purpose: "GENERAL", hops: [{}, {}] };
  assert.equal(countReadyCircuits(true, [built], 100, 145), 1);
  assert.equal(countReadyCircuits(false, [built], 100, 101), 0);
  assert.equal(countReadyCircuits(true, [built], 100, 146), 0);
  assert.equal(countReadyCircuits(true, [built], 100, 99), 0);
  for (const circuit of [
    { ...built, status: "EXTENDED" },
    { ...built, status: "ESTABLISHING" },
    { ...built, purpose: "MEASURE_TIMEOUT" },
    { ...built, hops: [] },
  ]) {
    assert.equal(countReadyCircuits(true, [circuit], 100, 101), 0);
  }
});

test("SDK operations preserve success and rejection, and terminate a stuck owner", async () => {
  assert.equal(await sdkOperation("success", 100, async () => 1), 1);
  await assert.rejects(() => sdkOperation("failure", 100, async () => { throw Error("failed"); }), /failed/);
  const check = spawnSync(process.execPath, ["--input-type=module", "-e",
    "import { sdkOperation } from './server.mjs'; await sdkOperation('test init', 50, () => new Promise(() => {}));",
  ], { cwd: project, encoding: "utf8", timeout: 10000 });
  assert.ifError(check.error);
  assert.equal(check.status, 1, check.stderr);
  assert.match(check.stderr, /test init timed out/);
});

test("HTTP startup without anon reports unavailable circuits and validates lookup input", { timeout: 15000 }, async t => {
  const server = spawn(process.execPath, ["server.mjs"], {
    cwd: project,
    env: { ...process.env, MGR_HOST: "127.0.0.1", MGR_PORT: "0", MGR_CONTROL_HOST: "127.0.0.1", MGR_CONTROL_PORT: "0" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  const errors = [];
  server.stderr.on("data", chunk => errors.push(chunk.toString()));
  const closed = once(server, "close");
  t.after(async () => {
    server.kill();
    await closed;
  });

  const lines = createInterface({ input: server.stdout });
  let base;
  for await (const line of lines) {
    const prefix = "Circuit manager API on ";
    if (line.startsWith(prefix)) {
      base = line.slice(prefix.length);
      break;
    }
  }
  assert.ok(base, errors.join(""));
  for (const route of ["/health", "/status", "/wait-ready?timeout=0"]) {
    const response = await fetch(new URL(route, base));
    assert.equal(response.status, 200);
    assert.equal((await response.json()).ready, false);
  }
  const lookup = await fetch(new URL("/debug/ip2cc?ip=localhost", base));
  assert.equal(lookup.status, 400);
  const invalidTimeout = await fetch(new URL("/wait-ready?timeout=invalid", base));
  assert.equal(invalidTimeout.status, 400);
});
