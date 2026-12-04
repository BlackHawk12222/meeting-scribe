-- Scribe Pro (0.9.0.2 preview): who has Pro, written ONLY by the stripe-webhook Edge Function
-- (service role). The app reads its own row with the signed-in user's token.
-- Row-level security: a signed-in user can SELECT their own row and nothing else; no client can
-- insert, update or delete (no policies for those + no grants), so a user can't give themselves Pro.

create table if not exists public.entitlements (
    user_id                uuid        primary key references auth.users (id) on delete cascade,
    plan                   text        not null default 'free' check (plan in ('free', 'pro')),
    -- Stripe's subscription status (active, trialing, past_due, canceled, unpaid, incomplete, ...),
    -- or 'none' before the first checkout.
    status                 text        not null default 'none' check (length(status) <= 32),
    -- Pro is paid up to here (the current period end); for a canceled plan, when it ended.
    pro_until              timestamptz,
    stripe_customer_id     text        unique check (stripe_customer_id is null or stripe_customer_id like 'cus_%'),
    stripe_subscription_id text        check (stripe_subscription_id is null or stripe_subscription_id like 'sub_%'),
    updated_at             timestamptz not null default now()
);

alter table public.entitlements enable row level security;
alter table public.entitlements force row level security;

drop policy if exists "own entitlement: select" on public.entitlements;
create policy "own entitlement: select" on public.entitlements for select to authenticated
    using ((select auth.uid()) = user_id);

-- Clients: read only (and RLS narrows that to their own row). Signed-out requests: nothing.
revoke all on public.entitlements from anon, authenticated;
grant select on public.entitlements to authenticated;
-- The webhook / checkout functions use the service role (bypasses RLS).
grant select, insert, update, delete on public.entitlements to service_role;

-- The server sets updated_at.
drop trigger if exists entitlements_touch on public.entitlements;
create trigger entitlements_touch
    before insert or update on public.entitlements
    for each row execute function public.scribe_touch_updated_at();
