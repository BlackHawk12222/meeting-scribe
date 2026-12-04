// deno test backend/supabase/functions/_shared/scribe_test.ts
// Offline checks of the webhook signature scheme and Stripe form encoding (no network, no keys).

import { formEncode, verifyStripeSignature } from "./scribe.ts";

const secret = "whsec_unit_test_only_not_a_real_secret";

async function sign(payload: string, t: number, key = secret): Promise<string> {
  const enc = new TextEncoder();
  const k = await crypto.subtle.importKey("raw", enc.encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", k, enc.encode(`${t}.${payload}`)));
  return Array.from(mac).map((b) => b.toString(16).padStart(2, "0")).join("");
}

function assert(ok: boolean, msg: string) {
  if (!ok) throw new Error(msg);
}

Deno.test("good signature passes", async () => {
  const body = JSON.stringify({ id: "evt_test", type: "customer.subscription.updated" });
  const t = 1_800_000_000;
  const h = `t=${t},v1=${await sign(body, t)}`;
  assert(await verifyStripeSignature(body, h, secret, 300, t + 10), "should pass");
});

Deno.test("tampered body, wrong secret, old timestamp, missing header all fail", async () => {
  const body = JSON.stringify({ id: "evt_test", type: "customer.subscription.updated" });
  const t = 1_800_000_000;
  const good = await sign(body, t);
  assert(!(await verifyStripeSignature(body + " ", `t=${t},v1=${good}`, secret, 300, t)), "tampered body");
  assert(!(await verifyStripeSignature(body, `t=${t},v1=${await sign(body, t, "whsec_other")}`, secret, 300, t)), "wrong secret");
  assert(!(await verifyStripeSignature(body, `t=${t},v1=${good}`, secret, 300, t + 301)), "too old");
  assert(!(await verifyStripeSignature(body, null, secret, 300, t)), "no header");
  assert(!(await verifyStripeSignature(body, `t=${t},v1=${good}`, "", 300, t)), "no secret");
  assert(!(await verifyStripeSignature(body, `v1=${good}`, secret, 300, t)), "no timestamp");
  // Several v1 values (secret rotation): one match is enough.
  assert(await verifyStripeSignature(body, `t=${t},v1=deadbeef,v1=${good}`, secret, 300, t), "rotation");
});

Deno.test("form encoding matches Stripe's nested style", () => {
  const s = formEncode({
    mode: "subscription",
    line_items: [{ price: "price_x", quantity: 1 }],
    subscription_data: { metadata: { supabase_user_id: "u1" } },
    lookup_keys: ["scribe_pro_monthly"],
    skip: undefined,
  });
  const want = [
    "mode=subscription",
    "line_items%5B0%5D%5Bprice%5D=price_x",
    "line_items%5B0%5D%5Bquantity%5D=1",
    "subscription_data%5Bmetadata%5D%5Bsupabase_user_id%5D=u1",
    "lookup_keys%5B0%5D=scribe_pro_monthly",
  ].join("&");
  assert(s === want, `got ${s}`);
});
