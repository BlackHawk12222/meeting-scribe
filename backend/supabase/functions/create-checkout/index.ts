// create-checkout: the app's "Upgrade" button.
//   POST /functions/v1/create-checkout   Authorization: Bearer <the user's Supabase access token>
//   body {"plan": "monthly" | "yearly"}
//   -> {"url": "https://checkout.stripe.com/...", "id": "cs_test_..."}
// The price is looked up by its lookup_key on the server (the app never sends a price id).
// The Checkout Session carries client_reference_id = the Supabase user id, and the subscription
// carries metadata.supabase_user_id, so stripe-webhook knows whose plan to change.

import {
  getEntitlement,
  HttpError,
  json,
  LOOKUP_KEYS,
  PRO_STATUSES,
  requireUser,
  serve,
  stripe,
  upsertEntitlement,
} from "../_shared/scribe.ts";

const SUCCESS_URL = "scribe://checkout?status=success&session_id={CHECKOUT_SESSION_ID}";
const CANCEL_URL = "scribe://checkout?status=cancel";

serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const user = await requireUser(req);
  const body = await req.json().catch(() => ({}));
  const plan = String(body?.plan ?? "monthly");
  const lookup = LOOKUP_KEYS[plan];
  if (!lookup) throw new HttpError(400, "bad_plan", "Pick monthly or yearly.");

  const prices = await stripe("GET", "/prices", { "lookup_keys": [lookup], active: "true", limit: 1 });
  const price = prices?.data?.[0];
  if (!price?.id) throw new HttpError(500, "price_missing", "That plan isn't available right now.");

  const row = await getEntitlement(user.id);
  if (row?.plan === "pro" && PRO_STATUSES.has(row.status ?? "")) {
    throw new HttpError(409, "already_pro", "You already have Pro. Use Manage subscription to change it.");
  }

  let customer = row?.stripe_customer_id ?? "";
  if (!customer) {
    const c = await stripe("POST", "/customers", {
      email: user.email || undefined,
      metadata: { supabase_user_id: user.id },
    });
    customer = c.id;
    // Only these columns: an existing row keeps its plan; a new row starts as free / none.
    await upsertEntitlement({ user_id: user.id, stripe_customer_id: customer });
  }

  const session = await stripe("POST", "/checkout/sessions", {
    mode: "subscription",
    customer,
    client_reference_id: user.id,
    line_items: [{ price: price.id, quantity: 1 }],
    subscription_data: { metadata: { supabase_user_id: user.id, plan } },
    metadata: { supabase_user_id: user.id, plan },
    allow_promotion_codes: "true",
    success_url: SUCCESS_URL,
    cancel_url: CANCEL_URL,
  });
  return json({ url: session.url, id: session.id });
});
