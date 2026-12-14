-- Lifecycle hardening:
-- 1. An item with no assigned manager can never be packed. Its open packing
--    task used to block the approved -> packed_ready transition forever, so the
--    admin "Approve for dispatch" button never appeared. Cancel such tasks
--    when evaluating the stage (they are recreated by the assignment trigger if
--    a manager is assigned later).
-- 2. mark_order_complete used to allow completing an order at any stage, which
--    terminal-locked orders (status 'completed') before dispatch and hid every
--    action button. Completion now requires stage = 'dispatch_approved'.

create or replace function public.refresh_order_packed_stage(p_order_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
  -- Open tasks for items without any assigned manager can never be packed;
  -- cancel them so they do not block the packed_ready transition.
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

-- Completion is only allowed after dispatch approval.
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

-- Re-evaluate the packed stage right after a Razorpay payment confirms an
-- order, in case confirmation created no open tasks (items without managers).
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
