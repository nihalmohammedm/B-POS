-- One-time menu check on the web (web_menu/review.html): staff confirm each item or propose a
-- correction; someone with menu.manage approves it before it reaches the live menu.
-- Idempotent: safe to run more than once.
--
-- Audit: no existing table records a review or a proposed menu change. Reads/writes the existing
-- products, product_variants, categories, menu_versions, outlets, users.
--
-- Adds
--   bpos.menu_item_reviews            one row per product: confirmed / pending / approved / rejected
--   bpos.menu_review_list(outlet)     the active menu with each item's review        (menu.view)
--   bpos.menu_review_confirm(...)     mark items as correct                          (menu.view)
--   bpos.menu_review_submit(...)      propose a correction; nothing changes yet      (menu.view)
--   bpos.menu_review_decide(...)      approve (applies it) or reject                 (menu.manage)
--
-- RLS is on with NO policies: the table is only reachable through these functions.
-- Depends on bpos.has_permission / current_user_id (supabase_orders_bills_payments_rls.sql).

begin;

create table if not exists bpos.menu_item_reviews (
  product_id    uuid primary key references bpos.products(id) on delete cascade,
  outlet_id     uuid not null references bpos.outlets(id) on delete cascade,
  status        text not null check (status in ('confirmed', 'pending', 'approved', 'rejected')),
  before        jsonb not null,            -- the item as the reviewer saw it
  proposed      jsonb,                     -- the item as they say it should be
  note          text check (note is null or char_length(note) <= 300),
  reject_reason text check (reject_reason is null or char_length(reject_reason) <= 300),
  requested_by  uuid references bpos.users(id),
  requested_at  timestamptz not null default now(),
  decided_by    uuid references bpos.users(id),
  decided_at    timestamptz
);
create index if not exists menu_item_reviews_outlet_idx on bpos.menu_item_reviews (outlet_id, status);

alter table bpos.menu_item_reviews enable row level security;
revoke all on bpos.menu_item_reviews from anon, authenticated;

-- The reviewable fields of one product, in one shape for "before", "proposed" and "now".
create or replace function bpos.menu_item_snapshot(p_product_id uuid)
returns jsonb language sql stable security definer set search_path = bpos, public
as $$
  select jsonb_build_object(
    'name', p.name, 'category_id', p.category_id, 'type', p.type, 'base_price', p.base_price,
    'variants', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name, 'price', v.price)
                                           order by v.display_order, v.id)
                            from bpos.product_variants v where v.product_id = p.id and v.is_active), '[]'::jsonb))
  from bpos.products p where p.id = p_product_id;
$$;
revoke all on function bpos.menu_item_snapshot(uuid) from public, anon, authenticated;

-- Outlet id, after checking the caller's permission there.
create or replace function bpos.menu_review_outlet(p_outlet_code text, p_permission text)
returns uuid language plpgsql stable security definer set search_path = bpos, public
as $$
declare v_outlet uuid;
begin
  select id into v_outlet from bpos.outlets where code = p_outlet_code;
  if v_outlet is null or not bpos.has_permission(v_outlet, p_permission) then
    raise exception 'You do not have permission for this at this outlet' using errcode = 'P0001';
  end if;
  return v_outlet;
end $$;
revoke all on function bpos.menu_review_outlet(text, text) from public, anon, authenticated;

-- A product of this outlet's ACTIVE menu, locked for the rest of the transaction.
create or replace function bpos.menu_review_lock(p_outlet_id uuid, p_product_id uuid)
returns bpos.products language plpgsql security definer set search_path = bpos, public
as $$
declare v_prod bpos.products%rowtype;
begin
  select p.* into v_prod from bpos.products p
    join bpos.menu_versions m on m.id = p.menu_version_id and m.status = 'active'
   where p.id = p_product_id and p.outlet_id = p_outlet_id and p.is_active
     for update of p;
  if not found then
    raise exception 'This item is no longer on the active menu. Reload the page.' using errcode = 'P0001';
  end if;
  return v_prod;
end $$;
revoke all on function bpos.menu_review_lock(uuid, uuid) from public, anon, authenticated;

create or replace function bpos.menu_review_list(p_outlet_code text)
returns jsonb language plpgsql stable security definer set search_path = bpos, public
as $$
declare v_outlet uuid := bpos.menu_review_outlet(p_outlet_code, 'menu.view'); v_version uuid;
begin
  select id into v_version from bpos.menu_versions where outlet_id = v_outlet and status = 'active' limit 1;
  return jsonb_build_object(
    'outlet', (select name from bpos.outlets where id = v_outlet),
    'can_approve', bpos.has_permission(v_outlet, 'menu.manage'),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object('id', c.id,
               'name', case when par.id is null then c.name else par.name || ' › ' || c.name end)
             order by coalesce(par.display_order, c.display_order), par.id nulls first, c.display_order)
        from bpos.categories c left join bpos.categories par on par.id = c.parent_id
       where c.outlet_id = v_outlet and c.menu_version_id = v_version and c.is_active), '[]'::jsonb),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', p.id, 'code', p.item_code, 'now', s.snap,
               'review', case when r.product_id is null then null else jsonb_build_object(
                 -- A confirmation (or approval) stops counting once the item changes afterwards.
                 'status', case when r.status = 'confirmed' and r.before <> s.snap then null
                                when r.status = 'approved' and r.proposed <> s.snap then null
                                else r.status end,
                 'before', r.before, 'proposed', r.proposed, 'note', r.note, 'reject_reason', r.reject_reason,
                 'by', (select full_name from bpos.users where id = r.requested_by)) end)
             order by p.item_code nulls last, p.name)
        from bpos.products p
        cross join lateral (select bpos.menu_item_snapshot(p.id) as snap) s
        left join bpos.menu_item_reviews r on r.product_id = p.id
       where p.outlet_id = v_outlet and p.menu_version_id = v_version and p.is_active), '[]'::jsonb));
end $$;

-- Items with a correction waiting for approval are skipped.
create or replace function bpos.menu_review_confirm(p_outlet_code text, p_product_ids uuid[])
returns integer language plpgsql security definer set search_path = bpos, public
as $$
declare v_outlet uuid := bpos.menu_review_outlet(p_outlet_code, 'menu.view'); v_id uuid; v_n integer := 0; v_rows integer;
begin
  foreach v_id in array p_product_ids loop
    perform bpos.menu_review_lock(v_outlet, v_id);
    insert into bpos.menu_item_reviews as r (product_id, outlet_id, status, before, requested_by)
    values (v_id, v_outlet, 'confirmed', bpos.menu_item_snapshot(v_id), bpos.current_user_id())
    on conflict (product_id) do update
      set status = 'confirmed', before = excluded.before, proposed = null, note = null, reject_reason = null,
          requested_by = excluded.requested_by, requested_at = now(), decided_by = null, decided_at = null
      where r.status <> 'pending';
    get diagnostics v_rows = row_count;
    v_n := v_n + v_rows;
  end loop;
  return v_n;
end $$;

-- p_proposed: {name, category_id, type, base_price, variants: [{id, price}]}. p_seen: the item the
-- reviewer was looking at, so a correction is never based on stale data.
create or replace function bpos.menu_review_submit(
  p_outlet_code text, p_product_id uuid, p_seen jsonb, p_proposed jsonb, p_note text default null)
returns void language plpgsql security definer set search_path = bpos, public
as $$
declare
  v_outlet uuid := bpos.menu_review_outlet(p_outlet_code, 'menu.view');
  v_prod   bpos.products%rowtype;
  v_now    jsonb;
  v_new    jsonb;
  v_vars   jsonb := '[]'::jsonb;
  v_var    jsonb;
  v_price  numeric;
  v_name   text := btrim(coalesce(p_proposed->>'name', ''));
  v_type   text := p_proposed->>'type';
  v_cat    uuid := (p_proposed->>'category_id')::uuid;
  v_base   numeric := (p_proposed->>'base_price')::numeric;
begin
  v_prod := bpos.menu_review_lock(v_outlet, p_product_id);
  v_now := bpos.menu_item_snapshot(p_product_id);
  if p_seen is distinct from v_now then
    raise exception 'This item changed since you opened it. Reload the page.' using errcode = 'P0001';
  end if;
  if char_length(v_name) not between 1 and 120 then
    raise exception 'Enter a name (up to 120 characters)' using errcode = 'P0001';
  end if;
  if v_type is null or v_type not in ('veg', 'non_veg', 'egg') then
    raise exception 'Choose veg, non-veg or egg' using errcode = 'P0001';
  end if;
  if v_cat is distinct from v_prod.category_id and not exists (
       select 1 from bpos.categories where id = v_cat and outlet_id = v_outlet
          and menu_version_id = v_prod.menu_version_id and is_active) then
    raise exception 'Choose a category from this menu' using errcode = 'P0001';
  end if;
  if v_base < 0 or (v_base is null and v_prod.base_price is not null) then
    raise exception 'Enter a valid price' using errcode = 'P0001';
  end if;
  -- Sizes can only be re-priced here, not added, removed or renamed.
  for v_var in select value from jsonb_array_elements(v_now->'variants') loop
    select (e->>'price')::numeric into v_price
      from jsonb_array_elements(coalesce(p_proposed->'variants', '[]'::jsonb)) e where e->>'id' = v_var->>'id';
    if v_price is null or v_price < 0 then
      raise exception 'Enter a valid price for %', v_var->>'name' using errcode = 'P0001';
    end if;
    v_vars := v_vars || jsonb_build_array(jsonb_set(v_var, '{price}', to_jsonb(v_price)));
  end loop;
  v_new := jsonb_build_object('name', v_name, 'category_id', v_cat, 'type', v_type, 'base_price', v_base,
                              'variants', v_vars);
  if v_new = v_now then
    raise exception 'Nothing was changed. Use Confirm if the item is correct.' using errcode = 'P0001';
  end if;

  insert into bpos.menu_item_reviews (product_id, outlet_id, status, before, proposed, note, requested_by)
  values (p_product_id, v_outlet, 'pending', v_now, v_new, nullif(btrim(p_note), ''), bpos.current_user_id())
  on conflict (product_id) do update
    set status = 'pending', before = excluded.before, proposed = excluded.proposed, note = excluded.note,
        reject_reason = null, requested_by = excluded.requested_by, requested_at = now(),
        decided_by = null, decided_at = null;
end $$;

-- p_seen_proposed: what the approver was looking at, in case it was resubmitted meanwhile.
create or replace function bpos.menu_review_decide(
  p_outlet_code text, p_product_id uuid, p_seen_proposed jsonb, p_approve boolean, p_reason text default null)
returns void language plpgsql security definer set search_path = bpos, public
as $$
declare
  v_outlet uuid := bpos.menu_review_outlet(p_outlet_code, 'menu.manage');
  v_rev    bpos.menu_item_reviews%rowtype;
  v_var    jsonb;
begin
  if p_approve then perform bpos.menu_review_lock(v_outlet, p_product_id); end if;
  select * into v_rev from bpos.menu_item_reviews
   where product_id = p_product_id and outlet_id = v_outlet and status = 'pending' for update;
  if not found or v_rev.proposed is distinct from p_seen_proposed then
    raise exception 'This change was already handled or edited. Reload the page.' using errcode = 'P0001';
  end if;

  if p_approve then
    if v_rev.before <> bpos.menu_item_snapshot(p_product_id) then
      raise exception 'The item changed after this was proposed. Reject it and propose again.' using errcode = 'P0001';
    end if;
    update bpos.products
       set name = v_rev.proposed->>'name', category_id = (v_rev.proposed->>'category_id')::uuid,
           type = v_rev.proposed->>'type', base_price = (v_rev.proposed->>'base_price')::numeric,
           updated_at = now()
     where id = p_product_id;
    for v_var in select value from jsonb_array_elements(v_rev.proposed->'variants') loop
      update bpos.product_variants set price = (v_var->>'price')::numeric
       where id = (v_var->>'id')::uuid and product_id = p_product_id;
    end loop;
  end if;

  update bpos.menu_item_reviews
     set status = case when p_approve then 'approved' else 'rejected' end,
         reject_reason = case when p_approve then null else nullif(btrim(p_reason), '') end,
         decided_by = bpos.current_user_id(), decided_at = now()
   where product_id = p_product_id;
end $$;

revoke all on function bpos.menu_review_list(text), bpos.menu_review_confirm(text, uuid[]),
  bpos.menu_review_submit(text, uuid, jsonb, jsonb, text),
  bpos.menu_review_decide(text, uuid, jsonb, boolean, text) from public, anon;
grant execute on function bpos.menu_review_list(text), bpos.menu_review_confirm(text, uuid[]),
  bpos.menu_review_submit(text, uuid, jsonb, jsonb, text),
  bpos.menu_review_decide(text, uuid, jsonb, boolean, text) to authenticated;

notify pgrst, 'reload schema';

commit;

-- Verify
select proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'bpos' and proname like 'menu_review%' order by proname;
