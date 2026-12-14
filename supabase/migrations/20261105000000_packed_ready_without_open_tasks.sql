-- Allow confirmed orders with no open packing tasks to reach packed_ready.
-- Orders whose items have no assigned manager get zero packing tasks, so the
-- previous refresh_order_packed_stage (which required at least one task) left
-- them stuck at 'approved' and the admin "Approve for dispatch" button never
-- appeared. Guarding on status = 'confirmed' keeps unpaid Razorpay orders
-- (payment_pending, no tasks yet) from jumping ahead of payment.

create or replace function public.refresh_order_packed_stage(p_order_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
begin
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
