-- One active Main POS per outlet, with takeover + handover. Idempotent: safe to run more than once.
--
-- Audit (before this migration)
--   bpos.pos_devices already has: id, outlet_id, device_code (unique per outlet), device_name, device_type,
--     is_primary, is_active, last_seen_at, last_sync_at, app_version, platform, registered_at, updated_at
--     (supabase_devices_and_config.sql). Several devices could be active and nothing asked before a second
--     one signed in.
--   No table holds the working state that only lives on the till (open orders, KOTs, bills not yet
--     uploaded, captain pairings, counters).
--
-- Adds
--   pos_devices.device_model / os_version / last_user_name / last_login_at   what was logged in, by whom
--   pos_devices.replaced_by / replaced_at                                   who took this POS over, and when
--   bpos.pos_handover                       one row per outlet: the active POS's latest working-state snapshot
--   bpos.claim_pos_device(...)              sign in as THE POS. Another active primary -> returns 'conflict'
--                                           (nothing changes); p_force = true -> that device is retired.
--   bpos.save_pos_handover(...)             the active primary uploads its snapshot (changed state only)
--   bpos.get_pos_handover(...)              the active primary downloads it, right after taking over
--
-- RLS: pos_handover has RLS on and NO policies, so no direct access; everything goes through the
-- security-definer functions above, which check outlet access and that the caller is the active primary.
-- Depends on bpos.has_outlet_access (supabase_orders_bills_payments_rls.sql) and supabase_devices_and_config.sql.

begin;

alter table bpos.pos_devices add column if not exists device_model   text;
alter table bpos.pos_devices add column if not exists os_version     text;
alter table bpos.pos_devices add column if not exists last_user_name text;
alter table bpos.pos_devices add column if not exists last_login_at  timestamptz;
alter table bpos.pos_devices add column if not exists replaced_by    uuid;
alter table bpos.pos_devices add column if not exists replaced_at    timestamptz;

create table if not exists bpos.pos_handover (
  outlet_id        uuid primary key references bpos.outlets(id) on delete cascade,
  source_device_id uuid references bpos.pos_devices(id) on delete set null,
  version          bigint not null default 1,
  snapshot         jsonb  not null,
  updated_at       timestamptz not null default now(),
  constraint pos_handover_snapshot_object check (jsonb_typeof(snapshot) = 'object')
);

alter table bpos.pos_handover enable row level security;
revoke all on bpos.pos_handover from anon, authenticated;

-- ---------- sign in as the POS ----------
create or replace function bpos.claim_pos_device(
  p_outlet_code text,
  p_device_code text,
  p_device_name text,
  p_app_version text    default null,
  p_platform    text    default null,
  p_model       text    default null,
  p_os_version  text    default null,
  p_user_name   text    default null,
  p_force       boolean default false
) returns jsonb
language plpgsql security definer set search_path = bpos, public
as $$
declare
  v_outlet uuid;
  v_me     bpos.pos_devices%rowtype;
  v_other  bpos.pos_devices%rowtype;
  v_took   boolean := false;
  v_code   text := btrim(coalesce(p_device_code, ''));
  v_name   text := left(btrim(coalesce(p_device_name, '')), 80);
begin
  select id into v_outlet from bpos.outlets where code = p_outlet_code;
  if v_outlet is null or not bpos.has_outlet_access(v_outlet) then
    raise exception 'No access to this outlet' using errcode = 'P0001';
  end if;
  if v_code = '' or char_length(v_code) > 64 then
    raise exception 'Invalid device id' using errcode = 'P0001';
  end if;
  if v_name = '' then v_name := 'Main POS'; end if;

  -- Serialise two devices claiming at the same moment.
  perform 1 from bpos.outlets where id = v_outlet for update;

  select * into v_other from bpos.pos_devices
   where outlet_id = v_outlet and is_active and is_primary and device_code <> v_code
   order by last_seen_at desc nulls last limit 1;

  if found and not p_force then
    return jsonb_build_object('status', 'conflict', 'current', jsonb_build_object(
      'name', v_other.device_name, 'platform', v_other.platform, 'model', v_other.device_model,
      'os_version', v_other.os_version, 'app_version', v_other.app_version,
      'user', v_other.last_user_name, 'last_seen_at', v_other.last_seen_at,
      'last_login_at', v_other.last_login_at));
  end if;
  v_took := found;

  select * into v_me from bpos.pos_devices where outlet_id = v_outlet and device_code = v_code;
  if not found then
    insert into bpos.pos_devices (outlet_id, device_code, device_name, device_type, is_primary, is_active,
                                  last_seen_at, app_version, platform, device_model, os_version,
                                  last_user_name, last_login_at)
    values (v_outlet, v_code, v_name, 'main_pos', true, true, now(), p_app_version, p_platform, p_model,
            p_os_version, p_user_name, now())
    returning * into v_me;
  else
    update bpos.pos_devices
       set device_name = v_name, is_primary = true, is_active = true, replaced_by = null, replaced_at = null,
           last_seen_at = now(), app_version = coalesce(p_app_version, app_version),
           platform = coalesce(p_platform, platform), device_model = coalesce(p_model, device_model),
           os_version = coalesce(p_os_version, os_version), last_user_name = coalesce(p_user_name, last_user_name),
           last_login_at = now(), updated_at = now()
     where id = v_me.id
    returning * into v_me;
  end if;

  -- Exactly one primary; whoever held it is retired and learns so on its next heartbeat.
  update bpos.pos_devices
     set is_primary = false, is_active = false, replaced_by = v_me.id, replaced_at = now(), updated_at = now()
   where outlet_id = v_outlet and id <> v_me.id and is_primary;

  return jsonb_build_object('status', 'ok', 'id', v_me.id, 'took_over', v_took,
    'has_handover', exists (select 1 from bpos.pos_handover where outlet_id = v_outlet));
end $$;

-- ---------- handover snapshot ----------
create or replace function bpos.save_pos_handover(p_outlet_code text, p_device_code text, p_snapshot jsonb)
returns bigint
language plpgsql security definer set search_path = bpos, public
as $$
declare v_outlet uuid; v_dev uuid; v_ver bigint;
begin
  select id into v_outlet from bpos.outlets where code = p_outlet_code;
  if v_outlet is null or not bpos.has_outlet_access(v_outlet) then
    raise exception 'No access to this outlet' using errcode = 'P0001';
  end if;
  select id into v_dev from bpos.pos_devices
   where outlet_id = v_outlet and device_code = p_device_code and is_active and is_primary;
  if v_dev is null then
    raise exception 'This device is not the active POS' using errcode = 'P0001';
  end if;
  insert into bpos.pos_handover (outlet_id, source_device_id, version, snapshot, updated_at)
  values (v_outlet, v_dev, 1, p_snapshot, now())
  on conflict (outlet_id) do update
    set source_device_id = excluded.source_device_id, snapshot = excluded.snapshot,
        version = bpos.pos_handover.version + 1, updated_at = now()
  returning version into v_ver;
  return v_ver;
end $$;

create or replace function bpos.get_pos_handover(p_outlet_code text, p_device_code text)
returns jsonb
language plpgsql security definer set search_path = bpos, public
as $$
declare v_outlet uuid; v_row bpos.pos_handover%rowtype;
begin
  select id into v_outlet from bpos.outlets where code = p_outlet_code;
  if v_outlet is null or not bpos.has_outlet_access(v_outlet) then
    raise exception 'No access to this outlet' using errcode = 'P0001';
  end if;
  if not exists (select 1 from bpos.pos_devices
                  where outlet_id = v_outlet and device_code = p_device_code and is_active and is_primary) then
    raise exception 'This device is not the active POS' using errcode = 'P0001';
  end if;
  select * into v_row from bpos.pos_handover where outlet_id = v_outlet;
  if not found then return null; end if;
  return jsonb_build_object('version', v_row.version, 'updated_at', v_row.updated_at, 'snapshot', v_row.snapshot);
end $$;

revoke all on function bpos.claim_pos_device(text, text, text, text, text, text, text, text, boolean) from public, anon;
revoke all on function bpos.save_pos_handover(text, text, jsonb) from public, anon;
revoke all on function bpos.get_pos_handover(text, text) from public, anon;
grant execute on function bpos.claim_pos_device(text, text, text, text, text, text, text, text, boolean) to authenticated;
grant execute on function bpos.save_pos_handover(text, text, jsonb) to authenticated;
grant execute on function bpos.get_pos_handover(text, text) to authenticated;

commit;

-- Verify
select column_name from information_schema.columns
 where table_schema = 'bpos' and table_name = 'pos_devices'
   and column_name in ('device_model', 'os_version', 'last_user_name', 'last_login_at', 'replaced_by', 'replaced_at')
 order by column_name;
select proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'bpos' and proname in ('claim_pos_device', 'save_pos_handover', 'get_pos_handover') order by proname;
select relname, relrowsecurity from pg_class where oid = 'bpos.pos_handover'::regclass;
