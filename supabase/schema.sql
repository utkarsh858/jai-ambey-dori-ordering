-- ============================================================================
-- Jai Ambey Dori — factory ordering platform: complete database schema
-- ----------------------------------------------------------------------------
-- Run ONCE on a FRESH Supabase project: SQL Editor → New query → paste this
-- entire file → Run. It is idempotent (safe to re-run).
--
-- This single file is the condensed, authoritative schema. It replaces the
-- old numbered migration files and reflects the final state of the database:
-- roles, catalog, inventory + history, orders with stages, packing tasks,
-- payments, Razorpay webhook dedup, audit log, item images (+ storage bucket),
-- per-user themes, and all RLS policies / RPC grants.
-- ============================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------
do $$ begin
  create type public.app_role as enum ('buyer', 'admin', 'item_manager');
  create type public.order_status as enum ('payment_pending', 'confirmed', 'cancelled', 'fulfilled', 'completed');
  create type public.payment_method as enum ('razorpay', 'pay_later');
  create type public.payment_status as enum ('pending', 'paid', 'failed', 'not_required', 'refunded');
  create type public.task_status as enum ('queued', 'assigned', 'packed', 'cancelled', 'completed');
exception when duplicate_object then null;
end $$;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role public.app_role not null default 'buyer',
  buyer_code text unique not null default ('B' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))),
  full_name text,
  email text,
  phone text,
  theme text not null default 'default' check (theme in ('default', 'xp', '98', 'win7')),
  created_at timestamptz not null default now()
);

create table if not exists public.items (
  id uuid primary key default gen_random_uuid(),
  sku text unique not null,
  name text not null,
  description text,
  description_full text,
  uom text default 'piece',
  unit_price_paise integer not null check (unit_price_paise >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.inventory (
  item_id uuid primary key references public.items(id) on delete cascade,
  available_quantity integer not null default 0 check (available_quantity >= 0),
  reserved_quantity integer not null default 0 check (reserved_quantity >= 0),
  updated_at timestamptz not null default now()
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  order_number text unique not null default ('ORD-' || to_char(now(), 'YYYYMMDD') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6))),
  buyer_id uuid not null references public.profiles(id),
  buyer_code text not null,
  status public.order_status not null default 'payment_pending',
  stage text not null default 'placed' check (stage in ('placed', 'approved', 'packed_ready', 'dispatch_approved')),
  payment_method public.payment_method not null,
  total_paise integer not null check (total_paise >= 0),
  cancellation_reason text,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  item_id uuid not null references public.items(id),
  sku text not null,
  item_name text not null,
  quantity integer not null check (quantity > 0),
  unit_price_paise integer not null check (unit_price_paise >= 0),
  unique (order_id, item_id)
);

create table if not exists public.packing_tasks (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  order_number text not null,
  buyer_code text not null,
  item_id uuid not null references public.items(id),
  item_name text not null,
  quantity integer not null check (quantity > 0),
  assigned_manager_id uuid references public.profiles(id),
  status public.task_status not null default 'queued',
  order_stage text not null default 'placed',
  created_at timestamptz not null default now(),
  packed_at timestamptz
);
create unique index if not exists packing_tasks_order_item_manager_key
  on public.packing_tasks (order_id, item_id, assigned_manager_id);

create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete cascade,
  provider text not null default 'razorpay',
  provider_order_id text unique,
  provider_payment_id text unique,
  status public.payment_status not null default 'pending',
  amount_paise integer not null check (amount_paise >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.audit_events (
  id bigint generated always as identity primary key,
  actor_id uuid references auth.users(id),
  entity_type text not null,
  entity_id uuid,
  action text not null,
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.payment_webhook_events (
  provider_event_id text primary key,
  received_at timestamptz not null default now(),
  payload jsonb not null
);

create table if not exists public.item_manager_assignments (
  item_id uuid not null references public.items(id) on delete cascade,
  manager_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (item_id, manager_id)
);
create index if not exists item_manager_assignments_manager_id_idx on public.item_manager_assignments (manager_id);

create table if not exists public.items_images (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items(id) on delete cascade,
  image_url text not null,
  storage_path text,
  alt_text text,
  is_cover boolean not null default false,
  display_order integer default 0,
  created_at timestamptz not null default now()
);
create index if not exists items_images_item_id_idx on public.items_images (item_id);
create index if not exists items_images_display_order_idx on public.items_images (item_id, display_order);
create unique index if not exists items_images_one_cover_per_item on public.items_images (item_id) where is_cover;

create table if not exists public.inventory_adjustments (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items(id) on delete cascade,
  changed_by uuid references public.profiles(id),
  changed_by_role text not null,
  previous_quantity integer not null,
  new_quantity integer not null,
  delta integer not null,
  reason text not null,
  created_at timestamptz not null default now()
);
create index if not exists inventory_adjustments_item_idx on public.inventory_adjustments (item_id, created_at desc);

-- ---------------------------------------------------------------------------
-- Helper functions
-- ---------------------------------------------------------------------------
create or replace function public.current_role()
returns public.app_role
language sql stable security definer set search_path = public
as $$ select role from public.profiles where id = auth.uid() $$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public
as $$ select coalesce(public.current_role() = 'admin', false) $$;

-- New Supabase Auth users get a buyer profile automatically.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.profiles (id, full_name, email)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name'), new.email);
  return new;
end;
$$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

-- Admin-only recovery for auth users that predate the trigger above.
create or replace function public.provision_missing_profile(
  p_user_id uuid,
  p_role public.app_role default 'buyer'
)
returns public.profiles
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user auth.users%rowtype;
  v_profile public.profiles%rowtype;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'Not authorized';
  end if;
  select * into v_user from auth.users where id = p_user_id;
  if not found then
    raise exception 'User not found';
  end if;
  if exists (select 1 from public.profiles where id = p_user_id) then
    raise exception 'Profile already exists';
  end if;
  insert into public.profiles (id, role, full_name, email)
  values (
    v_user.id,
    p_role,
    coalesce(v_user.raw_user_meta_data ->> 'full_name', v_user.raw_user_meta_data ->> 'name'),
    v_user.email
  )
  returning * into v_profile;
  return v_profile;
end;
$$;
revoke all on function public.provision_missing_profile(uuid, public.app_role) from public;
grant execute on function public.provision_missing_profile(uuid, public.app_role) to authenticated;

-- Per-user theme preference (users may only change their own).
create or replace function public.set_my_theme(p_theme text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Not authenticated';
  end if;
  if p_theme not in ('default', 'xp', '98', 'win7') then
    raise exception 'Unknown theme: %', p_theme;
  end if;
  update public.profiles set theme = p_theme where id = auth.uid();
end;
$$;
revoke all on function public.set_my_theme(text) from public;
grant execute on function public.set_my_theme(text) to authenticated;

-- ---------------------------------------------------------------------------
-- Order lifecycle
-- create_order locks inventory, reserves stock, and creates all records
-- atomically. Pay-later orders are confirmed immediately and get one packing
-- task per line; Razorpay orders get tasks only after the webhook confirms.
-- ---------------------------------------------------------------------------
create or replace function public.create_order(p_lines jsonb, p_payment_method public.payment_method)
returns table(order_id uuid, order_number text, total_paise integer)
language plpgsql security definer set search_path = public
as $$
declare
  v_profile public.profiles%rowtype;
  v_order_id uuid := gen_random_uuid();
  v_order_number text := 'ORD-' || to_char(now(), 'YYYYMMDD') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
  v_total integer := 0;
  v_line record;
  v_item public.items%rowtype;
  v_inventory public.inventory%rowtype;
  v_initial_status public.order_status;
begin
  if auth.uid() is null or public.current_role() <> 'buyer' then
    raise exception 'Only buyers can place orders';
  end if;
  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Order must contain at least one line';
  end if;
  if exists (select 1 from jsonb_array_elements(p_lines) e where coalesce((e->>'quantity')::integer, 0) <= 0) then
    raise exception 'Quantities must be positive';
  end if;
  if (select count(*) from jsonb_array_elements(p_lines)) <> (select count(distinct (e->>'item_id')) from jsonb_array_elements(p_lines) e) then
    raise exception 'Duplicate items are not allowed';
  end if;

  select * into v_profile from public.profiles where id = auth.uid();
  for v_line in select (e->>'item_id')::uuid as item_id, (e->>'quantity')::integer as quantity from jsonb_array_elements(p_lines) e order by (e->>'item_id') loop
    select * into v_item from public.items where id = v_line.item_id and active for share;
    if not found then raise exception 'Item is unavailable'; end if;
    select * into v_inventory from public.inventory where item_id = v_line.item_id for update;
    if not found or v_inventory.available_quantity < v_line.quantity then raise exception 'Insufficient stock for %', v_item.sku; end if;
    update public.inventory set available_quantity = available_quantity - v_line.quantity,
      reserved_quantity = reserved_quantity + v_line.quantity, updated_at = now() where item_id = v_line.item_id;
    v_total := v_total + v_item.unit_price_paise * v_line.quantity;
  end loop;

  if p_payment_method = 'pay_later' then
    v_initial_status := 'confirmed'::public.order_status;
  else
    v_initial_status := 'payment_pending'::public.order_status;
  end if;

  insert into public.orders (id, order_number, buyer_id, buyer_code, status, payment_method, total_paise)
  values (v_order_id, v_order_number, auth.uid(), v_profile.buyer_code, v_initial_status, p_payment_method, v_total);
  for v_line in select (e->>'item_id')::uuid as item_id, (e->>'quantity')::integer as quantity from jsonb_array_elements(p_lines) e loop
    select * into v_item from public.items where id = v_line.item_id;
    insert into public.order_items (order_id, item_id, sku, item_name, quantity, unit_price_paise)
    values (v_order_id, v_item.id, v_item.sku, v_item.name, v_line.quantity, v_item.unit_price_paise);
    if p_payment_method = 'pay_later' then
      insert into public.packing_tasks (order_id, order_number, buyer_code, item_id, item_name, quantity)
      values (v_order_id, v_order_number, v_profile.buyer_code, v_item.id, v_item.name, v_line.quantity);
    end if;
  end loop;
  insert into public.payments (order_id, provider, status, amount_paise)
  values (v_order_id, case when p_payment_method = 'razorpay' then 'razorpay' else 'pay_later' end,
    case when p_payment_method = 'pay_later' then 'not_required'::public.payment_status else 'pending'::public.payment_status end, v_total);
  insert into public.audit_events (actor_id, entity_type, entity_id, action, payload)
  values (auth.uid(), 'order', v_order_id, 'created', jsonb_build_object('payment_method', p_payment_method, 'total_paise', v_total));
  return query select v_order_id, v_order_number, v_total;
end;
$$;

-- Packing tasks are created per assigned manager for confirmed orders.
create or replace function public.create_assigned_packing_tasks(p_order_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.packing_tasks (order_id, order_number, buyer_code, item_id, item_name, quantity, assigned_manager_id, status)
  select order_line.order_id, factory_order.order_number, factory_order.buyer_code, order_line.item_id, order_line.item_name,
         order_line.quantity, assignment.manager_id, 'assigned'::public.task_status
  from public.order_items order_line
  join public.orders factory_order on factory_order.id = order_line.order_id
  join public.item_manager_assignments assignment on assignment.item_id = order_line.item_id
  where order_line.order_id = p_order_id
    and factory_order.status = 'confirmed'
  on conflict (order_id, item_id, assigned_manager_id) do nothing;
end;
$$;

-- New assignments also create tasks for matching already-confirmed orders.
create or replace function public.create_packing_tasks_for_new_assignment()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.packing_tasks (order_id, order_number, buyer_code, item_id, item_name, quantity, assigned_manager_id, status)
  select order_line.order_id, factory_order.order_number, factory_order.buyer_code, order_line.item_id, order_line.item_name,
         order_line.quantity, new.manager_id, 'assigned'::public.task_status
  from public.order_items order_line
  join public.orders factory_order on factory_order.id = order_line.order_id
  where order_line.item_id = new.item_id
    and factory_order.status = 'confirmed'
  on conflict (order_id, item_id, assigned_manager_id) do nothing;
  return new;
end;
$$;
drop trigger if exists create_packing_tasks_for_new_assignment on public.item_manager_assignments;
create trigger create_packing_tasks_for_new_assignment
  after insert on public.item_manager_assignments
  for each row execute function public.create_packing_tasks_for_new_assignment();

-- Assignment validation: only item_manager profiles can be assigned.
create or replace function public.validate_item_manager_assignment()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if not exists (select 1 from public.profiles where id = new.manager_id and role = 'item_manager') then
    raise exception 'Assignments require an item manager';
  end if;
  return new;
end;
$$;
drop trigger if exists validate_item_manager_assignment on public.item_manager_assignments;
create trigger validate_item_manager_assignment
  before insert or update of manager_id on public.item_manager_assignments
  for each row execute function public.validate_item_manager_assignment();

-- cancel_order is idempotent and restocks only non-cancelled, non-terminal orders.
create or replace function public.cancel_order(p_order_id uuid, p_reason text default null)
returns void language plpgsql security definer set search_path = public
as $$
declare v_order public.orders%rowtype; v_line record;
begin
  select * into v_order from public.orders o where o.id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;
  if v_order.buyer_id <> auth.uid() and not public.is_admin() then raise exception 'Not authorized'; end if;
  if v_order.status::text = 'cancelled' then return; end if;
  if v_order.status::text in ('fulfilled', 'completed') then raise exception 'Completed orders cannot be cancelled'; end if;
  for v_line in select oi.item_id, oi.quantity from public.order_items oi where oi.order_id = p_order_id order by oi.item_id loop
    update public.inventory inv set available_quantity = inv.available_quantity + v_line.quantity,
      reserved_quantity = reserved_quantity - v_line.quantity, updated_at = now() where inv.item_id = v_line.item_id;
  end loop;
  update public.orders o set status = 'cancelled'::public.order_status, cancellation_reason = p_reason, cancelled_at = now(), updated_at = now() where o.id = p_order_id;
  update public.packing_tasks pt set status = 'cancelled'::public.task_status where pt.order_id = p_order_id;
  insert into public.audit_events (actor_id, entity_type, entity_id, action, payload)
  values (auth.uid(), 'order', p_order_id, 'cancelled', jsonb_build_object('reason', p_reason));
end;
$$;

-- Service-role only, called by the signed Razorpay webhook. Idempotent.
create or replace function public.confirm_razorpay_payment(p_provider_order_id text, p_provider_payment_id text)
returns void language plpgsql security definer set search_path = public
as $$
declare v_payment public.payments%rowtype; v_order public.orders%rowtype;
begin
  select * into v_payment from public.payments where provider_order_id = p_provider_order_id for update;
  if not found then raise exception 'Payment not found'; end if;
  if v_payment.status = 'paid' then return; end if;
  select * into v_order from public.orders where id = v_payment.order_id for update;
  if v_order.status <> 'payment_pending' then raise exception 'Order cannot be paid'; end if;
  update public.payments set status = 'paid', provider_payment_id = p_provider_payment_id, updated_at = now() where id = v_payment.id;
  update public.orders set status = 'confirmed', updated_at = now() where id = v_order.id;
  perform public.create_assigned_packing_tasks(v_order.id);
  perform public.refresh_order_packed_stage(v_order.id);
  insert into public.audit_events (entity_type, entity_id, action, payload)
  values ('order', v_order.id, 'payment_confirmed', jsonb_build_object('provider_payment_id', p_provider_payment_id));
end;
$$;

create or replace function public.set_razorpay_provider_order(p_order_id uuid, p_provider_order_id text)
returns void language plpgsql security definer set search_path = public
as $$
declare v_order public.orders%rowtype;
begin
  select * into v_order from public.orders where id = p_order_id for update;
  if not found or v_order.buyer_id <> auth.uid() then raise exception 'Order not found'; end if;
  if v_order.status <> 'payment_pending' or v_order.payment_method <> 'razorpay' then
    raise exception 'Order is not awaiting Razorpay payment';
  end if;
  update public.payments set provider_order_id = p_provider_order_id, updated_at = now()
  where order_id = p_order_id and provider_order_id is null;
  if not found then raise exception 'Provider order already exists'; end if;
end;
$$;

-- Stage machine: placed -> approved -> packed_ready -> dispatch_approved.
create or replace function public.approve_order(p_order_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare v_order public.orders%rowtype;
begin
  if auth.uid() is null or public.current_role() <> 'admin' then
    raise exception 'Only admins can approve orders';
  end if;
  select * into v_order from public.orders o where o.id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;
  if v_order.status::text in ('cancelled', 'completed', 'fulfilled') then
    raise exception 'Order is % and cannot be approved', v_order.status::text;
  end if;
  if v_order.stage <> 'placed' then raise exception 'Order is already approved'; end if;
  update public.orders o set stage = 'approved', updated_at = now() where o.id = p_order_id;
  insert into public.audit_events (actor_id, entity_type, entity_id, action, payload)
    values (auth.uid(), 'order', p_order_id, 'approved', '{}'::jsonb);
  perform public.refresh_order_packed_stage(p_order_id);
end;
$$;

create or replace function public.approve_order_dispatch(p_order_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare v_order public.orders%rowtype;
begin
  if auth.uid() is null or public.current_role() <> 'admin' then
    raise exception 'Only admins can approve dispatch';
  end if;
  select * into v_order from public.orders o where o.id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;
  if v_order.status::text in ('cancelled', 'completed', 'fulfilled') then
    raise exception 'Order is % and cannot be dispatched', v_order.status::text;
  end if;
  if v_order.stage <> 'packed_ready' then
    raise exception 'All items must be packed before approving dispatch';
  end if;
  update public.orders o set stage = 'dispatch_approved', updated_at = now() where o.id = p_order_id;
  insert into public.audit_events (actor_id, entity_type, entity_id, action, payload)
    values (auth.uid(), 'order', p_order_id, 'dispatch_approved', '{}'::jsonb);
end;
$$;

-- Completion requires dispatch approval (prevents premature completion).
create or replace function public.mark_order_complete(p_order_id uuid, p_completion_notes text default null)
returns void language plpgsql security definer set search_path = public
as $$
declare v_order public.orders%rowtype;
begin
  if auth.uid() is null or public.current_role() <> 'admin' then
    raise exception 'Only admins can mark orders as complete';
  end if;
  select * into v_order from public.orders o where o.id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;
  if v_order.status::text in ('cancelled', 'completed', 'fulfilled') then
    raise exception 'Order is already %', v_order.status::text;
  end if;
  if v_order.stage <> 'dispatch_approved' then
    raise exception 'Order must be approved for dispatch before it can be completed';
  end if;
  update public.orders o set status = 'completed'::public.order_status, updated_at = now() where o.id = p_order_id;
end;
$$;

-- approved -> packed_ready when no open tasks remain. Open tasks for items
-- with no assigned manager can never be packed, so they are cancelled here
-- (they are recreated if a manager is assigned later).
create or replace function public.refresh_order_packed_stage(p_order_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  update public.packing_tasks pt
    set status = 'cancelled'::public.task_status
    where pt.order_id = p_order_id
      and pt.status::text in ('queued', 'assigned')
      and not exists (
        select 1 from public.item_manager_assignments ima
        where ima.item_id = pt.item_id
      );

  if exists (
    select 1 from public.orders o
    where o.id = p_order_id
      and o.stage = 'approved'
      and o.status::text = 'confirmed'
  )
    and exists (select 1 from public.order_items oi where oi.order_id = p_order_id)
    and not exists (
      select 1 from public.packing_tasks pt
      where pt.order_id = p_order_id
        and pt.status::text in ('queued', 'assigned')
    )
  then
    update public.orders o set stage = 'packed_ready', updated_at = now() where o.id = p_order_id;
  end if;
end;
$$;

create or replace function public.packing_task_packed_trigger()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.refresh_order_packed_stage(new.order_id);
  return new;
end;
$$;
drop trigger if exists packing_task_packed on public.packing_tasks;
create trigger packing_task_packed
  after update of status on public.packing_tasks
  for each row when (new.status::text = 'packed' and old.status::text is distinct from 'packed')
  execute function public.packing_task_packed_trigger();

-- Keep packing_tasks.order_stage in sync with the order's stage.
create or replace function public.sync_task_order_stage()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  update public.packing_tasks pt set order_stage = new.stage where pt.order_id = new.id;
  return new;
end;
$$;
drop trigger if exists sync_task_order_stage_trigger on public.orders;
create trigger sync_task_order_stage_trigger
  after update of stage on public.orders
  for each row when (old.stage is distinct from new.stage)
  execute function public.sync_task_order_stage();

-- Completing an order completes its tasks.
create or replace function public.sync_packing_tasks_on_order_completion()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.status::text = 'completed' and old.status::text <> 'completed' then
    update public.packing_tasks set status = 'completed'::public.task_status where order_id = new.id;
  end if;
  return new;
end;
$$;
drop trigger if exists sync_packing_tasks_on_order_completion_trigger on public.orders;
create trigger sync_packing_tasks_on_order_completion_trigger
  after update on public.orders
  for each row execute function public.sync_packing_tasks_on_order_completion();

-- Managers mark their assigned tasks packed (only after admin approval).
create or replace function public.mark_task_packed(p_task_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare v_task public.packing_tasks%rowtype;
begin
  if auth.uid() is null or public.current_role() <> 'item_manager' then
    raise exception 'Only item managers can mark items packed';
  end if;
  select * into v_task from public.packing_tasks pt where pt.id = p_task_id for update;
  if not found
     or not (v_task.assigned_manager_id = auth.uid()
             or exists (select 1 from public.item_manager_assignments ima
                        where ima.item_id = v_task.item_id and ima.manager_id = auth.uid())) then
    raise exception 'Task not found or not assigned to you';
  end if;
  if v_task.status::text not in ('queued', 'assigned') then
    raise exception 'Task is no longer open';
  end if;
  if v_task.order_stage <> 'approved' then
    raise exception 'This order has not been approved by admin yet';
  end if;
  update public.packing_tasks pt
    set status = 'packed'::public.task_status, packed_at = now(),
        assigned_manager_id = coalesce(pt.assigned_manager_id, auth.uid())
    where pt.id = p_task_id;
end;
$$;

-- Buyer-facing per-item packed flags.
create or replace function public.get_order_item_stages(p_order_ids uuid[])
returns table(order_id uuid, item_id uuid, is_packed boolean)
language sql stable security definer set search_path = public
as $$
  select pt.order_id, pt.item_id,
         bool_and(pt.packed_at is not null or pt.status::text = 'packed') as is_packed
  from public.packing_tasks pt
  where pt.order_id = any(p_order_ids)
    and pt.status::text <> 'cancelled'
    and exists (select 1 from public.orders o
                where o.id = pt.order_id and (o.buyer_id = auth.uid() or public.is_admin()))
  group by pt.order_id, pt.item_id;
$$;

-- Live stock for the buyer catalog.
create or replace function public.get_available_stock()
returns table(item_id uuid, available_quantity integer)
language sql stable security definer set search_path = public
as $$
  select i.item_id, i.available_quantity
  from public.inventory i
  join public.items it on it.id = i.item_id and it.active
  where auth.uid() is not null;
$$;

-- ---------------------------------------------------------------------------
-- Inventory: admin sets absolute quantity; managers adjust assigned items.
-- Every change requires a reason and is recorded in inventory_adjustments.
-- ---------------------------------------------------------------------------
create or replace function public.set_inventory_quantity(p_item_id uuid, p_new_quantity integer, p_reason text)
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_reason text := btrim(coalesce(p_reason, ''));
  v_prev integer;
begin
  if auth.uid() is null or public.current_role() <> 'admin' then
    raise exception 'Only admins can set stock';
  end if;
  if p_new_quantity is null or p_new_quantity < 0 then raise exception 'Quantity must be zero or more'; end if;
  if length(v_reason) < 3 or length(v_reason) > 500 then
    raise exception 'A reason of 3 to 500 characters is required';
  end if;
  select inv.available_quantity into v_prev from public.inventory inv where inv.item_id = p_item_id for update;
  if not found then
    insert into public.inventory (item_id, available_quantity) values (p_item_id, p_new_quantity);
    v_prev := 0;
  else
    update public.inventory inv set available_quantity = p_new_quantity, updated_at = now() where inv.item_id = p_item_id;
  end if;
  insert into public.inventory_adjustments (item_id, changed_by, changed_by_role, previous_quantity, new_quantity, delta, reason)
    values (p_item_id, auth.uid(), 'admin', v_prev, p_new_quantity, p_new_quantity - v_prev, v_reason);
end;
$$;

create or replace function public.adjust_assigned_inventory(p_item_id uuid, p_quantity_delta integer, p_reason text)
returns table(available_quantity integer, reserved_quantity integer)
language plpgsql security definer set search_path = public
as $$
declare
  v_inventory public.inventory%rowtype;
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if auth.uid() is null or public.current_role() <> 'item_manager' then
    raise exception 'Only item managers can adjust assigned inventory';
  end if;
  if p_quantity_delta = 0 then raise exception 'Stock adjustment must not be zero'; end if;
  if length(v_reason) < 3 or length(v_reason) > 500 then
    raise exception 'Adjustment reason must be between 3 and 500 characters';
  end if;
  if not exists (select 1 from public.item_manager_assignments ima
                 where ima.item_id = p_item_id and ima.manager_id = auth.uid()) then
    raise exception 'Item is not assigned to this manager';
  end if;
  select * into v_inventory from public.inventory inv where inv.item_id = p_item_id for update;
  if not found then raise exception 'Inventory record not found'; end if;
  if v_inventory.available_quantity + p_quantity_delta < 0 then
    raise exception 'Adjustment would make available stock negative';
  end if;
  update public.inventory inv
    set available_quantity = inv.available_quantity + p_quantity_delta, updated_at = now()
    where inv.item_id = p_item_id
    returning * into v_inventory;
  insert into public.inventory_adjustments (item_id, changed_by, changed_by_role, previous_quantity, new_quantity, delta, reason)
    values (p_item_id, auth.uid(), 'item_manager', v_inventory.available_quantity - p_quantity_delta,
            v_inventory.available_quantity, p_quantity_delta, v_reason);
  insert into public.audit_events (actor_id, entity_type, entity_id, action, payload)
    values (auth.uid(), 'inventory', p_item_id, 'manager_stock_adjusted',
      jsonb_build_object('quantity_delta', p_quantity_delta, 'available_quantity', v_inventory.available_quantity, 'reason', v_reason));
  return query select v_inventory.available_quantity, v_inventory.reserved_quantity;
end;
$$;

-- ---------------------------------------------------------------------------
-- Item images (admin managed; files live in the public item-images bucket)
-- ---------------------------------------------------------------------------
create or replace function public.add_item_image(
  p_item_id uuid,
  p_image_url text,
  p_storage_path text,
  p_alt_text text,
  p_is_cover boolean
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := gen_random_uuid();
  v_order integer;
begin
  if auth.uid() is null or public.current_role() <> 'admin' then
    raise exception 'Only admins can add item images';
  end if;
  if not exists (select 1 from public.items it where it.id = p_item_id) then
    raise exception 'Item not found';
  end if;
  if p_image_url is null or length(trim(p_image_url)) = 0 then
    raise exception 'Image URL cannot be empty';
  end if;
  if p_is_cover then
    update public.items_images ii set is_cover = false where ii.item_id = p_item_id and ii.is_cover;
  end if;
  select coalesce(max(ii.display_order), 0) + 1 into v_order
    from public.items_images ii where ii.item_id = p_item_id;
  insert into public.items_images (id, item_id, image_url, storage_path, alt_text, display_order, is_cover)
  values (v_id, p_item_id, p_image_url, p_storage_path, p_alt_text, v_order, coalesce(p_is_cover, false));
  return v_id;
end;
$$;

create or replace function public.set_cover_image(p_image_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item uuid;
begin
  if auth.uid() is null or public.current_role() <> 'admin' then
    raise exception 'Only admins can change cover images';
  end if;
  select ii.item_id into v_item from public.items_images ii where ii.id = p_image_id;
  if v_item is null then raise exception 'Image not found'; end if;
  update public.items_images ii set is_cover = false where ii.item_id = v_item and ii.is_cover;
  update public.items_images ii set is_cover = true where ii.id = p_image_id;
end;
$$;

-- Dev diagnostic helper (read-only checks for buyer order issues).
create or replace function public.diagnose_buyer_order_issue()
returns table(check_name text, status text, details text)
language plpgsql stable security definer set search_path = public
as $$
declare
  v_user_id uuid;
  v_role app_role;
  v_profile_exists boolean;
begin
  v_user_id := auth.uid();
  return query select
    'User Authentication'::text,
    case when v_user_id is null then 'FAIL' else 'PASS' end,
    case when v_user_id is null then 'Not logged in' else 'Logged in as ' || v_user_id end;
  select exists(select 1 from public.profiles where id = v_user_id) into v_profile_exists;
  return query select
    'Buyer Profile Exists'::text,
    case when v_profile_exists then 'PASS' else 'FAIL' end,
    case when v_profile_exists then 'Profile found' else 'Profile missing in profiles table' end;
  if v_profile_exists then
    select role into v_role from public.profiles where id = v_user_id;
    return query select
      'Buyer Role'::text,
      case when v_role = 'buyer' then 'PASS' else 'FAIL' end,
      'Role is: ' || coalesce(v_role::text, 'NULL');
  else
    return query select 'Buyer Role'::text, 'FAIL'::text, 'Cannot check - profile does not exist';
  end if;
  return query select
    'Items Available'::text,
    case when exists(select 1 from public.items where active) then 'PASS' else 'FAIL' end,
    'Count: ' || (select count(*) from public.items where active)::text;
  return query select
    'Items With Stock'::text,
    case when exists(select 1 from public.inventory where available_quantity > 0) then 'PASS' else 'FAIL' end,
    'Count: ' || (select count(*) from public.inventory where available_quantity > 0)::text;
  return query select
    'Manager Assignments'::text,
    case when exists(select 1 from public.item_manager_assignments) then 'PASS' else 'FAIL' end,
    'Count: ' || (select count(*) from public.item_manager_assignments)::text;
end;
$$;

-- ---------------------------------------------------------------------------
-- Row level security
-- Buyers see only their own data; managers see only their assigned items'
-- inventory/tasks (never buyer contact details — tasks carry buyer_code only);
-- admins see everything. Managers have NO policy on profiles, orders,
-- order_items, or payments.
-- ---------------------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.items enable row level security;
alter table public.inventory enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.packing_tasks enable row level security;
alter table public.payments enable row level security;
alter table public.audit_events enable row level security;
alter table public.payment_webhook_events enable row level security;
alter table public.item_manager_assignments enable row level security;
alter table public.items_images enable row level security;
alter table public.inventory_adjustments enable row level security;

drop policy if exists "own profile only" on public.profiles;
create policy "own profile only" on public.profiles for select using (id = auth.uid());
drop policy if exists "admins manage profiles" on public.profiles;
create policy "admins manage profiles" on public.profiles for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "catalog is readable" on public.items;
create policy "catalog is readable" on public.items for select using (
  active
  or public.is_admin()
  or exists (
    select 1 from public.item_manager_assignments assignment
    where assignment.item_id = items.id
      and assignment.manager_id = auth.uid()
  )
);
drop policy if exists "admins manage catalog" on public.items;
create policy "admins manage catalog" on public.items for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "admin can manage all inventory" on public.inventory;
create policy "admin can manage all inventory" on public.inventory for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists "managers can read assigned item inventory" on public.inventory;
create policy "managers can read assigned item inventory" on public.inventory for select using (
  public.is_admin()
  or exists (
    select 1 from public.item_manager_assignments assignment
    where assignment.item_id = inventory.item_id
      and assignment.manager_id = auth.uid()
  )
);

drop policy if exists "buyers read their orders" on public.orders;
create policy "buyers read their orders" on public.orders for select using (buyer_id = auth.uid() or public.is_admin());
drop policy if exists "buyers read their order lines" on public.order_items;
create policy "buyers read their order lines" on public.order_items for select using (
  exists (select 1 from public.orders o where o.id = order_id and (o.buyer_id = auth.uid() or public.is_admin()))
);
drop policy if exists "buyers read their payments" on public.payments;
create policy "buyers read their payments" on public.payments for select using (
  exists (select 1 from public.orders o where o.id = order_id and (o.buyer_id = auth.uid() or public.is_admin()))
);

drop policy if exists "managers read their assigned tasks" on public.packing_tasks;
create policy "managers read their assigned tasks" on public.packing_tasks for select using (
  public.is_admin()
  or exists (
    select 1 from public.item_manager_assignments ima
    where ima.item_id = packing_tasks.item_id
      and ima.manager_id = auth.uid()
  )
);
drop policy if exists "managers update their assigned tasks" on public.packing_tasks;
create policy "managers update their assigned tasks" on public.packing_tasks for update using (
  public.is_admin()
  or exists (
    select 1 from public.item_manager_assignments ima
    where ima.item_id = packing_tasks.item_id
      and ima.manager_id = auth.uid()
  )
) with check (
  public.is_admin()
  or exists (
    select 1 from public.item_manager_assignments ima
    where ima.item_id = packing_tasks.item_id
      and ima.manager_id = auth.uid()
  )
);

drop policy if exists "admins read audit log" on public.audit_events;
create policy "admins read audit log" on public.audit_events for select using (public.is_admin());

drop policy if exists "admins manage item manager assignments" on public.item_manager_assignments;
create policy "admins manage item manager assignments" on public.item_manager_assignments
  for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists "managers read their item assignments" on public.item_manager_assignments;
create policy "managers read their item assignments" on public.item_manager_assignments
  for select using (manager_id = auth.uid());

drop policy if exists "catalog images are readable" on public.items_images;
create policy "catalog images are readable" on public.items_images for select using (
  exists (select 1 from public.items i where i.id = items_images.item_id and (i.active or public.is_admin()))
);
drop policy if exists "admins manage item images" on public.items_images;
create policy "admins manage item images" on public.items_images
  for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists "admins read stock history" on public.inventory_adjustments;
create policy "admins read stock history" on public.inventory_adjustments
  for select using (public.is_admin());

-- ---------------------------------------------------------------------------
-- RPC grants
-- ---------------------------------------------------------------------------
revoke all on function public.create_order(jsonb, public.payment_method) from public;
revoke all on function public.cancel_order(uuid, text) from public;
revoke all on function public.confirm_razorpay_payment(text, text) from public;
revoke all on function public.set_razorpay_provider_order(uuid, text) from public;
revoke all on function public.approve_order(uuid) from public;
revoke all on function public.approve_order_dispatch(uuid) from public;
revoke all on function public.mark_order_complete(uuid, text) from public;
revoke all on function public.mark_task_packed(uuid) from public;
revoke all on function public.get_order_item_stages(uuid[]) from public;
revoke all on function public.get_available_stock() from public;
revoke all on function public.set_inventory_quantity(uuid, integer, text) from public;
revoke all on function public.adjust_assigned_inventory(uuid, integer, text) from public;
revoke all on function public.add_item_image(uuid, text, text, text, boolean) from public;
revoke all on function public.set_cover_image(uuid) from public;
revoke all on function public.create_assigned_packing_tasks(uuid) from public;

grant execute on function public.create_order(jsonb, public.payment_method) to authenticated;
grant execute on function public.cancel_order(uuid, text) to authenticated;
grant execute on function public.confirm_razorpay_payment(text, text) to service_role;
grant execute on function public.set_razorpay_provider_order(uuid, text) to authenticated;
grant execute on function public.approve_order(uuid) to authenticated;
grant execute on function public.approve_order_dispatch(uuid) to authenticated;
grant execute on function public.mark_order_complete(uuid, text) to authenticated;
grant execute on function public.mark_task_packed(uuid) to authenticated;
grant execute on function public.get_order_item_stages(uuid[]) to authenticated;
grant execute on function public.get_available_stock() to authenticated;
grant execute on function public.set_inventory_quantity(uuid, integer, text) to authenticated;
grant execute on function public.adjust_assigned_inventory(uuid, integer, text) to authenticated;
grant execute on function public.add_item_image(uuid, text, text, text, boolean) to authenticated;
grant execute on function public.set_cover_image(uuid) to authenticated;

grant select on public.items_images to authenticated;
grant select on public.inventory_adjustments to authenticated;

-- ---------------------------------------------------------------------------
-- Storage: public item-images bucket, admin-only writes
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('item-images', 'item-images', true)
on conflict (id) do update set public = true;

drop policy if exists "item images public read" on storage.objects;
create policy "item images public read" on storage.objects
  for select using (bucket_id = 'item-images');
drop policy if exists "item images admin insert" on storage.objects;
create policy "item images admin insert" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'item-images' and public.is_admin());
drop policy if exists "item images admin update" on storage.objects;
create policy "item images admin update" on storage.objects
  for update to authenticated
  using (bucket_id = 'item-images' and public.is_admin())
  with check (bucket_id = 'item-images' and public.is_admin());
drop policy if exists "item images admin delete" on storage.objects;
create policy "item images admin delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'item-images' and public.is_admin());
