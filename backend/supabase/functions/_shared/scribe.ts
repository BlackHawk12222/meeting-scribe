// Shared helpers for the Scribe Pro Edge Functions (Deno, no npm dependencies).
// Stripe is called over its REST API with fetch; Supabase (auth + PostgREST) the same way.
// Secrets come from the function environment only and are never logged:
//   STRIPE_SECRET_KEY      Stripe secret key. 0.9.0.2 preview: TEST MODE ONLY (sk_test_/rk_test_).
//   STRIPE_WEBHOOK_SECRET  the webhook endpoint's signing secret (whsec_...).
//   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, SUPABASE_ANON_KEY  provided by Supabase.

export const STRIPE_API = "https://api.stripe.com/v1";
// Pinned so field names (current_period_end on the subscription) stay put.
export const STRIPE_VERSION = "2024-06-20";

export const LOOKUP_KEYS: Record<string, string> = {
  monthly: "scribe_pro_monthly",
  yearly: "scribe_pro_yearly",
};

/** Subscription statuses that count as Pro (past_due = Stripe is still retrying the card). */
export const PRO_STATUSES = new Set(["active", "trialing", "past_due"]);

export function env(name: string): string {
  return Deno.env.get(name) ?? "";
}

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

/** The Stripe key, refused unless it is a TEST key (this preview must never touch live mode). */
export function stripeKey(): string {
  const k = env("STRIPE_SECRET_KEY");
  if (!(k.startsWith("sk_test_") || k.startsWith("rk_test_"))) {
    throw new HttpError(500, "stripe_not_configured", "The billing server isn't set up for test mode.");
  }
  return k;
}

export class HttpError extends Error {
  constructor(public status: number, public code: string, message: string) {
    super(message);
  }
}

/** Form-encodes nested objects the way Stripe expects (a[b][0]=c). */
export function formEncode(obj: Record<string, unknown>, prefix = ""): string {
  const out: string[] = [];
  for (const [k, v] of Object.entries(obj)) {
    if (v === undefined || v === null) continue;
    const key = prefix ? `${prefix}[${k}]` : k;
    if (Array.isArray(v)) {
      v.forEach((item, i) => {
        if (item !== null && typeof item === "object") {
          out.push(formEncode(item as Record<string, unknown>, `${key}[${i}]`));
        } else {
          out.push(`${encodeURIComponent(`${key}[${i}]`)}=${encodeURIComponent(String(item))}`);
        }
      });
    } else if (typeof v === "object") {
      out.push(formEncode(v as Record<string, unknown>, key));
    } else {
      out.push(`${encodeURIComponent(key)}=${encodeURIComponent(String(v))}`);
    }
  }
  return out.filter((s) => s.length > 0).join("&");
}

// deno-lint-ignore no-explicit-any
export async function stripe(method: "GET" | "POST", path: string, params?: Record<string, unknown>): Promise<any> {
  const key = stripeKey();
  let url = STRIPE_API + path;
  const init: RequestInit = {
    method,
    headers: {
      Authorization: `Bearer ${key}`,
      "Stripe-Version": STRIPE_VERSION,
      "Content-Type": "application/x-www-form-urlencoded",
    },
  };
  if (params) {
    const body = formEncode(params);
    if (method === "GET") url += (url.includes("?") ? "&" : "?") + body;
    else init.body = body;
  }
  const res = await fetch(url, init);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    const msg = data?.error?.message ?? `Stripe answered ${res.status}`;
    console.error(`stripe ${method} ${path.split("?")[0]} -> ${res.status}: ${data?.error?.code ?? ""}`);
    throw new HttpError(502, "stripe_error", msg);
  }
  if (data && data.livemode === true) {
    // Belt and braces: a live object means a live key slipped in.
    throw new HttpError(500, "live_mode_refused", "Live mode is not allowed in this preview.");
  }
  return data;
}

// ---- Supabase ----

function serviceHeaders(): Record<string, string> {
  const k = env("SUPABASE_SERVICE_ROLE_KEY");
  const h: Record<string, string> = { apikey: k, "Content-Type": "application/json" };
  // Legacy keys are JWTs and also go in Authorization; new sb_secret_ keys go in apikey only.
  if (k.startsWith("eyJ")) h.Authorization = `Bearer ${k}`;
  return h;
}

export interface AuthUser {
  id: string;
  email: string;
}

/** The signed-in user behind the request's Bearer token (Supabase Auth checks it). */
export async function requireUser(req: Request): Promise<AuthUser> {
  const auth = req.headers.get("Authorization") ?? "";
  const token = auth.startsWith("Bearer ") ? auth.slice(7).trim() : "";
  if (!token || !token.startsWith("eyJ")) throw new HttpError(401, "not_signed_in", "Sign in to upgrade.");
  const apikey = env("SUPABASE_ANON_KEY") || env("SUPABASE_SERVICE_ROLE_KEY");
  const res = await fetch(`${env("SUPABASE_URL")}/auth/v1/user`, {
    headers: { apikey, Authorization: `Bearer ${token}` },
  });
  if (!res.ok) throw new HttpError(401, "not_signed_in", "Your sign-in expired. Sign in again.");
  const u = await res.json();
  if (!u?.id) throw new HttpError(401, "not_signed_in", "Sign in to upgrade.");
  return { id: String(u.id), email: String(u.email ?? "") };
}

export interface EntitlementRow {
  user_id: string;
  plan?: string;
  status?: string;
  pro_until?: string | null;
  stripe_customer_id?: string | null;
  stripe_subscription_id?: string | null;
}

export async function getEntitlement(userID: string): Promise<EntitlementRow | null> {
  const res = await fetch(
    `${env("SUPABASE_URL")}/rest/v1/entitlements?user_id=eq.${encodeURIComponent(userID)}&select=*`,
    { headers: serviceHeaders() },
  );
  if (!res.ok) throw new HttpError(500, "db_error", `Couldn't read the plan (${res.status}).`);
  const rows = await res.json();
  return Array.isArray(rows) && rows.length ? rows[0] : null;
}

export async function getEntitlementByCustomer(customerID: string): Promise<EntitlementRow | null> {
  const res = await fetch(
    `${env("SUPABASE_URL")}/rest/v1/entitlements?stripe_customer_id=eq.${encodeURIComponent(customerID)}&select=*`,
    { headers: serviceHeaders() },
  );
  if (!res.ok) throw new HttpError(500, "db_error", `Couldn't read the plan (${res.status}).`);
  const rows = await res.json();
  return Array.isArray(rows) && rows.length ? rows[0] : null;
}

/** Insert or update (only the given columns) the user's row. */
export async function upsertEntitlement(row: EntitlementRow): Promise<void> {
  const res = await fetch(`${env("SUPABASE_URL")}/rest/v1/entitlements?on_conflict=user_id`, {
    method: "POST",
    headers: { ...serviceHeaders(), Prefer: "resolution=merge-duplicates,return=minimal" },
    body: JSON.stringify([row]),
  });
  if (!res.ok) {
    const t = await res.text();
    console.error(`entitlements upsert -> ${res.status}: ${t.slice(0, 200)}`);
    throw new HttpError(500, "db_error", `Couldn't save the plan (${res.status}).`);
  }
}

// ---- Webhook signature (Stripe-Signature: t=...,v1=...) ----

function hex(buf: ArrayBuffer): string {
  return Array.from(new Uint8Array(buf)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

/** Stripe's scheme: HMAC-SHA256(secret, `${t}.${rawBody}`) equals one of the v1 values, and t is
 *  within `tolerance` seconds of now (stops replays). */
export async function verifyStripeSignature(
  payload: string,
  header: string | null,
  secret: string,
  tolerance = 300,
  nowSeconds = Math.floor(Date.now() / 1000),
): Promise<boolean> {
  if (!header || !secret) return false;
  let t = "";
  const v1: string[] = [];
  for (const part of header.split(",")) {
    const i = part.indexOf("=");
    if (i < 0) continue;
    const k = part.slice(0, i).trim();
    const v = part.slice(i + 1).trim();
    if (k === "t") t = v;
    if (k === "v1") v1.push(v);
  }
  const ts = Number(t);
  if (!t || !Number.isFinite(ts) || v1.length === 0) return false;
  if (Math.abs(nowSeconds - ts) > tolerance) return false;
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, [
    "sign",
  ]);
  const mac = hex(await crypto.subtle.sign("HMAC", key, enc.encode(`${t}.${payload}`)));
  return v1.some((s) => safeEqual(s, mac));
}

/** Wraps a handler: HttpError -> JSON error, anything else -> 500 (no details leaked). */
export function serve(handler: (req: Request) => Promise<Response>) {
  Deno.serve(async (req) => {
    try {
      return await handler(req);
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.code, message: e.message }, e.status);
      console.error("unexpected error", e instanceof Error ? e.message : String(e));
      return json({ error: "server_error", message: "Something went wrong on the billing server." }, 500);
    }
  });
}
