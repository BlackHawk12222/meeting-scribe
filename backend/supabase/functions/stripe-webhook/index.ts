// stripe-webhook: Stripe -> who has Pro.
//   POST /functions/v1/stripe-webhook   (deployed with verify_jwt = false: Stripe sends no JWT;
//   the Stripe-Signature header is checked against STRIPE_WEBHOOK_SECRET instead)
// Events: checkout.session.completed, customer.subscription.created / .updated / .deleted.
// Every event re-reads the customer's subscriptions from Stripe and writes the CURRENT state, so
// events arriving late or out of order can't leave a stale plan. Live-mode events are refused.

import {
  env,
  getEntitlementByCustomer,
  json,
  PRO_STATUSES,
  serve,
  stripe,
  upsertEntitlement,
  verifyStripeSignature,
} from "../_shared/scribe.ts";

const HANDLED = new Set([
  "checkout.session.completed",
  "customer.subscription.created",
  "customer.subscription.updated",
  "customer.subscription.deleted",
]);

// deno-lint-ignore no-explicit-any
function periodEnd(sub: any): number | null {
  const v = sub?.current_period_end ?? sub?.items?.data?.[0]?.current_period_end;
  return typeof v === "number" ? v : null;
}

const iso = (s: number | null) => (s ? new Date(s * 1000).toISOString() : null);

/** The customer's best subscription right now: a Pro one (latest period end) or the newest. */
// deno-lint-ignore no-explicit-any
async function currentSubscription(customer: string): Promise<any | null> {
  const list = await stripe("GET", "/subscriptions", { customer, status: "all", limit: 20 });
  // deno-lint-ignore no-explicit-any
  const subs: any[] = list?.data ?? [];
  const pro = subs.filter((s) => PRO_STATUSES.has(s.status)).sort((a, b) => (periodEnd(b) ?? 0) - (periodEnd(a) ?? 0));
  if (pro.length) return pro[0];
  return subs.sort((a, b) => (b.created ?? 0) - (a.created ?? 0))[0] ?? null;
}

async function sync(customer: string, userHint: string | null): Promise<Record<string, unknown>> {
  let userID = userHint;
  if (!userID) userID = (await getEntitlementByCustomer(customer))?.user_id ?? null;
  const sub = await currentSubscription(customer);
  if (!userID) userID = sub?.metadata?.supabase_user_id ?? null;
  if (!userID) {
    const c = await stripe("GET", `/customers/${encodeURIComponent(customer)}`);
    userID = c?.metadata?.supabase_user_id ?? null;
  }
  if (!userID) return { skipped: "no_user_for_customer" };

  const status: string = sub?.status ?? "none";
  const isPro = PRO_STATUSES.has(status);
  const until = isPro ? iso(periodEnd(sub)) : iso(sub?.ended_at ?? sub?.canceled_at ?? null) ?? new Date().toISOString();
  await upsertEntitlement({
    user_id: userID,
    plan: isPro ? "pro" : "free",
    status,
    pro_until: until,
    stripe_customer_id: customer,
    stripe_subscription_id: sub?.id ?? null,
  });
  return { user: "set", plan: isPro ? "pro" : "free", status };
}

serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const raw = await req.text();
  const ok = await verifyStripeSignature(raw, req.headers.get("Stripe-Signature"), env("STRIPE_WEBHOOK_SECRET"));
  if (!ok) return json({ error: "bad_signature" }, 400);

  const event = JSON.parse(raw);
  if (event?.livemode === true) return json({ error: "live_mode_refused" }, 400);
  const type = String(event?.type ?? "");
  if (!HANDLED.has(type)) return json({ received: true, ignored: type });

  const obj = event?.data?.object ?? {};
  let customer = "";
  let userHint: string | null = null;
  if (type === "checkout.session.completed") {
    if (obj.mode !== "subscription") return json({ received: true, ignored: "not_a_subscription" });
    customer = String(obj.customer ?? "");
    userHint = obj.client_reference_id ?? obj.metadata?.supabase_user_id ?? null;
  } else {
    customer = String(obj.customer ?? "");
    userHint = obj.metadata?.supabase_user_id ?? null;
  }
  if (!customer.startsWith("cus_")) return json({ received: true, ignored: "no_customer" });
  const result = await sync(customer, userHint);
  console.log(`webhook ${type} ${event.id}: ${JSON.stringify(result)}`);
  return json({ received: true, ...result });
});
