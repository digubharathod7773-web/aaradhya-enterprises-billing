-- Aaradhya Enterprises: Sales invoice stock synchronization
-- Run this entire file once in Supabase SQL Editor before creating/editing invoices.

create table if not exists public.sales_invoice_stock_applied (
  invoice_id uuid not null,
  product_id uuid not null,
  quantity numeric not null default 0,
  primary key (invoice_id, product_id)
);

-- Reconcile stock for one invoice. Safe to call repeatedly and after invoice edits,
-- soft-delete, and restore: only the quantity difference is applied.
create or replace function public.sync_sales_invoice_stock(p_invoice_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_deleted_at timestamptz;
  rec record;
  v_changed integer;
begin
  select deleted_at into v_deleted_at
  from public.sales_invoices
  where id = p_invoice_id
  for update;

  if not found then
    raise exception 'Sales invoice % was not found', p_invoice_id;
  end if;

  for rec in
    with desired as (
      select product_id, sum(quantity)::numeric as qty
      from public.sales_invoice_items
      where invoice_id = p_invoice_id and v_deleted_at is null
      group by product_id
    ), keys as (
      select product_id from desired
      union
      select product_id from public.sales_invoice_stock_applied
      where invoice_id = p_invoice_id
    )
    select k.product_id,
           coalesce(d.qty, 0)::numeric as desired_qty,
           coalesce(a.quantity, 0)::numeric as applied_qty
    from keys k
    left join desired d on d.product_id = k.product_id
    left join public.sales_invoice_stock_applied a
      on a.invoice_id = p_invoice_id and a.product_id = k.product_id
  loop
    if rec.desired_qty <> rec.applied_qty then
      update public.products
      set current_stock = coalesce(current_stock, 0) - (rec.desired_qty - rec.applied_qty)
      where id = rec.product_id;
      get diagnostics v_changed = row_count;
      if v_changed = 0 then
        raise exception 'Product % for invoice % was not found', rec.product_id, p_invoice_id;
      end if;
    end if;

    if rec.desired_qty > 0 then
      insert into public.sales_invoice_stock_applied(invoice_id, product_id, quantity)
      values (p_invoice_id, rec.product_id, rec.desired_qty)
      on conflict (invoice_id, product_id)
      do update set quantity = excluded.quantity;
    else
      delete from public.sales_invoice_stock_applied
      where invoice_id = p_invoice_id and product_id = rec.product_id;
    end if;
  end loop;
end;
$$;

revoke all on function public.sync_sales_invoice_stock(uuid) from public;
grant execute on function public.sync_sales_invoice_stock(uuid) to authenticated;

-- One-time historical adjustment: apply stock reduction to all existing active
-- invoices. The unique ledger prevents this section from deducting twice if rerun.
do $$
declare
  inv record;
  item record;
  v_added_product_id uuid;
begin
  for inv in
    select id
    from public.sales_invoices
    where deleted_at is null
    order by invoice_date, id
  loop
    for item in
      select product_id, sum(quantity)::numeric as qty
      from public.sales_invoice_items
      where invoice_id = inv.id
      group by product_id
    loop
      v_added_product_id := null;
      insert into public.sales_invoice_stock_applied(invoice_id, product_id, quantity)
      values (inv.id, item.product_id, item.qty)
      on conflict (invoice_id, product_id) do nothing
      returning product_id into v_added_product_id;

      if v_added_product_id is not null then
        update public.products
        set current_stock = coalesce(current_stock, 0) - item.qty
        where id = item.product_id;
        if not found then
          raise exception 'Product % referenced by invoice % was not found', item.product_id, inv.id;
        end if;
      end if;
    end loop;
  end loop;
end;
$$;
