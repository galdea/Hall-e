import assert from "node:assert/strict";

const base = new URL(process.argv[2] || "http://127.0.0.1:8794");
assert(["localhost", "127.0.0.1", "[::1]"].includes(base.hostname) ||
  base.origin === "https://hall-e-info.hall-e-production.workers.dev", "Unexpected site to check");
const html = new Map();
const expectedFiles = new Set(["/", "/privacidad/", "/estilo.css", "/imba-context-mark.png", "/imba-context.webp"]);
for (const path of expectedFiles) {
  const res = await fetch(new URL(path, base), { redirect: "error" });
  assert.equal(res.status, 200, path);
  const type = res.headers.get("content-type") || "";
  if (path.endsWith("/")) {
    assert.match(type, /text\/html/);
    assert.match(res.headers.get("content-security-policy") || "", /frame-ancestors 'none'/);
    const body = await res.text();
    assert.match(body, /<html lang="es">/);
    assert.match(body, /<h1[ >]/);
    assert.doesNotMatch(body, /Halle-e|<script\b|<form\b/i);
    html.set(path, body);
  } else {
    const expectedType = path.endsWith(".css") ? "text/css" : path.endsWith(".png") ? "image/png" : "image/webp";
    assert.ok(type.startsWith(expectedType), path);
    assert.ok((await res.arrayBuffer()).byteLength > 0, path);
  }
}

for (const [page, body] of html) {
  for (const [, target] of body.matchAll(/(?:href|src)="([^"]+)"/g)) {
    const url = new URL(target, new URL(page, base));
    if (url.protocol === "mailto:") {
      assert.equal(url.pathname, "gabriel.aldea@gmail.com");
    } else if (url.origin === base.origin) {
      assert.ok(expectedFiles.has(url.pathname), target);
      if (url.hash) assert.ok(html.get(url.pathname)?.includes('id="' + url.hash.slice(1) + '"'), target);
    } else {
      assert.equal(url.protocol, "https:");
      assert.ok(["myaccount.google.com", "developers.google.com"].includes(url.hostname), target);
    }
  }
}
assert.match(html.get("/"), /<meta name="google-site-verification" content="[A-Za-z0-9_-]+" \/>/);
for (const body of html.values()) {
  assert.match(body, /Imba Context/);
  assert.doesNotMatch(body, /Imba-Context|Hall-e/);
}
assert.match(html.get("/"), /href="\/privacidad\/"/);
assert.match(html.get("/privacidad/"), /id="eliminacion"/);
for (const path of ["/account/v1/auth/session", "/wrangler.jsonc", "/_headers", "/inexistente"]) {
  assert.equal((await fetch(new URL(path, base))).status, 404, path);
}
console.log("Portada, privacidad, recursos, enlaces, cabeceras y rutas privadas verificados.");
