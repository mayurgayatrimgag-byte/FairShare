// Fair Share: trip-estimates Edge Function.
// Keeps the Google Maps and Gemini API keys on the server. The app sends
//   { kind: "route", from, to }                      -> driving distance (Google Maps Routes API)
//   { kind: "fares", from, to, date, cur }            -> rough train / bus / flight prices (Gemini + Google Search)
// Secrets (Supabase > Edge Functions > Secrets): GOOGLE_MAPS_KEY, GEMINI_API_KEY,
// optional GEMINI_MODEL (default below), DAILY_LIMIT (lookups per person per day, default 30) and
// GEMINI_SEARCH=on to let Gemini search Google live (needs Gemini billing/credit; off = free tier works).
// If GEMINI_API_KEY is missing or Gemini fails, the app works the prices out from the road distance instead.
import { createClient } from "npm:@supabase/supabase-js@2";

const MODEL = Deno.env.get("GEMINI_MODEL") || "gemini-3.1-flash-lite";
const LIMIT = +(Deno.env.get("DAILY_LIMIT") || 30);
const SEARCH = (Deno.env.get("GEMINI_SEARCH") || "").toLowerCase() === "on";
const ROUTE_DAYS = 30, FARE_HOURS = 12;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const out = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

const CUR: Record<string, string> = { "₹": "INR", "$": "USD", "€": "EUR", "£": "GBP", "¥": "JPY", "฿": "THB", "AED": "AED" };
const clean = (s: unknown, n = 80) => String(s ?? "").replace(/[\u0000-\u001f<>{}`]/g, " ").replace(/\s+/g, " ").trim().slice(0, n);
const num = (v: unknown) => { const x = Number(v); return Number.isFinite(x) && x >= 0 ? Math.round(x) : null; };

async function cached(key: string, maxAgeMs: number) {
  const { data } = await db.from("estimate_cache").select("body,created_at").eq("key", key).maybeSingle();
  if (data && Date.now() - Date.parse(data.created_at) < maxAgeMs) return data.body;
  return null;
}
async function remember(key: string, body: unknown) {
  await db.from("estimate_cache").upsert({ key, body, created_at: new Date().toISOString() });
  if (Math.random() < 0.05) { // light housekeeping
    await db.from("estimate_cache").delete().lt("created_at", new Date(Date.now() - ROUTE_DAYS * 864e5).toISOString());
    await db.from("estimate_usage").delete().lt("day", new Date(Date.now() - 7 * 864e5).toISOString().slice(0, 10));
  }
}

async function route(from: string, to: string) {
  const key = Deno.env.get("GOOGLE_MAPS_KEY");
  if (!key) return { error: "setup", what: "GOOGLE_MAPS_KEY" };
  const r = await fetch("https://routes.googleapis.com/directions/v2:computeRoutes", {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Goog-Api-Key": key, "X-Goog-FieldMask": "routes.distanceMeters,routes.duration" },
    body: JSON.stringify({ origin: { address: from }, destination: { address: to }, travelMode: "DRIVE" }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) return { error: "maps", detail: clean(j?.error?.message, 200) };
  const rt = j.routes?.[0];
  if (!rt?.distanceMeters) return { error: "noroute" };
  return { km: Math.round(rt.distanceMeters / 100) / 10, mins: Math.round(parseInt(rt.duration) / 60) };
}

function firstJson(text: string) {
  const a = text.indexOf("{"), b = text.lastIndexOf("}");
  if (a < 0 || b <= a) return null;
  try { return JSON.parse(text.slice(a, b + 1)); } catch { return null; }
}

async function fares(from: string, to: string, date: string, code: string) {
  const key = Deno.env.get("GEMINI_API_KEY");
  if (!key) return { error: "setup", what: "GEMINI_API_KEY" };
  const when = date ? `on ${date}` : "in the next few weeks";
  const prompt =
`${SEARCH ? "Search the web for current" : "From what you know, estimate current"} typical ONE-WAY prices per adult from "${from}" to "${to}" ${when}, in ${code}.
Give a realistic low-to-high range for each way of travelling: train (standard sleeper / second class up to AC 3-tier or equivalent),
bus (normal to AC sleeper or equivalent) and flight (economy). Also the current price of 1 litre of petrol near "${from}" in ${code}.
If a way of travelling doesn't exist on this route (no airport, no train), set it to null.
Reply with ONLY this JSON, no other text:
{"train":{"low":0,"high":0,"hours":0,"note":"which class / main trains, max 12 words"}|null,
 "bus":{"low":0,"high":0,"hours":0,"note":"max 12 words"}|null,
 "flight":{"low":0,"high":0,"hours":0,"note":"max 12 words","from_iata":"PNQ","to_iata":"GOI"}|null,
 "petrol":0}`;
  const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${MODEL}:generateContent`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify({ contents: [{ parts: [{ text: prompt }] }], ...(SEARCH ? { tools: [{ google_search: {} }] } : {}), generationConfig: { temperature: 0.2 } }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) return { error: "gemini", detail: clean(j?.error?.message, 200) };
  const cand = j.candidates?.[0];
  const text = (cand?.content?.parts || []).map((p: { text?: string }) => p.text || "").join("");
  const x = firstJson(text);
  if (!x) return { error: "parse" };
  const mode = (m: any, iata = false) => {
    if (!m || typeof m !== "object") return null;
    let low = num(m.low), high = num(m.high);
    if (low == null && high == null) return null;
    low = low ?? high; high = high ?? low;
    if (low! > high!) [low, high] = [high, low];
    const o: Record<string, unknown> = { low, high, hours: m.hours != null ? Math.round(Number(m.hours) * 10) / 10 || null : null, note: clean(m.note, 90) };
    if (iata) { o.from_iata = /^[A-Z]{3}$/.test(m.from_iata) ? m.from_iata : null; o.to_iata = /^[A-Z]{3}$/.test(m.to_iata) ? m.to_iata : null; }
    return o;
  };
  const gm = cand?.groundingMetadata || {};
  const sources = (gm.groundingChunks || []).map((c: any) => c.web).filter((w: any) => w?.uri)
    .slice(0, 5).map((w: any) => ({ t: clean(w.title, 60), u: String(w.uri) }));
  return {
    train: mode(x.train), bus: mode(x.bus), flight: mode(x.flight, true),
    petrol: num(x.petrol), cur: code, sources, grounded: SEARCH,
    // Google requires apps to show its Search Suggestions next to grounded answers.
    suggest: gm.searchEntryPoint?.renderedContent || "",
    at: new Date().toISOString(),
  };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return out({ error: "method" }, 405);

  // Only people signed in to Fair Share (anonymous sign-in counts) may use it.
  const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = jwt ? await db.auth.getUser(jwt) : { data: null };
  const user = u?.user;
  if (!user) return out({ error: "auth" }, 401);

  const b = await req.json().catch(() => ({}));
  const from = clean(b.from), to = clean(b.to);
  if (from.length < 2 || to.length < 2) return out({ error: "input" }, 400);
  const date = /^\d{4}-\d{2}-\d{2}$/.test(b.date) ? b.date : "";
  const code = CUR[b.cur] || "INR";
  const kind = b.kind === "route" ? "route" : "fares";
  const ckey = [kind, from.toLowerCase(), to.toLowerCase(), kind === "fares" ? date + "|" + code : ""].join("|");

  const hit = await cached(ckey, kind === "route" ? ROUTE_DAYS * 864e5 : FARE_HOURS * 36e5);
  if (hit) return out({ ...hit, cached: true });

  const { data: ok, error } = await db.rpc("estimate_take", { p_user: user.id, p_limit: LIMIT });
  if (error) return out({ error: "setup", what: "estimates.sql" }, 500);
  if (!ok) return out({ error: "limit", limit: LIMIT }, 429);

  try {
    const res = kind === "route" ? await route(from, to) : await fares(from, to, date, code);
    if ("error" in res) return out(res, res.error === "setup" ? 500 : 502);
    await remember(ckey, res);
    return out(res);
  } catch (e) {
    return out({ error: "server", detail: clean((e as Error).message, 200) }, 500);
  }
});
