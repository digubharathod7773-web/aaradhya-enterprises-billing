-- Applied to Supabase production on 2026-11-30.
-- Idempotent invoice stock ledger; see migration history in Supabase.
create table if not exists public.sales_invoice_stock_applied (
  invoice_id uuid not null references public.sales_invoices(id) on delete cascade,
  product_id uuid not null,
  quantity numeric not null default 0,
  primary key (invoice_id, product_id)
);
alter table public.sales_invoice_stock_applied enable row level security;
revoke all on public.sales_invoice_stock_applied from anon, authenticated;

create or replace function public.sync_sales_invoice_stock(p_invoice_id uuid)
returns void language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_deleted_at timestamptz;
  rec record;
  v_changed integer;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  select deleted_at into v_deleted_at from public.sales_invoices where id=p_invoice_id for update;
  if not found then raise exception 'Sales invoice % was not found',p_invoice_id; end if;
  for rec in
    with desired as (
      select product_id,sum(quantity)::numeric qty from public.sales_invoice_items
      where invoice_id=p_invoice_id and product_id is not null and v_deleted_at is null group by product_id
    ), keys as (
      select product_id from desired union
      select product_id from public.sales_invoice_stock_applied where invoice_id=p_invoice_id
    )
    select k.product_id,coalesce(d.qty,0)::numeric desired_qty,coalesce(a.quantity,0)::numeric applied_qty
    from keys k left join desired d on d.product_id=k.product_id
    left join public.sales_invoice_stock_applied a on a.invoice_id=p_invoice_id and a.product_id=k.product_id
  loop
    if rec.desired_qty<>rec.applied_qty then
      update public.products set current_stock=coalesce(current_stock,0)-(rec.desired_qty-rec.applied_qty)
      where id=rec.product_id;
      get diagnostics v_changed=row_count;
      if v_changed=0 then raise exception 'Product % for invoice % was not found',rec.product_id,p_invoice_id; end if;
    end if;
    if rec.desired_qty>0 then
      insert into public.sales_invoice_stock_applied(invoice_id,product_id,quantity)
      values(p_invoice_id,rec.product_id,rec.desired_qty)
      on conflict(invoice_id,product_id) do update set quantity=excluded.quantity;
    else
      delete from public.sales_invoice_stock_applied where invoice_id=p_invoice_id and product_id=rec.product_id;
    end if;
  end loop;
end;
$$;
revoke all on function public.sync_sales_invoice_stock(uuid) from public,anon;
grant execute on function public.sync_sales_invoice_stock(uuid) to authenticated;

-- Historical active invoices were backfilled exactly once on production.
-- Do not repeat a raw stock subtraction; the ledger records those quantities.
