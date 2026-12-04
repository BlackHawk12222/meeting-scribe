// customer-portal: the app's "Manage subscription" button.
//   POST /functions/v1/customer-portal   Authorization: Bearer <the user's Supabase access token>
//   -> {"url": "https://billing.stripe.com/p/session/..."}
// Uses the portal configuration tagged metadata.app = "scribe" (cancel, switch monthly/yearly,
// update card, invoices); falls back to the account's default configuration.

import { getEntitlement, HttpError, json, requireUser, serve, stripe } from "../_shared/scribe.ts";

const RETURN_URL = "scribe://checkout?status=portal";

serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const user = await requireUser(req);
  const row = await getEntitlement(user.id);
  const customer = row?.stripe_customer_id;
  if (!customer) throw new HttpError(404, "no_subscription", "There's no subscription on this account yet.");

  const configs = await stripe("GET", "/billing_portal/configurations", { active: "true", limit: 20 });
  // deno-lint-ignore no-explicit-any
  const mine = (configs?.data ?? []).find((c: any) => c?.metadata?.app === "scribe");

  const session = await stripe("POST", "/billing_portal/sessions", {
    customer,
    return_url: RETURN_URL,
    configuration: mine?.id,
  });
  return json({ url: session.url });
});
