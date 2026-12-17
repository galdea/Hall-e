// ADR 0010 phase 0: the fail-closed preconditions seen from the Worker's own entry point, and
// the configuration files that are allowed to open them. The spend ledger is slice S4b.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import accountWorker from "../src/account-worker.mjs";
import { handleBrowserAuth } from "../src/account-browser.mjs";
import { handleRecording } from "../src/account-recording.mjs";
import { memoryRecordingBucket, openAccountDatabase } from "../test-support/account.mjs";

const prefix = "https://halle.test/account/v1";
// Whole-line comments only: "https://" lives inside the string values.
const config = (name) =>
  JSON.parse(
    readFileSync(new URL(`../${name}`, import.meta.url), "utf8")
      .split("\n")
      .filter((line) => !line.trimStart().startsWith("//"))
      .join("\n"),
  );

function worker(t, vars = {}) {
  const env = {
    ACCOUNT_DB: openAccountDatabase(),
    ACCOUNT_AUDIO: memoryRecordingBucket(),
    ACCOUNT_AUTH_SECRET: "synthetic-hardening-fixture-secret-never-deployed",
    ACCOUNT_GOOGLE_CLIENT_ID: "synthetic-client",
    ACCOUNT_GOOGLE_CLIENT_SECRET: "synthetic-secret",
    ACCOUNT_PUBLIC_ORIGIN: "https://halle.test",
    ...vars,
  };
  t.after(() => env.ACCOUNT_DB.close());
  const call = async (method, route, body, bearer = true) => {
    const headers = new Headers(bearer ? { authorization: "Bearer " + "a".repeat(43) } : {});
    if (body !== undefined) headers.set("content-type", "application/json");
    const response = await accountWorker.fetch(
      new Request(prefix + route, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) }),
      env,
      { waitUntil: () => {} },
    );
    return { status: response.status, body: await response.json().catch(() => null) };
  };
  return { env, call };
}

test("ADR 0010: a Worker deployed without a roster refuses every route by its own code", async (t) => {
  const { env, call } = worker(t);
  const closed = { status: 503, body: { error: "roster_unconfigured" } };
  for (const [method, route, body] of [
    ["GET", "/meetings"],
    ["PUT", "/meetings/00000000-0000-4000-8000-000000000001", { startAt: null }],
    ["GET", "/meetings/00000000-0000-4000-8000-000000000001/recordings/00000000-0000-4000-8000-000000000002/transcript"],
    ["GET", "/projects"],
    ["PUT", "/projects/00000000-0000-4000-8000-000000000001", { baseRevision: 0, name: "Fixture" }],
    ["PUT", "/transcript-archive/00000000-0000-4000-8000-000000000001", {}],
    ["GET", "/calendar-accounts"],
    ["GET", "/agent-tokens"],
    ["POST", "/account/delete", { confirmation: "DELETE" }],
    ["POST", "/auth/email/start", { email: "ana@example.test" }],
    ["GET", "/auth/session"],
  ]) {
    assert.deepEqual(await call(method, route, body), closed, `${method} ${route}`);
  }
  // Hosted MCP also fails closed with 503 roster_unconfigured rather than 401 when enabled without a roster.
  env.ACCOUNT_MCP = "on";
  const mcpRes = await accountWorker.fetch(
    new Request("https://halle.test/mcp", {
      method: "POST",
      headers: { "content-type": "application/json", authorization: "Bearer halle_at_" + "a".repeat(43) },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
    }),
    env,
    { waitUntil: () => {} },
  );
  assert.equal(mcpRes.status, 503);
  assert.deepEqual(await mcpRes.json(), { error: "roster_unconfigured" });
  delete env.ACCOUNT_MCP;
  // The browser flow stops at its entry, so nothing reaches Google or the token exchange.
  const browser = await handleBrowserAuth(
    new Request(prefix + "/auth/browser/start", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({}),
    }),
    env,
  );
  assert.equal(browser.status, 503);
  assert.deepEqual(await browser.json(), { error: "roster_unconfigured" });
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_browser_attempts").first("n"), 0);
  // Routing answers are unchanged: an outsider still learns nothing about the service.
  assert.deepEqual(await call("GET", "/unknown"), { status: 404, body: { error: "not_found" } });

  // A configured roster, or the development flag, restores the ordinary unauthorized answer.
  env.ACCOUNT_ALLOWED_EMAILS = "ana@example.test";
  assert.deepEqual(await call("GET", "/meetings"), { status: 401, body: { error: "unauthorized" } });
  delete env.ACCOUNT_ALLOWED_EMAILS;
  env.ACCOUNT_RELAXED_LIMITS = "yes";
  assert.deepEqual(await call("GET", "/meetings"), { status: 401, body: { error: "unauthorized" } });
});

test("ADR 0010: local and staging carry the relaxing flag and production carries none", () => {
  for (const name of ["wrangler.account.local.jsonc", "wrangler.account.staging.jsonc"]) {
    // scripts/account-staging-native-smoke.mjs reads the staging file with a strict parse,
    // so neither of these may gain a comment.
    const parsed = JSON.parse(readFileSync(new URL(`../${name}`, import.meta.url), "utf8"));
    assert.equal(parsed.vars.ACCOUNT_RELAXED_LIMITS, "yes", name);
  }
  // Staging keeps the legacy roster name, which is what the alias is for.
  assert.ok(config("wrangler.account.staging.jsonc").vars.ACCOUNT_STAGING_TESTER_EMAILS);

  // ADR 0009 section 7: seven days where recordings are delivered for real, off where the local
  // database is a scratch one and a developer's own audio would disappear from under them.
  assert.equal(config("wrangler.account.local.jsonc").vars.ACCOUNT_AUDIO_RETENTION_DAYS, "0");
  assert.equal(config("wrangler.account.staging.jsonc").vars.ACCOUNT_AUDIO_RETENTION_DAYS, "7");

  const production = config("wrangler.account.production.jsonc");
  const source = readFileSync(new URL("../wrangler.account.production.jsonc", import.meta.url), "utf8");
  assert.equal(production.main, "src/account-worker.mjs");
  assert.equal(production.preview_urls, false);
  assert.equal(production.observability.enabled, true);
  assert.equal(production.vars.ACCOUNT_RELAXED_LIMITS, undefined);
  assert.equal(production.vars.ACCOUNT_STAGING_TESTER_EMAILS, undefined);
  assert.equal(production.vars.ACCOUNT_STAGING_FIXTURE, undefined);
  assert.equal(production.services, undefined);
  assert.ok(source.includes("DO NOT DEPLOY"));
  // No secret value and no staging identifier is committed.
  const staging = config("wrangler.account.staging.jsonc");
  for (const value of [/staging/i, new RegExp(staging.account_id), new RegExp(staging.d1_databases[0].database_id)]) {
    assert.ok(!value.test(JSON.stringify(production)), String(value));
  }
  for (const name of ["ACCOUNT_AUTH_SECRET", "ACCOUNT_GOOGLE_CLIENT_SECRET", "ACCOUNT_DEEPGRAM_KEY", "ACCOUNT_SPEECHMATICS_KEY"]) {
    assert.equal(production.vars[name], undefined, name);
  }
  // Every id and value the owner must supply is marked; the bindings and resource names are
  // the ones ADR 0010 fixes.
  assert.match(production.account_id, /PLACEHOLDER/);
  assert.match(production.d1_databases[0].database_id, /PLACEHOLDER/);
  assert.match(production.vars.ACCOUNT_PUBLIC_ORIGIN, /PLACEHOLDER/);
  assert.equal(production.vars.ACCOUNT_AUDIO_RETENTION_DAYS, "7");
  assert.deepEqual(production.triggers.crons, ["* * * * *"]);
  assert.deepEqual(staging.triggers.crons, ["* * * * *"]);
  assert.equal(production.d1_databases[0].binding, "ACCOUNT_DB");
  assert.equal(production.d1_databases[0].database_name, "imbacontext-account");
  assert.deepEqual(production.r2_buckets, [{ binding: "ACCOUNT_AUDIO", bucket_name: "imbacontext-account-audio" }]);
});

test("ADR 0010: the production placeholders admit nobody and allow no provider as they stand", async (t) => {
  const { env, call } = worker(t, { ...config("wrangler.account.production.jsonc").vars, ACCOUNT_PUBLIC_ORIGIN: "https://halle.test" });
  // The roster is configured, so routing is open; no real address is on it.
  assert.deepEqual(await call("GET", "/meetings"), { status: 401, body: { error: "unauthorized" } });
  // A plausible address gets the ordinary answer, no message and no stored challenge; the
  // Google path is decided on the signed, verified address at verify.
  const start = await call("POST", "/auth/email/start", { email: "owner@example.test" }, false);
  assert.equal(start.status, 200);
  assert.deepEqual(Object.keys(start.body), ["challengeId"]);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_auth_challenges").first("n"), 0);
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_users").first("n"), 0);

  const audio = new Uint8Array([0x52, 0x49, 0x46, 0x46, 0, 1, 2, 3]);
  await env.ACCOUNT_DB.prepare(
    "INSERT INTO account_meetings VALUES ('one', 'meeting', 'Fixture', '2026-11-20T00:00:00Z', '2026-11-20T00:30:00Z', 1, 0, 'fixture')",
  ).run();
  for (const spec of [
    { provider: "deepgram" },
    { provider: "speechmatics", region: "eu1" },
  ]) {
    const response = await handleRecording(
      new Request("https://halle.test/", {
        method: "PUT",
        body: JSON.stringify({
          size: audio.length,
          sha256: createHash("sha256").update(audio).digest("hex"),
          consent: true,
          mimeType: "audio/wav",
          ...spec,
        }),
      }),
      env,
      "one",
      "meeting",
      "recording",
      "",
    );
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "provider_not_allowed" });
  }
  assert.equal(await env.ACCOUNT_DB.prepare("SELECT COUNT(*) AS n FROM account_recordings").first("n"), 0);
});
