-- Only the item kinds the app really syncs (SyncKind in Sources/Scribe/Account/SyncPayload.swift).
-- Before this, `kind` was any short lowercase word, so one signed-up account could store an unlimited
-- number of rows (up to 8 MB each). With the primary key (user_id, kind) this caps it at seven.
-- NOT VALID: rows already there are left alone; every new insert or update is checked.
-- A new SyncKind needs a new migration that adds it here BEFORE the app that uses it ships.

alter table public.sync_items drop constraint if exists sync_items_known_kind;
alter table public.sync_items add constraint sync_items_known_kind
    check (kind in ('dictionary', 'vocabulary', 'learned_fixes', 'styles', 'settings', 'people', 'voiceprints'))
    not valid;
