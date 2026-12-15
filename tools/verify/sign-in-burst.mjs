// Many people signing in to Grafana at once, through its OAuth sign-in with
// a stand-in of the core's OIDC provider (load test of 2026-12-09, finding
// 20). The stand-in serves discovery, authorize (a code for the person the
// client names in `login_hint`, no screen), token (an RS256 id token),
// userinfo (the person's claims, `grafana_role` Viewer) and JWKS; the client
// makes each sign-in as a browser would: Grafana's /login/generic_oauth, the
// provider's authorize, Grafana's callback with its cookies, then
// /api/user. Node 22 or later, no dependencies; invented names, throwaway
// keys. Prints counts and times, never a token.
//
//   node sign-in-burst.mjs ISSUER_PORT GRAFANA_BASE WAVES...
//
// ISSUER_PORT: where the stand-in listens. GRAFANA_BASE: Grafana's origin as
// this process reaches it, the gate's (http://gate:3000) or Grafana's own
// (http://grafana:3000). Each WAVE is `PEOPLE:TIMES:PREFIX`: PEOPLE people
// named PREFIX-1… each signing in TIMES times at the same moment, all of the
// wave together. One person's first sign-ins at the same moment (TIMES above
// 1) race in Grafana itself (the first creates the user and adds it to the
// organization; one at the same moment fails "user is already added to
// organization" or "user not found"); the gate sends such a browser through
// the sign-in once more (config/gate/grafana.yml). Exits non-zero when a
// sign-in of a wave with TIMES 1 fails, and with STRICT=1 when any fails.
// SHOW_WHO=1 names the (invented) person of each failure.
// People named `norole…` have no Grafana role: their sign-in must end
// refused, on Grafana's sign-in page, after the gate's two more trips.
import { createServer } from "node:http";
import { generateKeyPairSync, randomBytes, sign } from "node:crypto";

const [port, grafana, ...waves] = process.argv.slice(2);
// STRICT=1: a failure of any wave fails, one person's sign-ins at once too.
const strict = process.env.STRICT === "1";
const issuer = `http://issuer:${port}/api`;
const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: "jwk" }), kid: "k1", use: "sig", alg: "RS256" };
const codes = new Map();
const b64 = (b) => Buffer.from(b).toString("base64url");
function jwt(claims) {
  const head = b64(JSON.stringify({ alg: "RS256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify(claims));
  return `${head}.${body}.${b64(sign("sha256", Buffer.from(`${head}.${body}`), privateKey))}`;
}
const person = (who, aud, nonce) => ({
  iss: issuer, sub: `person-${who}`, aud, email: `${who}@example.test`, name: who,
  email_verified: true, grafana_role: who.startsWith("norole") ? [] : ["Viewer"], iat: Math.floor(Date.now() / 1000),
  exp: Math.floor(Date.now() / 1000) + 3600, ...(nonce ? { nonce } : {}),
});
const json = (res, body, status = 200) => {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
};

const server = createServer(async (req, res) => {
  const url = new URL(req.url, "http://issuer");
  const p = url.pathname;
  if (p === "/api/.well-known/openid-configuration") {
    return json(res, { issuer, authorization_endpoint: `${issuer}/oauth/authorize`,
      token_endpoint: `${issuer}/oauth/token`, userinfo_endpoint: `${issuer}/oauth/userinfo`,
      jwks_uri: `${issuer}/oauth/jwks` });
  }
  if (p === "/api/oauth/jwks") return json(res, { keys: [jwk] });
  if (p === "/api/oauth/authorize") {
    const q = url.searchParams;
    const code = randomBytes(16).toString("hex");
    codes.set(code, { who: q.get("login_hint"), aud: q.get("client_id"), nonce: q.get("nonce") });
    const back = new URL(q.get("redirect_uri"));
    back.searchParams.set("code", code);
    back.searchParams.set("state", q.get("state") ?? "");
    res.writeHead(302, { location: back.href });
    return res.end();
  }
  if (p === "/api/oauth/token" && req.method === "POST") {
    let raw = "";
    for await (const c of req) raw += c;
    const grant = codes.get(new URLSearchParams(raw).get("code"));
    if (!grant) return json(res, { error: "invalid_grant" }, 400);
    const access = randomBytes(16).toString("hex");
    codes.set(`access:${access}`, grant);
    return json(res, { access_token: access, token_type: "Bearer", expires_in: 3600,
      id_token: jwt(person(grant.who, grant.aud, grant.nonce)), scope: "openid email profile" });
  }
  if (p === "/api/oauth/userinfo") {
    const grant = codes.get(`access:${(req.headers.authorization ?? "").replace(/^Bearer /, "")}`);
    if (!grant) return json(res, { error: "invalid_token" }, 401);
    const { iss, aud, iat, exp, nonce, ...claims } = person(grant.who, grant.aud);
    return json(res, claims);
  }
  res.writeHead(404);
  res.end();
});

// A browser's cookie jar, enough for Grafana's cookies (name=value only).
function remember(jar, res) {
  for (const line of res.headers.getSetCookie()) {
    const [pair] = line.split(";");
    const at = pair.indexOf("=");
    const value = pair.slice(at + 1);
    if (value === "" || /max-age=0|expires=thu, 01 jan 1970/i.test(line)) jar.delete(pair.slice(0, at));
    else jar.set(pair.slice(0, at), value);
  }
}
const cookie = (jar) => [...jar].map(([k, v]) => `${k}=${v}`).join("; ");
async function get(jar, url) {
  const res = await fetch(url, { redirect: "manual", headers: { cookie: cookie(jar) }, signal: AbortSignal.timeout(90000) });
  remember(jar, res);
  await res.arrayBuffer();
  return res;
}

// One sign-in of `who`, followed as a browser would from Grafana's
// /login/generic_oauth: the provider's authorize (answered here), Grafana's
// callback and whatever it or the gate (config/gate/grafana.yml: a redirect,
// or a page whose Refresh header moves on after a pause) sends the browser
// to next under /grafana/login, until it leaves the sign-in (the page it
// lands on, as a browser, may send it back to Grafana's sign-in); then
// /api/user. Its time runs from the first callback to /api/user's answer;
// `trips` counts the trips through authorize (2: the gate sent it again).
const authorizePath = new URL(`${issuer}/oauth/authorize`).pathname;
async function signIn(who) {
  const jar = new Map();
  let trips = 0;
  let t0 = 0;
  let next = "/grafana/login/generic_oauth";
  try {
    for (let hop = 0; hop < 30; hop++) {
      const at = new URL(next, "http://grafana");
      if (at.pathname === authorizePath) {
        trips++;
        at.searchParams.set("login_hint", who);
        const local = `http://127.0.0.1:${port}${at.pathname}${at.search}`;
        next = (await fetch(local, { redirect: "manual" })).headers.get("location");
        if (!t0) t0 = performance.now();
        continue;
      }
      const landing = !at.pathname.startsWith("/grafana/login");
      const res = await get(jar, `${grafana}${at.pathname}${at.search}`);
      // Out of the sign-in: done, unless the page sends the browser back to
      // it (Grafana did not take the session: its auto_login signs in again).
      if (landing && !/\/grafana\/login/.test(res.headers.get("location") ?? "")) break;
      // The gate's pause before another trip: `Refresh: N; url=…`.
      const refresh = /^(\d+);\s*url=(.+)$/i.exec(res.headers.get("refresh") ?? "");
      if (res.status === 200 && refresh) {
        await new Promise((ok) => setTimeout(ok, Number(refresh[1]) * 1000));
        next = refresh[2];
        continue;
      }
      const location = res.headers.get("location");
      if (res.status < 300 || res.status >= 400 || !location) break;
      next = location;
    }
    const user = await get(jar, `${grafana}/grafana/api/user`);
    const ms = performance.now() - (t0 || performance.now());
    const where = new URL(next, "http://grafana").pathname;
    // A person named norole… has no Grafana role, which Grafana refuses:
    // through the gate, three trips and Grafana's error page.
    const refused = user.status === 401 && where === "/grafana/login";
    const ok = who.startsWith("norole") ? refused && (trips === 3 || !strict) : user.status === 200;
    return { ms, ok, trips, why: ok ? "" : `${process.env.SHOW_WHO ? who + " " : ""}ended at ${where} after ${trips} trip(s), api/user ${user.status}` };
  } catch (e) {
    return { ms: 0, ok: false, trips, why: `error ${e.message}` };
  }
}

const pct = (xs, q) => xs.length ? xs[Math.min(xs.length - 1, Math.floor(q * xs.length))] : 0;
let failed = 0;
await new Promise((ok) => server.listen(Number(port), "0.0.0.0", ok));
for (const wave of waves) {
  const [people, times, prefix] = wave.split(":");
  const runs = [];
  for (let i = 1; i <= Number(people); i++) {
    for (let t = 0; t < Number(times); t++) runs.push(signIn(`${prefix}-${i}`));
  }
  const t0 = performance.now();
  const got = await Promise.all(runs);
  const wall = (performance.now() - t0) / 1000;
  const ms = got.filter((g) => g.ok).map((g) => g.ms).sort((a, b) => a - b);
  const bad = got.filter((g) => !g.ok);
  if (strict || Number(times) === 1) failed += bad.length;
  const tally = {};
  for (const g of got) tally[g.trips] = (tally[g.trips] ?? 0) + 1;
  const trips = Object.entries(tally).map(([n, k]) => `${k}×${n}`).join(" ");
  const why = {};
  for (const b of bad) why[b.why] = (why[b.why] ?? 0) + 1;
  const note = strict || Number(times) === 1 ? "" : " (same person at once: shown, not failed on)";
  console.log(`wave ${wave}: ${got.length} sign-ins in ${wall.toFixed(1)} s, ${bad.length} failed${note}; trips through authorize ${trips}; ` +
    `callback+api/user p50 ${Math.round(pct(ms, 0.5))} ms, p95 ${Math.round(pct(ms, 0.95))} ms, ` +
    `max ${Math.round(ms[ms.length - 1] ?? 0)} ms`);
  for (const [k, n] of Object.entries(why)) console.log(`       ${n} × ${k}`);
}
server.close();
process.exit(failed ? 1 : 0);
