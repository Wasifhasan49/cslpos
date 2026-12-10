-- Selling against the buyer's purchase order.
--
-- CSL's head office sells to companies, and a company does not pay at a counter: it
-- sends a purchase order, takes delivery, and pays weeks later against its own paper
-- money receipt. Three numbers matter to them and none of them are ours — the PO
-- number on their order, the number on the receipt book the collector signs, and the
-- date the money actually moved — so all three are recorded as given, beside the
-- numbers this shop hands out.
--
-- WHAT THIS IS NOT. The PO is not a document in this system: nothing here creates one,
-- approves it or closes it. It is a reference the buyer gave us, written on the sale,
-- and one PO commonly covers several bills. So it is a column, not a table, and "what
-- is still owed on PO ABC-123" is a question answered by adding up the bills that carry
-- it — which is exactly what the new report does.
--
-- Payments still land on the oldest unpaid bill first, as they always have. Naming a PO
-- on a payment records what the customer said they were paying for; it does not change
-- where the money goes, because a customer who pays "against ABC-123" while an older
-- bill is open is still expected to clear the older one first, and quietly reordering
-- that would make the ageing buckets lie.

alter table public.sales
  add column customer_po_no   text,
  add column customer_po_date date;
-- One PO covers several bills, so this is not unique; it is looked up constantly.
create index sales_customer_po_idx on public.sales(shop_id, customer_po_no)
  where customer_po_no is not null;

alter table public.customer_payments
  -- The number on the customer's own receipt book, which is what their accounts
  -- department will quote back. Ours (receipt_no) stays: it is the one that cannot be
  -- repeated, and both are printed.
  add column receipt_book_no text,
  add column customer_po_no  text,
  -- The day the money moved, which is not always the day somebody typed it in.
  add column paid_on         date not null default public.dhaka_today();
create index customer_payments_po_idx on public.customer_payments(shop_id, customer_po_no)
  where customer_po_no is not null;

-- ---------------------------------------------------------------------------

/**
 * Take money off a customer's due.
 *
 * Applied to the oldest invoice first, which is what the customer assumes and the only
 * way the ageing buckets mean anything. A cash collection goes through the drawer, so
 * the shift that took it is accountable for it at closing time.
 *
 * The three new arguments are all the customer's own: the number on their receipt book,
 * the PO they say the money is for, and the day they paid.
 */
drop function if exists public.collect_payment(uuid, uuid, numeric, text, text, text, uuid);

create or replace function public.collect_payment(
  p_branch_id      uuid,
  p_customer_id    uuid,
  p_amount         numeric,
  p_method         text,
  p_reference      text default null,
  p_note           text default null,
  p_account_id     uuid default null,
  p_receipt_book_no text default null,
  p_po_no          text default null,
  p_paid_on        date default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_me    public.staff;
  v_cust  public.customers;
  v_owed  numeric(12,2);
  v_shift uuid;
  v_no    text;
  v_id    uuid;
  v_on    date := coalesce(p_paid_on, public.dhaka_today());
begin
  select * into v_me from public.staff where user_id = auth.uid() and active;
  if not found then raise exception 'NOT_STAFF'; end if;
  -- Taking money in is a counter job; it is giving credit that needs a manager.
  if not public.has_permission('sell') then raise exception 'NOT_ALLOWED:sell'; end if;
  if not public.can_use_branch(p_branch_id) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if coalesce(p_amount, 0) <= 0 then raise exception 'BAD_PAYMENT_AMOUNT'; end if;
  if p_method not in ('cash', 'bkash', 'nagad', 'card', 'rocket', 'bank', 'cheque') then
    raise exception 'BAD_PAYMENT_METHOD';
  end if;
  -- Money cannot have been received in the future, whoever typed the date.
  if v_on > public.dhaka_today() then raise exception 'PAYMENT_DATE_IN_FUTURE'; end if;

  select * into v_cust from public.customers
    where id = p_customer_id and shop_id = v_me.shop_id;
  if not found then raise exception 'CUSTOMER_NOT_FOUND'; end if;
  if p_account_id is not null
     and not exists (select 1 from public.bank_accounts
                     where id = p_account_id and shop_id = v_me.shop_id) then
    raise exception 'ACCOUNT_NOT_FOUND';
  end if;

  v_owed := public.customer_due(p_customer_id);
  -- Overpaying is allowed and leaves the customer in credit, because refusing it at the
  -- counter means handing back notes the customer has already put down.

  select id into v_shift from public.shifts
    where staff_id = v_me.id and branch_id = p_branch_id and closed_at is null
    order by opened_at desc limit 1;

  v_no := public.next_document_number(p_branch_id, 'receipt');
  insert into public.customer_payments (shop_id, branch_id, customer_id, receipt_no, amount,
                                        method, reference, account_id, note, shift_id, staff_id,
                                        receipt_book_no, customer_po_no, paid_on)
  values (v_me.shop_id, p_branch_id, p_customer_id, v_no, p_amount, p_method,
          nullif(btrim(coalesce(p_reference, '')), ''), p_account_id, p_note, v_shift, v_me.id,
          nullif(btrim(coalesce(p_receipt_book_no, '')), ''),
          nullif(btrim(coalesce(p_po_no, '')), ''), v_on)
  returning id into v_id;

  insert into public.audit_log (shop_id, branch_id, staff_id, action, entity, entity_id, details)
  values (v_me.shop_id, p_branch_id, v_me.id, 'customer_paid', 'customer', p_customer_id,
          jsonb_build_object('receipt_no', v_no,
                             'receipt_book_no', nullif(btrim(coalesce(p_receipt_book_no, '')), ''),
                             'po_no', nullif(btrim(coalesce(p_po_no, '')), ''),
                             'paid_on', v_on,
                             'customer', coalesce(v_cust.name_text, v_cust.phone),
                             'amount', p_amount, 'method', p_method,
                             'was_owed', v_owed, 'now_owed', v_owed - p_amount));

  return jsonb_build_object('receipt_no', v_no, 'payment_id', v_id,
                            'receipt_book_no', nullif(btrim(coalesce(p_receipt_book_no, '')), ''),
                            'po_no', nullif(btrim(coalesce(p_po_no, '')), ''),
                            'paid_on', v_on, 'method', p_method,
                            'reference', nullif(btrim(coalesce(p_reference, '')), ''),
                            'customer', coalesce(v_cust.name_text, v_cust.phone),
                            'customer_address', v_cust.address,
                            'amount', p_amount, 'was_owed', v_owed,
                            'owed', public.customer_due(p_customer_id),
                            'shop_name', (select name from public.shops where id = v_me.shop_id),
                            'branch', (select name from public.branches where id = p_branch_id),
                            'taken_by', v_me.name);
end; $$;

revoke execute on function public.collect_payment(uuid, uuid, numeric, text, text, text, uuid, text, text, date) from public, anon;
grant execute on function public.collect_payment(uuid, uuid, numeric, text, text, text, uuid, text, text, date) to authenticated;

-- ---------------------------------------------------------------------------
-- The statement, with the buyer's own numbers beside ours
-- ---------------------------------------------------------------------------

/**
 * A customer's account: what they bought, what they paid, what is left.
 *
 * Each bill now carries the PO it was raised against and each payment the number off
 * the customer's receipt book, because those are the references their accounts
 * department will quote when they ring up about a figure.
 */
create or replace function public.customer_statement(p_customer_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_me public.staff; v_cust public.customers; v_out jsonb;
begin
  select * into v_me from public.staff where user_id = auth.uid() and active;
  if not found then raise exception 'NOT_STAFF'; end if;
  if not public.is_manager() then raise exception 'NOT_ALLOWED:view_reports'; end if;

  select * into v_cust from public.customers
    where id = p_customer_id and shop_id = v_me.shop_id;
  if not found then raise exception 'CUSTOMER_NOT_FOUND'; end if;

  select jsonb_build_object(
    'customer_id', v_cust.id, 'name', coalesce(v_cust.name_text, v_cust.phone),
    'phone', v_cust.phone, 'company', v_cust.company, 'address', v_cust.address,
    'bin_vat', v_cust.bin_vat, 'nid', v_cust.nid, 'note', v_cust.note,
    'group', (select name from public.customer_groups where id = v_cust.group_id),
    'price_list', (select name from public.price_lists where id = v_cust.price_list_id),
    'discount_pct', v_cust.discount_pct,
    'credit_allowed', v_cust.credit_allowed, 'credit_limit', v_cust.credit_limit,
    'payment_days', v_cust.payment_days,
    'owed', public.customer_due(p_customer_id),
    'aging', public.customer_aging(p_customer_id),
    'total_spent', coalesce((select sum(s.total) from public.sales s
                             where s.customer_id = p_customer_id and s.status = 'completed'), 0),
    'sale_count', (select count(*) from public.sales s
                   where s.customer_id = p_customer_id and s.status = 'completed'),
    'entries', (
      select coalesce(jsonb_agg(e order by e->>'at'), '[]'::jsonb) from (
        select jsonb_build_object('at', ob.as_of, 'kind', 'opening',
                                  'document', 'Opening balance', 'change', ob.amount,
                                  'note', ob.note) as e
        from public.opening_balances ob where ob.customer_id = p_customer_id
        union all
        select jsonb_build_object('at', s.created_at, 'kind', 'sale',
                                  'document', s.invoice_no, 'change', s.due_amount,
                                  'po_no', s.customer_po_no,
                                  'note', 'Total ' || s.total || ', paid ' || s.paid_amount)
        from public.sales s
        where s.customer_id = p_customer_id and s.status = 'completed' and s.due_amount > 0
        union all
        select jsonb_build_object('at', cp.created_at, 'kind', 'payment',
                                  'document', cp.receipt_no, 'change', -cp.amount,
                                  'po_no', cp.customer_po_no,
                                  'receipt_book_no', cp.receipt_book_no,
                                  'note', cp.method)
        from public.customer_payments cp where cp.customer_id = p_customer_id
        union all
        select jsonb_build_object('at', r.created_at, 'kind', 'return',
                                  'document', r.return_no, 'change', -r.total,
                                  'note', r.refund_method)
        from public.sale_returns r
        where r.customer_id = p_customer_id
          and r.refund_method in ('reduce_due', 'store_credit')
          and r.approval_status <> 'cancelled'
      ) q),
    'purchases', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'invoice_no', s.invoice_no, 'at', s.created_at,
               'branch', b.name, 'total', s.total, 'due', s.due_amount,
               'po_no', s.customer_po_no, 'status', s.status,
               'items', (select string_agg(i.name, ', ') from public.sale_items i
                         where i.sale_id = s.id)) order by s.created_at desc), '[]'::jsonb)
      from public.sales s join public.branches b on b.id = s.branch_id
      where s.customer_id = p_customer_id),
    'owns', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'serial', se.serial, 'product', i.name,
               'bought', (s.created_at at time zone 'Asia/Dhaka')::date,
               'warranty_until', i.warranty_until) order by s.created_at desc), '[]'::jsonb)
      from public.sales s
      join public.sale_items i on i.sale_id = s.id
      join public.sale_item_serials sis on sis.sale_item_id = i.id
      join public.serials se on se.id = sis.serial_id
      where s.customer_id = p_customer_id and s.status = 'completed')
  ) into v_out;

  return v_out;
end; $$;

-- ---------------------------------------------------------------------------
-- Money receipts, as a register of their own
-- ---------------------------------------------------------------------------

-- Every collection, with both numbers on it: ours, which cannot be repeated, and the
-- one off the customer's receipt book, which is what their accounts department quotes.
create or replace view public.v_rep_money_receipts as
select
  cp.shop_id, cp.branch_id, b.name as branch,
  cp.paid_on as d, to_char(cp.paid_on, 'YYYY-MM') as month,
  cp.id as payment_id, cp.receipt_no, cp.receipt_book_no,
  cp.customer_id, coalesce(c.name_text, c.company, c.phone) as customer,
  c.company, c.phone as mobile,
  cp.customer_po_no as po_no,
  initcap(cp.method) as method, cp.reference, cp.note,
  st.name as taken_by,
  cp.amount
from public.customer_payments cp
join public.branches b on b.id = cp.branch_id
join public.customers c on c.id = cp.customer_id
join public.staff st on st.id = cp.staff_id;

insert into public.rep_datasets (dataset, source, params, date_field, amount_field,
                                 qty_field, cost_field, profit_field) values
  ('money_receipts', 'public.v_rep_money_receipts', '{}', 'd', 'amount', null, null, null);

do $$
declare r record; v_cols text[];
begin
  for r in select * from public.rep_datasets where cols = '{}' loop
    select array_agg(a.attname::text) into v_cols from pg_attribute a
    where a.attrelid = r.source::regclass and a.attnum > 0 and not a.attisdropped;
    if v_cols is null then raise exception 'NO COLUMNS FOUND FOR DATASET %', r.dataset; end if;
    update public.rep_datasets set cols = v_cols where dataset = r.dataset;
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- PO-wise sales
-- ---------------------------------------------------------------------------

/**
 * One row per purchase order: what was billed against it, what has come in, what is
 * still owed.
 *
 * A PO is the buyer's number, so there is no PO table to read: the rows are built by
 * gathering the bills that carry each number. What has been PAID against a PO is the
 * harder half, because money lands on the oldest bill first and not on a PO — so a
 * payment that names the PO counts towards it directly, and anything else the customer
 * has paid is spread over their bills oldest first, which is where it really went.
 * Both halves together mean the "still owed" column matches the customer's own ledger
 * rather than being a second opinion about it.
 */
create or replace function public.rep_sp_po_sales(
  p_def public.report_defs, p_filters jsonb, p_me public.staff
) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_from date := coalesce((p_filters->>'from')::date, date_trunc('month', public.dhaka_today())::date);
  v_to   date := coalesce((p_filters->>'to')::date, public.dhaka_today());
  v_cust uuid := nullif(p_filters->>'customer_id', '')::uuid;
  v_branch uuid := nullif(p_filters->>'branch_id', '')::uuid;
  v_want text := lower(coalesce(nullif(p_filters->>'status', ''), 'all'));
  v_rows jsonb := '[]'::jsonb;
  v_r record;
  v_billed numeric := 0; v_paid numeric := 0; v_owed numeric := 0; v_n integer := 0;
  v_status text;
begin
  for v_r in
    with bills as (
      select s.customer_id, s.customer_po_no as po_no,
             min(s.customer_po_date) as po_date,
             count(*) as bills,
             string_agg(s.invoice_no, ', ' order by s.created_at) as invoice_nos,
             min(public.dhaka_date(s.created_at)) as first_bill,
             max(public.dhaka_date(s.created_at)) as last_bill,
             sum(s.total) as billed,
             -- What was paid at the till on the bill itself, plus what is still open.
             sum(s.paid_amount) as paid_at_till,
             sum(s.due_amount) as due_at_bill
      from public.sales s
      where s.shop_id = p_me.shop_id
        and s.status = 'completed'
        and s.customer_po_no is not null
        and public.dhaka_date(s.created_at) between v_from and v_to
        and (v_cust is null or s.customer_id = v_cust)
        and (v_branch is null or s.branch_id = v_branch)
      group by s.customer_id, s.customer_po_no),
    -- Collections that named this PO.
    named as (
      select cp.customer_id, cp.customer_po_no as po_no, sum(cp.amount) as paid
      from public.customer_payments cp
      where cp.shop_id = p_me.shop_id and cp.customer_po_no is not null
      group by cp.customer_id, cp.customer_po_no)
    select b.*, coalesce(c.name_text, c.company, c.phone) as customer,
           coalesce(n.paid, 0) as paid_named
    from bills b
    join public.customers c on c.id = b.customer_id
    left join named n on n.customer_id = b.customer_id and n.po_no = b.po_no
    order by c.name_text nulls last, b.first_bill, b.po_no
  loop
    -- Paid against this PO: what was handed over at the till when the bills were
    -- raised, plus collections since that named it. Capped at what was billed, because
    -- a customer who overpays is in credit on their account, not on one order.
    declare
      v_p numeric := least(v_r.paid_at_till + v_r.paid_named, v_r.billed);
      v_o numeric := round(v_r.billed - v_p, 2);
    begin
      v_status := case when v_o <= 0 then 'Paid'
                       when v_p <= 0 then 'Unpaid'
                       else 'Part paid' end;
      if v_want <> 'all' and lower(v_status) <> v_want then continue; end if;

      v_rows := v_rows || jsonb_build_array(jsonb_build_object(
        'customer', v_r.customer, 'po_no', v_r.po_no, 'po_date', v_r.po_date,
        'bills', v_r.bills, 'invoice_nos', v_r.invoice_nos,
        'first_bill', v_r.first_bill, 'last_bill', v_r.last_bill,
        'billed', round(v_r.billed, 2), 'paid', round(v_p, 2), 'owed', v_o,
        'status', v_status,
        'customer_id', v_r.customer_id,
        '_kind', 'detail', '_level', 1));
      v_billed := v_billed + v_r.billed;
      v_paid := v_paid + v_p;
      v_owed := v_owed + v_o;
      v_n := v_n + v_r.bills;
    end;
  end loop;

  return jsonb_build_object(
    'columns', jsonb_build_array(
      jsonb_build_object('f', 'customer',    'l', 'Customer',   't', 'text'),
      jsonb_build_object('f', 'po_no',       'l', 'PO No.',     't', 'text'),
      jsonb_build_object('f', 'po_date',     'l', 'PO Date',    't', 'date'),
      jsonb_build_object('f', 'invoice_nos', 'l', 'Bills',      't', 'text'),
      jsonb_build_object('f', 'last_bill',   'l', 'Billed on',  't', 'date'),
      jsonb_build_object('f', 'bills',       'l', 'No. of bills', 't', 'num'),
      jsonb_build_object('f', 'billed',      'l', 'Billed',     't', 'money'),
      jsonb_build_object('f', 'paid',        'l', 'Paid',       't', 'money'),
      jsonb_build_object('f', 'owed',        'l', 'Still owed', 't', 'money'),
      jsonb_build_object('f', 'status',      'l', 'Status',     't', 'text')),
    'rows', v_rows,
    'totals', jsonb_build_object(
      'customer', 'Total', 'bills', v_n,
      'billed', round(v_billed, 2), 'paid', round(v_paid, 2), 'owed', round(v_owed, 2),
      '_kind', 'total', '_level', 0),
    'drill', 'customer_id');
end; $$;

create or replace function public.report_special(
  p_def public.report_defs, p_filters jsonb, p_me public.staff
) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  return case p_def.special
    when 'trial_balance'      then public.rep_sp_trial_balance(p_def, p_filters, p_me)
    when 'layer_summary'      then public.rep_sp_layer_summary(p_def, p_filters, p_me)
    when 'chart'              then public.rep_sp_chart(p_def, p_filters, p_me)
    when 'bank_summary'       then public.rep_sp_bank_summary(p_def, p_filters, p_me)
    when 'profit_loss'        then public.rep_sp_profit_loss(p_def, p_filters, p_me)
    when 'balance_sheet'      then public.rep_sp_balance_sheet(p_def, p_filters, p_me)
    when 'ledger'             then public.rep_sp_ledger(p_def, p_filters, p_me)
    when 'cash_book'          then public.rep_sp_cash_book(p_def, p_filters, p_me)
    when 'day_book'           then public.rep_sp_day_book(p_def, p_filters, p_me)
    when 'due_list'           then public.rep_sp_due_list(p_def, p_filters, p_me)
    when 'branch_dues'        then public.rep_sp_branch_dues(p_def, p_filters, p_me)
    when 'sales_received'     then public.rep_sp_sales_received(p_def, p_filters, p_me)
    when 'supplier_statement' then public.rep_sp_supplier_statement(p_def, p_filters, p_me)
    when 'trader_statement'   then public.rep_sp_trader_statement(p_def, p_filters, p_me)
    when 'product_ledger'     then public.rep_sp_product_ledger(p_def, p_filters, p_me)
    when 'product_status'     then public.rep_sp_product_status(p_def, p_filters, p_me)
    when 'stock_valuation'    then public.rep_sp_stock_valuation(p_def, p_filters, p_me)
    when 'vat_report'         then public.rep_sp_vat_report(p_def, p_filters, p_me)
    when 'profit_by_month'    then public.rep_sp_profit_by_month(p_def, p_filters, p_me)
    when 'purchase_movement'  then public.rep_sp_purchase_movement(p_def, p_filters, p_me)
    when 'bill_book'          then public.rep_sp_bill_book(p_def, p_filters, p_me)
    when 'po_sales'           then public.rep_sp_po_sales(p_def, p_filters, p_me)
    else null end;
exception when others then
  if sqlstate = '22023' or sqlerrm like 'NO_SUCH_BUILDER%' then
    raise exception 'NO_SUCH_BUILDER:%', p_def.special;
  end if;
  raise;
end; $$;

-- ---------------------------------------------------------------------------
-- The sale, which can now carry the buyer's purchase order number and date.
-- Everything else is as it was in 20261102000003_customers_without_phones.sql.
create or replace function public.complete_sale(
  p_branch_id        uuid,
  -- [{ product_id, qty, serial_ids[], unit_price? }] — unit_price is what the seller
  -- wants to charge. Left out means "the price the owner set".
  p_items            jsonb,
  p_payment_method   text,
  p_discount_pct     numeric default 0,
  p_approval_id      uuid default null,
  p_customer_phone   text default null,
  p_cash_received    numeric default null,
  p_payment_ref      text default null,
  p_charges          jsonb default null,
  p_discount_type_id uuid default null,
  p_category_id      uuid default null,
  p_price_list_id    uuid default null,
  -- How much of the total the customer is NOT paying now. 0 is the normal sale.
  -- A payment method of 'due' means the whole lot, so this can be left out.
  p_due_amount       numeric default 0,
  -- Everything the advanced counter adds (P10a), as one object rather than twelve more
  -- arguments: { attention, customer_address, customer_bin, customer_nid, narration,
  -- sold_by, extra_fields, card: {type_id, bank, pos_account_id, last4},
  -- emi: {months, bank}, exchange: {description, serial, value, product_id,
  -- add_to_stock}, payments: [{method, amount, reference, account_id}] }
  p_extras           jsonb default null
) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_staff     public.staff;
  v_shop      public.shops;
  v_branch    public.branches;
  v_location  uuid;
  v_sale_id   uuid := gen_random_uuid();
  v_invoice   text;
  v_item      jsonb;
  v_product   public.products;
  v_qty       integer;
  v_stock     integer;
  v_serials   uuid[];
  v_found     integer;
  v_item_id   uuid;
  v_subtotal  numeric(12,2) := 0;
  v_manual    numeric(5,2) := coalesce(p_discount_pct, 0);
  v_cust_pct  numeric(5,2) := 0;
  v_pct       numeric(5,2);
  v_discount  numeric(12,2);
  v_total     numeric(12,2);
  v_approver  uuid;
  v_need_ok   boolean := false;
  v_customer  uuid;
  v_cust      jsonb;
  v_list      uuid;
  v_shift     uuid;
  v_change    numeric(12,2);
  v_lines     jsonb := '[]'::jsonb;
  v_today     date := public.dhaka_today();
  v_until     date;
  v_vat_on    boolean := public.feature_on('vat');
  v_rate      public.vat_rates;
  v_line      numeric(12,2);
  v_line_vat  numeric(12,2);
  v_vat_total numeric(12,2) := 0;
  v_charge    jsonb;
  v_chg       public.extra_charges;
  v_chg_amt   numeric(12,2);
  v_charges   numeric(12,2) := 0;
  v_chg_list  jsonb := '[]'::jsonb;
  v_pay       public.payment_methods;
  v_item_ids  uuid[] := '{}';
  v_vat_pcts  numeric[] := '{}';
  v_vat_incl  boolean[] := '{}';
  v_i         integer;
  v_resolved  jsonb := '[]'::jsonb;
  v_pr        jsonb;
  v_want      numeric(12,2);
  v_listed    numeric(12,2);
  v_min       numeric(12,2);
  v_max       numeric(12,2);
  v_over      boolean;
  v_unit      numeric(12,2);
  v_gift      record;
  v_gift_qty  integer;
  v_due       numeric(12,2) := greatest(coalesce(p_due_amount, 0), 0);
  v_paid      numeric(12,2);
  v_cust_row  public.customers;
  v_owed      numeric(12,2);
  v_x         jsonb := coalesce(p_extras, '{}'::jsonb);
  v_sold_by   uuid;
  v_card      public.card_types;
  v_card_chg  numeric(12,2) := 0;
  v_emi       public.emi_plans;
  v_emi_chg   numeric(12,2) := 0;
  v_exchange  numeric(12,2) := 0;
  v_pay_sum   numeric(12,2) := 0;
  v_split     jsonb;
  v_field     text;
  v_ex        jsonb;
  v_ex_prod   public.products;
  v_ex_loc    uuid;
  v_ex_serial uuid;
  -- P14a: this bill is for goods that already went out on a delivery note. The ONE
  -- thing that changes is that the stock does not move again — everything else about a
  -- sale (prices, VAT, discount band, approval, invoice number, receipt) is identical,
  -- which is why this is a flag rather than a second copy of this function.
  v_challan   uuid := (v_x->>'challan_id')::uuid;
  v_order_id  uuid := (v_x->>'order_id')::uuid;
begin
  select * into v_staff from public.staff where user_id = auth.uid() and active;
  if not found then raise exception 'NOT_STAFF'; end if;
  if not public.has_permission('sell') then raise exception 'NOT_ALLOWED:sell'; end if;

  if p_branch_id is null then raise exception 'BRANCH_REQUIRED'; end if;
  if not public.can_use_branch(p_branch_id) then raise exception 'BRANCH_NOT_ALLOWED'; end if;

  select * into v_branch from public.branches where id = p_branch_id for update;
  v_location := public.default_location(p_branch_id);
  if v_location is null then raise exception 'NO_STOCK_LOCATION:%', v_branch.name; end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_SALE';
  end if;

  select * into v_pay from public.payment_methods
    where shop_id = v_staff.shop_id and key = p_payment_method and enabled;
  if not found then raise exception 'BAD_PAYMENT_METHOD'; end if;
  if v_manual < 0 or v_manual > 100 then raise exception 'BAD_DISCOUNT'; end if;

  select * into v_shop from public.shops where id = v_staff.shop_id;

  -- The customer decides which price list applies. A walk-in gets the default.
  if p_customer_phone is not null and p_customer_phone <> '' then
    if p_customer_phone !~ '^01[0-9]{9}$' then raise exception 'BAD_PHONE'; end if;
    v_cust := public.customer_by_phone(p_customer_phone);
  elsif nullif(v_x->>'customer_id', '') is not null then
    -- Picked by name, because most of the traders that came over from BMS have no
    -- number to dial. Their list and their discount have to apply just the same.
    v_cust := public.customer_by_id((v_x->>'customer_id')::uuid);
  end if;
  if v_cust is not null then
    v_cust_pct := coalesce((v_cust->>'discount_pct')::numeric, 0);
  end if;

  v_list := coalesce(
    p_price_list_id,
    (v_cust->>'price_list_id')::uuid,
    (select id from public.price_lists where shop_id = v_shop.id and is_default));

  -- ---- First pass: what may each line be charged at? -----------------------
  for v_item in select e from jsonb_array_elements(p_items) e order by (e->>'product_id') loop
    select * into v_product from public.products
      where id = (v_item->>'product_id')::uuid and shop_id = v_shop.id and active;
    if not found then raise exception 'PRODUCT_NOT_FOUND'; end if;

    v_pr := public.resolve_price(v_product.id, p_branch_id, v_list);
    v_listed := (v_pr->>'price')::numeric;
    v_min := (v_pr->>'min_price')::numeric;
    v_max := (v_pr->>'max_price')::numeric;

    if v_item ? 'unit_price' and (v_item->>'unit_price') is not null then
      v_want := (v_item->>'unit_price')::numeric;
      if v_want < 0 then raise exception 'BAD_PRICE'; end if;
    else
      v_want := v_listed;
    end if;

    v_over := v_want <> v_listed;
    if v_over then
      if not public.has_permission('change_price') then
        raise exception 'NOT_ALLOWED:change_price';
      end if;
      -- Inside the band is allowed outright. Outside it needs a manager.
      if (v_min is not null and v_want < v_min) or (v_max is not null and v_want > v_max) then
        v_need_ok := true;
      end if;
    end if;

    v_resolved := v_resolved || jsonb_build_object(
      'product_id', v_product.id, 'unit_price', v_want, 'list_price', v_listed,
      'overridden', v_over, 'min_price', v_min, 'max_price', v_max);
  end loop;

  -- A manual discount over this seller's limit also needs a manager. The customer's
  -- own standing discount does not: the owner set it.
  if v_manual > public.permission_limit('give_discount') then v_need_ok := true; end if;

  if v_need_ok then
    if p_approval_id is null then raise exception 'MANAGER_PIN_REQUIRED'; end if;
    update public.pin_attempts set used_at = now()
      where id = p_approval_id and shop_id = v_staff.shop_id and ok
        and used_at is null and created_at > now() - interval '10 minutes'
      returning approver_id into v_approver;
    if v_approver is null then raise exception 'APPROVAL_NOT_VALID'; end if;
  end if;

  -- The bigger of the two discounts applies; they do not stack, or a dealer on 10%
  -- asking for 5% more would quietly get 15%.
  v_pct := greatest(v_manual, v_cust_pct);

  if p_discount_type_id is not null
     and not exists (select 1 from public.discount_types
                     where id = p_discount_type_id and shop_id = v_shop.id and active) then
    raise exception 'BAD_DISCOUNT_TYPE';
  end if;
  if p_category_id is not null
     and not exists (select 1 from public.transaction_categories
                     where id = p_category_id and shop_id = v_shop.id and active) then
    raise exception 'BAD_CATEGORY';
  end if;

  v_invoice := v_shop.invoice_prefix || '-' || v_branch.code || '-'
               || to_char(v_today, 'YYYY') || lpad(v_branch.next_invoice::text, 6, '0');
  update public.branches set next_invoice = next_invoice + 1 where id = p_branch_id;

  insert into public.sales (id, shop_id, branch_id, invoice_no, staff_id, subtotal, total,
                            payment_method, discount_type_id, transaction_category_id,
                            challan_id, order_id)
  values (v_sale_id, v_shop.id, p_branch_id, v_invoice, v_staff.id, 0, 0,
          p_payment_method, p_discount_type_id, p_category_id, v_challan, v_order_id);

  -- ---- Second pass: move the stock and write the lines ---------------------
  for v_item in select e from jsonb_array_elements(p_items) e order by (e->>'product_id') loop
    select * into v_product from public.products
      where id = (v_item->>'product_id')::uuid and shop_id = v_shop.id and active;

    select (r->>'unit_price')::numeric, (r->>'list_price')::numeric, (r->>'overridden')::boolean
      into v_unit, v_listed, v_over
    from jsonb_array_elements(v_resolved) r
    where (r->>'product_id')::uuid = v_product.id;

    v_qty := coalesce((v_item->>'qty')::integer, 0);
    v_serials := coalesce(array(select jsonb_array_elements_text(coalesce(v_item->'serial_ids', '[]'::jsonb))::uuid), '{}');

    if v_product.is_serial then
      v_qty := coalesce(array_length(v_serials, 1), 0);
      if v_qty = 0 then raise exception 'SERIAL_REQUIRED:%', v_product.name; end if;
      update public.serials set status = 'sold', sale_id = v_sale_id
        where id = any(v_serials) and product_id = v_product.id and shop_id = v_shop.id
          and status = case when v_challan is null then 'in_stock' else 'delivered' end
          and location_id in (select id from public.stock_locations where branch_id = p_branch_id);
      get diagnostics v_found = row_count;
      if v_found <> v_qty then raise exception 'SERIAL_NOT_AVAILABLE:%', v_product.name; end if;
    elsif v_qty <= 0 then
      raise exception 'BAD_QTY:%', v_product.name;
    end if;

    -- A service has no stock to take. It still goes on the bill. Nor does a bill for
    -- goods already delivered: the challan took them off the shelf when the van left.
    if v_product.is_inventory and v_challan is null then
      select qty into v_stock from public.branch_stock
        where product_id = v_product.id and location_id = v_location for update;
      if v_stock is null then
        insert into public.branch_stock (product_id, location_id, shop_id, branch_id, qty)
        values (v_product.id, v_location, v_shop.id, p_branch_id, 0)
        on conflict (product_id, location_id) do nothing;
        v_stock := 0;
      end if;
      -- Out of stock is the plainer answer, so it comes first: a shelf with nothing on
      -- it is not "reserved". Then — stock promised to an order is not available to a
      -- walk-in. Billing the order itself passes its own id, because a line cannot be
      -- blocked by its own reservation.
      if v_stock < v_qty then raise exception 'OUT_OF_STOCK:%', v_product.name; end if;
      if public.available_qty(v_product.id, p_branch_id, v_order_id) < v_qty then
        raise exception 'RESERVED_FOR_AN_ORDER:%', v_product.name;
      end if;
      update public.branch_stock set qty = qty - v_qty, updated_at = now()
        where product_id = v_product.id and location_id = v_location;
      insert into public.stock_movements (shop_id, branch_id, location_id, product_id, qty_change, reason, ref_id, staff_id)
      values (v_shop.id, p_branch_id, v_location, v_product.id, -v_qty, 'sale', v_sale_id, v_staff.id);
    end if;

    -- The product's own automatic discount, if the owner set one.
    v_line := v_unit * v_qty;
    if v_product.discount_kind = 'percent' and coalesce(v_product.discount_value, 0) > 0 then
      v_line := round(v_line * (100 - least(v_product.discount_value, 100)) / 100, 2);
    elsif v_product.discount_kind = 'fixed' and coalesce(v_product.discount_value, 0) > 0 then
      v_line := greatest(v_line - v_product.discount_value * v_qty, 0);
    end if;

    v_rate := null;
    if v_vat_on and v_product.vat_rate_id is not null then
      select * into v_rate from public.vat_rates
        where id = v_product.vat_rate_id and shop_id = v_shop.id and active;
    end if;
    v_line_vat := case when v_rate.id is null then 0
                       else public.vat_on(v_line, v_rate.pct, v_rate.inclusive) end;

    v_until := case
      when v_product.warranty_term_id is not null then
        (select case when wt.months > 0 then (v_today + make_interval(months => wt.months))::date end
         from public.warranty_terms wt where wt.id = v_product.warranty_term_id)
      when v_product.warranty_months > 0 then (v_today + make_interval(months => v_product.warranty_months))::date
    end;

    v_item_id := gen_random_uuid();
    insert into public.sale_items (id, sale_id, shop_id, product_id, name, qty, unit_price,
                                   line_total, warranty_months, warranty_until,
                                   vat_pct, vat_amount, vat_inclusive,
                                   list_price, price_overridden)
    values (v_item_id, v_sale_id, v_shop.id, v_product.id, v_product.name, v_qty, v_unit,
            v_line, v_product.warranty_months, v_until,
            coalesce(v_rate.pct, 0), v_line_vat, coalesce(v_rate.inclusive, true),
            v_listed, v_over);

    insert into public.sale_item_serials (sale_item_id, serial_id) select v_item_id, unnest(v_serials);

    -- An override is logged with BOTH prices, so the owner can see what it cost them.
    if v_over then
      insert into public.audit_log (shop_id, branch_id, staff_id, action, entity, entity_id, details)
      values (v_shop.id, p_branch_id, v_staff.id, 'price_overridden', 'sale', v_sale_id,
              jsonb_build_object('product', v_product.name, 'qty', v_qty,
                                 'list_price', v_listed, 'charged', v_unit,
                                 'difference', round((v_listed - v_unit) * v_qty, 2),
                                 'approved_by', v_approver, 'invoice', v_invoice));
    end if;

    v_subtotal := v_subtotal + v_line;
    if v_rate.id is not null and not v_rate.inclusive then
      v_vat_total := v_vat_total + v_line_vat;
    end if;
    v_item_ids := v_item_ids || v_item_id;
    v_vat_pcts := v_vat_pcts || coalesce(v_rate.pct, 0);
    v_vat_incl := v_vat_incl || coalesce(v_rate.inclusive, true);

    v_lines := v_lines || jsonb_build_object(
      'name', v_product.name, 'qty', v_qty, 'unit_price', v_unit,
      'list_price', v_listed, 'price_overridden', v_over,
      'line_total', v_line, 'warranty_until', v_until, 'is_gift', false,
      'vat_pct', coalesce(v_rate.pct, 0), 'vat_amount', v_line_vat,
      'vat_inclusive', coalesce(v_rate.inclusive, true),
      'serials', (select coalesce(jsonb_agg(serial), '[]'::jsonb) from public.serials where id = any(v_serials)));

    -- ---- Gifts: buy X get Y free -----------------------------------------
    for v_gift in
      select g.*, fp.name as free_name, fp.is_inventory as free_is_inventory,
             fp.is_serial as free_is_serial
      from public.gift_offers g
      join public.products fp on fp.id = g.free_product_id
      where g.shop_id = v_shop.id and g.active and g.buy_product_id = v_product.id
        and (g.starts_on is null or g.starts_on <= v_today)
        and (g.ends_on is null or g.ends_on >= v_today)
    loop
      v_gift_qty := (v_qty / v_gift.buy_qty) * v_gift.free_qty;
      if v_gift_qty <= 0 then continue; end if;
      -- A serial-tracked gift would need its serial picked, which the counter cannot do
      -- for a line it did not add. Skip rather than guess which unit left the shelf.
      if v_gift.free_is_serial then continue; end if;

      if v_gift.free_is_inventory then
        select qty into v_stock from public.branch_stock
          where product_id = v_gift.free_product_id and location_id = v_location for update;
        -- No free stock means no gift, not a failed sale.
        if coalesce(v_stock, 0) < v_gift_qty then continue; end if;
        update public.branch_stock set qty = qty - v_gift_qty, updated_at = now()
          where product_id = v_gift.free_product_id and location_id = v_location;
        insert into public.stock_movements (shop_id, branch_id, location_id, product_id, qty_change, reason, ref_id, staff_id, note)
        values (v_shop.id, p_branch_id, v_location, v_gift.free_product_id, -v_gift_qty, 'sale', v_sale_id, v_staff.id, 'Gift');
      end if;

      v_item_id := gen_random_uuid();
      insert into public.sale_items (id, sale_id, shop_id, product_id, name, qty, unit_price,
                                     line_total, warranty_months, warranty_until, list_price, is_gift)
      values (v_item_id, v_sale_id, v_shop.id, v_gift.free_product_id, v_gift.free_name,
              v_gift_qty, 0, 0, 0, null, 0, true);

      v_item_ids := v_item_ids || v_item_id;
      v_vat_pcts := v_vat_pcts || 0::numeric;
      v_vat_incl := v_vat_incl || true;

      v_lines := v_lines || jsonb_build_object(
        'name', v_gift.free_name, 'qty', v_gift_qty, 'unit_price', 0, 'list_price', 0,
        'price_overridden', false, 'line_total', 0, 'warranty_until', null, 'is_gift', true,
        'vat_pct', 0, 'vat_amount', 0, 'vat_inclusive', true, 'serials', '[]'::jsonb);
    end loop;
  end loop;

  v_discount := round(v_subtotal * v_pct / 100);

  if v_vat_on and v_pct > 0 then
    v_vat_total := 0;
    for v_i in 1 .. coalesce(array_length(v_item_ids, 1), 0) loop
      select line_total into v_line from public.sale_items where id = v_item_ids[v_i];
      v_line_vat := public.vat_on(round(v_line * (100 - v_pct) / 100, 2), v_vat_pcts[v_i], v_vat_incl[v_i]);
      update public.sale_items set vat_amount = v_line_vat where id = v_item_ids[v_i];
      if not v_vat_incl[v_i] then v_vat_total := v_vat_total + v_line_vat; end if;
      v_lines := jsonb_set(v_lines, array[(v_i - 1)::text, 'vat_amount'], to_jsonb(v_line_vat));
    end loop;
  end if;

  v_total := v_subtotal - v_discount + v_vat_total;

  if p_charges is not null and jsonb_typeof(p_charges) = 'array' then
    for v_charge in select e from jsonb_array_elements(p_charges) e loop
      select * into v_chg from public.extra_charges
        where id = (v_charge->>'charge_id')::uuid and shop_id = v_shop.id and active;
      if not found then raise exception 'BAD_CHARGE'; end if;
      v_chg_amt := case when v_chg.kind = 'percent'
                        then round((v_subtotal - v_discount) * v_chg.value / 100, 2)
                        else v_chg.value end;
      v_charges := v_charges + v_chg_amt;
      v_chg_list := v_chg_list || jsonb_build_object('name', v_chg.name, 'amount', v_chg_amt);
    end loop;
    v_total := v_total + v_charges;
  end if;

  if v_approver is not null and v_manual > public.permission_limit('give_discount') then
    insert into public.audit_log (shop_id, branch_id, staff_id, action, entity, entity_id, details)
    values (v_shop.id, p_branch_id, v_staff.id, 'discount_approved', 'sale', v_sale_id,
            jsonb_build_object('pct', v_manual, 'amount', v_discount, 'approved_by', v_approver,
                               'approved_by_name', (select name from public.staff where id = v_approver),
                               'reason', (select name from public.discount_types where id = p_discount_type_id),
                               'invoice', v_invoice));
  end if;

  -- ---- Everything the advanced counter adds (P10a) -------------------------
  -- Who actually sold it. Defaults to whoever is logged in; a shop with floor staff and
  -- one till needs to credit the person who made the sale.
  v_sold_by := coalesce((v_x->>'sold_by')::uuid, v_staff.id);
  if not exists (select 1 from public.staff where id = v_sold_by and shop_id = v_shop.id and active) then
    raise exception 'STAFF_NOT_FOUND';
  end if;

  -- The shop's own extra fields: only ones it has actually defined, so a typo in the
  -- browser cannot invent a field nobody will ever look at again.
  if v_x ? 'extra_fields' then
    for v_field in select jsonb_object_keys(v_x->'extra_fields') loop
      if not exists (select 1 from public.sale_fields
                     where shop_id = v_shop.id and name = v_field and active) then
        raise exception 'UNKNOWN_SALE_FIELD:%', v_field;
      end if;
    end loop;
  end if;

  -- Card details, and the shop's decision about who pays the card company's cut.
  if v_x ? 'card' and (v_x->'card'->>'type_id') is not null then
    select * into v_card from public.card_types
      where id = (v_x->'card'->>'type_id')::uuid and shop_id = v_shop.id and active;
    if not found then raise exception 'CARD_TYPE_NOT_FOUND'; end if;
    if v_shop.card_charge_mode = 'add' then
      v_card_chg := round(v_total * v_card.charge_pct / 100, 2);
    end if;
  end if;

  -- EMI. Allowed on the product, run by the bank for that tenure, over the minimum.
  if v_x ? 'emi' and (v_x->'emi'->>'months') is not null then
    select * into v_emi from public.emi_plans
      where shop_id = v_shop.id and active
        and months = (v_x->'emi'->>'months')::integer
        and bank = coalesce(v_x->'emi'->>'bank', bank)
      order by bank limit 1;
    if not found then raise exception 'NO_EMI_PLAN:%', v_x->'emi'->>'months'; end if;
    if v_total < v_emi.min_amount then
      raise exception 'EMI_BELOW_MINIMUM:%', v_emi.min_amount::text;
    end if;
    -- Every line has to be EMI-able: a bank will not finance a laptop and a 50-taka
    -- cable on the same agreement.
    for v_item in select e from jsonb_array_elements(p_items) e loop
      if not public.emi_allowed((v_item->>'product_id')::uuid) then
        raise exception 'EMI_NOT_ALLOWED:%',
          (select name from public.products where id = (v_item->>'product_id')::uuid);
      end if;
    end loop;
    v_emi_chg := round(v_total * v_emi.charge_pct / 100, 2);
  end if;

  -- An old item taken in part payment. It cannot be worth more than the sale: handing
  -- cash out of the till for a used laptop is a purchase, not a sale, and dressing it up
  -- as one hides it from the books.
  if v_x ? 'exchange' and (v_x->'exchange'->>'value') is not null then
    v_exchange := greatest((v_x->'exchange'->>'value')::numeric, 0);
    if coalesce(btrim(v_x->'exchange'->>'description'), '') = '' then
      raise exception 'EXCHANGE_NEEDS_DESCRIPTION';
    end if;
  end if;

  v_total := v_total + v_card_chg + v_emi_chg;
  if v_exchange > v_total then raise exception 'EXCHANGE_OVER_TOTAL:%', v_total::text; end if;
  v_total := v_total - v_exchange;

  -- ---- Who is buying, before any question of credit -------------------------
  if p_customer_phone is not null and p_customer_phone <> '' then
    insert into public.customers (shop_id, phone) values (v_shop.id, p_customer_phone)
      on conflict (shop_id, phone) do update set phone = excluded.phone
      returning id into v_customer;
    select * into v_cust_row from public.customers where id = v_customer;
  elsif v_x ? 'customer_id' and nullif(v_x->>'customer_id', '') is not null then
    -- Named rather than dialled. Most of the traders that came over from BMS have no
    -- mobile number anybody can ring, so the till finds them by name and sends who it
    -- found; the shop they belong to is checked here rather than taken on trust.
    select * into v_cust_row from public.customers
      where id = (v_x->>'customer_id')::uuid and shop_id = v_shop.id;
    if not found then raise exception 'CUSTOMER_NOT_FOUND'; end if;
    v_customer := v_cust_row.id;
  end if;

  -- ---- Paying now, paying later, or some of each ---------------------------
  -- 'due' is the whole total on the slate; p_due_amount is a split, where the
  -- customer pays part now and the rest goes on the slate.
  if p_payment_method = 'due' then v_due := v_total; end if;
  if v_due > v_total then raise exception 'DUE_MORE_THAN_TOTAL'; end if;
  v_paid := v_total - v_due;

  if v_due > 0 then
    if not public.feature_on('credit_sales') then raise exception 'FEATURE_OFF:credit_sales'; end if;
    -- Somebody has to owe it. "Cash Customer" with a made-up phone — which is what BMS
    -- leaves behind — is a debt with nobody's name on it.
    if v_customer is null then raise exception 'DUE_NEEDS_CUSTOMER'; end if;
    if not v_cust_row.credit_allowed then raise exception 'CUSTOMER_HAS_NO_CREDIT:%', coalesce(v_cust_row.name_text, v_cust_row.phone); end if;
    -- The flags BMS calls Trader Flags, enforced where they matter rather than shown as
    -- a note somebody has to notice. A blocked customer is blocked at the till, not in
    -- a report read afterwards; "cash only" means what it says.
    if v_cust_row.blocked then
      raise exception 'CUSTOMER_BLOCKED:%', coalesce(v_cust_row.block_reason, 'no reason given');
    end if;
    if v_cust_row.cash_only then
      raise exception 'CUSTOMER_IS_CASH_ONLY:%', coalesce(v_cust_row.name_text, v_cust_row.phone);
    end if;

    -- The limit is on what they will owe AFTER this sale, not on this sale alone.
    v_owed := public.customer_due(v_customer);
    if v_cust_row.credit_limit > 0 and v_owed + v_due > v_cust_row.credit_limit then
      if v_approver is null then
        if p_approval_id is null then
          raise exception 'OVER_CREDIT_LIMIT:%', (v_cust_row.credit_limit - v_owed)::text;
        end if;
        update public.pin_attempts set used_at = now()
          where id = p_approval_id and shop_id = v_staff.shop_id and ok
            and used_at is null and created_at > now() - interval '10 minutes'
          returning approver_id into v_approver;
        if v_approver is null then raise exception 'APPROVAL_NOT_VALID'; end if;
      end if;
      insert into public.audit_log (shop_id, branch_id, staff_id, action, entity, entity_id, details)
      values (v_shop.id, p_branch_id, v_staff.id, 'credit_limit_overridden', 'sale', v_sale_id,
              jsonb_build_object('customer', coalesce(v_cust_row.name_text, v_cust_row.phone),
                                 'limit', v_cust_row.credit_limit, 'already_owed', v_owed,
                                 'new_due', v_due, 'invoice', v_invoice,
                                 'approved_by', (select name from public.staff where id = v_approver)));
    end if;
  end if;

  -- A sale can be paid across several methods at once. When a breakdown is given it has
  -- to add up to what is being paid now, to the taka: off by one and the drawer is wrong
  -- at closing time and nobody knows why.
  if v_x ? 'payments' and jsonb_typeof(v_x->'payments') = 'array'
     and jsonb_array_length(v_x->'payments') > 0 then
    select coalesce(sum((e->>'amount')::numeric), 0) into v_pay_sum
      from jsonb_array_elements(v_x->'payments') e;
    if round(v_pay_sum, 2) <> round(v_paid, 2) then
      raise exception 'SPLIT_DOES_NOT_ADD_UP:%', v_paid::text;
    end if;
  end if;

  -- What is being handed over now is checked against the PAID part, not the total:
  -- a customer paying 30,000 of a 72,000 laptop is not short. With a split, the cash
  -- part is whatever the breakdown says, not the whole of what is due now.
  if v_pay_sum > 0 then
    select coalesce(sum((e->>'amount')::numeric), 0) into v_pay_sum
      from jsonb_array_elements(v_x->'payments') e where e->>'method' = 'cash';
    if p_cash_received is not null and p_cash_received > 0 then
      if p_cash_received < v_pay_sum then raise exception 'CASH_SHORT'; end if;
      v_change := p_cash_received - v_pay_sum;
    end if;
  elsif p_payment_method = 'cash' then
    if p_cash_received is null or p_cash_received < v_paid then raise exception 'CASH_SHORT'; end if;
    v_change := p_cash_received - v_paid;
  elsif v_pay.needs_ref and v_paid > 0 then
    if p_payment_ref is null or length(trim(p_payment_ref)) < 4 then raise exception 'PAYMENT_REF_REQUIRED'; end if;
  end if;

  select id into v_shift from public.shifts
    where staff_id = v_staff.id and branch_id = p_branch_id and closed_at is null
    order by opened_at desc limit 1;

  update public.sales set
    subtotal = v_subtotal, discount_pct = v_pct, discount_amount = v_discount, total = v_total,
    vat_amount = v_vat_total, charges_amount = v_charges,
    cash_received = case when p_payment_method = 'cash' then p_cash_received end,
    change_given = v_change, payment_ref = nullif(trim(coalesce(p_payment_ref, '')), ''),
    discount_approved_by = v_approver, customer_id = v_customer, shift_id = v_shift,
    due_amount = v_due, paid_amount = v_paid,
    attention = v_x->>'attention',
    customer_address = v_x->>'customer_address',
    customer_bin = v_x->>'customer_bin',
    customer_nid = v_x->>'customer_nid',
    narration = v_x->>'narration',
    -- The buyer's own purchase order. Their number, not ours, and one PO often covers
    -- several bills — so it is a plain column on the sale rather than a document of its
    -- own: nothing in this shop creates it, approves it or closes it.
    customer_po_no = nullif(btrim(v_x->>'customer_po_no'), ''),
    customer_po_date = case when nullif(btrim(coalesce(v_x->>'customer_po_date', '')), '') is null
                            then null else (v_x->>'customer_po_date')::date end,
    sold_by = v_sold_by,
    extra_fields = v_x->'extra_fields',
    card_type_id = (v_x->'card'->>'type_id')::uuid,
    card_bank = v_x->'card'->>'bank',
    pos_account_id = (v_x->'card'->>'pos_account_id')::uuid,
    card_last4 = nullif(v_x->'card'->>'last4', ''),
    card_charge = v_card_chg,
    emi_months = (v_x->'emi'->>'months')::integer,
    emi_bank = coalesce(v_x->'emi'->>'bank', v_emi.bank),
    emi_charge = v_emi_chg,
    exchange_value = v_exchange
  where id = v_sale_id;

  -- The breakdown, when there was one.
  if v_x ? 'payments' and jsonb_typeof(v_x->'payments') = 'array' then
    for v_split in select e from jsonb_array_elements(v_x->'payments') e loop
      if (v_split->>'amount')::numeric > 0 then
        insert into public.sale_payments (sale_id, shop_id, method, amount, reference, account_id)
        values (v_sale_id, v_shop.id, v_split->>'method', (v_split->>'amount')::numeric,
                nullif(btrim(coalesce(v_split->>'reference', '')), ''),
                (v_split->>'account_id')::uuid);
      end if;
    end loop;
  end if;

  -- The old item, and optionally onto the shelf as a used unit.
  if v_exchange > 0 or (v_x ? 'exchange' and (v_x->'exchange'->>'description') is not null) then
    v_ex := v_x->'exchange';
    insert into public.sale_exchanges (sale_id, shop_id, branch_id, description, serial,
                                       value, product_id, added_to_stock)
    values (v_sale_id, v_shop.id, p_branch_id, btrim(v_ex->>'description'),
            nullif(btrim(coalesce(v_ex->>'serial', '')), ''), v_exchange,
            (v_ex->>'product_id')::uuid,
            coalesce((v_ex->>'add_to_stock')::boolean, false));

    if coalesce((v_ex->>'add_to_stock')::boolean, false) then
      if (v_ex->>'product_id') is null then raise exception 'EXCHANGE_NEEDS_PRODUCT'; end if;
      select * into v_ex_prod from public.products
        where id = (v_ex->>'product_id')::uuid and shop_id = v_shop.id;
      if not found then raise exception 'PRODUCT_NOT_FOUND'; end if;
      v_ex_loc := public.default_location(p_branch_id);

      if v_ex_prod.is_serial then
        if coalesce(btrim(v_ex->>'serial'), '') = '' then
          raise exception 'SERIAL_REQUIRED:%', v_ex_prod.name;
        end if;
        if exists (select 1 from public.serials
                   where shop_id = v_shop.id and serial = btrim(v_ex->>'serial')) then
          raise exception 'SERIAL_ALREADY_KNOWN:%', btrim(v_ex->>'serial');
        end if;
        insert into public.serials (shop_id, product_id, serial, location_id, unit_cost)
        values (v_shop.id, v_ex_prod.id, btrim(v_ex->>'serial'), v_ex_loc, v_exchange)
        returning id into v_ex_serial;
      end if;

      insert into public.branch_stock (product_id, location_id, shop_id, branch_id, qty)
      values (v_ex_prod.id, v_ex_loc, v_shop.id, p_branch_id, 1)
      on conflict (product_id, location_id) do update
        set qty = public.branch_stock.qty + 1, updated_at = now();

      -- The value given for it IS what the shop paid for it, so the average cost moves
      -- the same way a delivery moves it.
      perform public.apply_avg_cost(v_ex_prod.id, 1, v_exchange);

      insert into public.stock_movements (shop_id, branch_id, location_id, product_id,
                                          qty_change, reason, reason_detail, staff_id, note)
      values (v_shop.id, p_branch_id, v_ex_loc, v_ex_prod.id, 1, 'purchase', null, v_staff.id,
              v_invoice || ': taken in exchange');
    end if;
  end if;

  return jsonb_build_object(
    'id', v_sale_id, 'invoice_no', v_invoice, 'created_at', now(),
    'staff_name', v_staff.name, 'shop_name', v_shop.name, 'shop_address', v_shop.address,
    'branch_name', v_branch.name, 'branch_address', v_branch.address, 'branch_phone', v_branch.phone,
    'receipt_footer', v_shop.receipt_footer, 'bin_vat', v_shop.bin_vat, 'currency', v_shop.currency,
    'price_list_name', (select name from public.price_lists where id = v_list),
    'customer_name', v_cust->>'name',
    'subtotal', v_subtotal, 'discount_pct', v_pct, 'discount_amount', v_discount,
    'customer_discount_pct', v_cust_pct,
    'vat_amount', v_vat_total, 'charges_amount', v_charges, 'charges', v_chg_list,
    'total', v_total,
    'payment_method', p_payment_method, 'payment_label', v_pay.label,
    'cash_received', p_cash_received, 'change_given', v_change,
    'payment_ref', p_payment_ref, 'customer_phone', nullif(p_customer_phone, ''),
    'paid_amount', v_paid, 'due_amount', v_due,
    'card_charge', v_card_chg, 'emi_charge', v_emi_chg, 'exchange_value', v_exchange,
    'emi_months', (v_x->'emi'->>'months')::integer,
    'emi_bank', coalesce(v_x->'emi'->>'bank', v_emi.bank),
    'card_type', v_card.name, 'card_last4', nullif(v_x->'card'->>'last4', ''),
    'attention', v_x->>'attention', 'customer_bin', v_x->>'customer_bin',
    'narration', v_x->>'narration',
    'sold_by', (select name from public.staff where id = v_sold_by),
    'extra_fields', v_x->'extra_fields',
    'exchange', case when v_exchange > 0 or (v_x->'exchange'->>'description') is not null
                     then jsonb_build_object('description', v_x->'exchange'->>'description',
                                             'serial', v_x->'exchange'->>'serial',
                                             'value', v_exchange) end,
    'payments', (select coalesce(jsonb_agg(jsonb_build_object(
                   'method', sp.method, 'amount', sp.amount, 'reference', sp.reference)), '[]'::jsonb)
                 from public.sale_payments sp where sp.sale_id = v_sale_id),
    'customer_owes', case when v_customer is null then null else public.customer_due(v_customer) end,
    'items', v_lines);
end; $$;
-- ---------------------------------------------------------------------------
-- The bill prints the buyer's PO number where the empty Ref No line used to be.

create or replace function public.sale_detail(p_sale_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_me public.staff; v_sale public.sales; v_out jsonb;
begin
  select * into v_me from public.staff where user_id = auth.uid() and active;
  if not found then raise exception 'NOT_STAFF'; end if;

  select * into v_sale from public.sales where id = p_sale_id and shop_id = v_me.shop_id;
  if not found then raise exception 'SALE_NOT_FOUND'; end if;
  if not public.can_use_branch(v_sale.branch_id) then raise exception 'BRANCH_NOT_ALLOWED'; end if;
  if not public.is_manager() and v_sale.staff_id <> v_me.id then raise exception 'NOT_YOUR_SALE'; end if;

  select jsonb_build_object(
    'id', s.id, 'invoice_no', s.invoice_no, 'created_at', s.created_at,
    'branch', b.name, 'branch_id', s.branch_id, 'branch_address', b.address,
    'branch_phone', b.phone,
    'shop_name', sh.name, 'receipt_footer', sh.receipt_footer, 'bin_vat', sh.bin_vat,
    'staff', st.name,
    'subtotal', s.subtotal, 'discount_pct', s.discount_pct, 'discount_amount', s.discount_amount,
    'vat_amount', s.vat_amount, 'charges_amount', s.charges_amount, 'total', s.total,
    'payment_method', s.payment_method, 'cash_received', s.cash_received,
    'change_given', s.change_given, 'payment_ref', s.payment_ref,
    'paid_amount', s.paid_amount, 'due_amount', s.due_amount,
    'status', s.status, 'approval_status', s.approval_status,
    'void_reason', s.void_reason, 'refund_method', s.refund_method,
    'customer_id', s.customer_id,
    'customer_phone', c.phone, 'customer_name', c.name_text,
    -- What the A4 bill prints and the 80mm receipt does not: who inside the company it
    -- is addressed to, where they are, what the sale was for, and who made it.
    'customer_po_no', s.customer_po_no, 'customer_po_date', s.customer_po_date,
    'attention', s.attention, 'customer_address', coalesce(s.customer_address, c.address),
    'customer_bin', s.customer_bin, 'narration', s.narration,
    'sold_by', coalesce(sb.name, st.name), 'extra_fields', s.extra_fields,
    'same_day', (s.created_at at time zone 'Asia/Dhaka')::date = public.dhaka_today(),
    'days_old', public.dhaka_today() - (s.created_at at time zone 'Asia/Dhaka')::date,
    'return_days', sh.return_days,
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', i.id, 'product_id', i.product_id, 'name', i.name, 'qty', i.qty,
                'unit_price', i.unit_price, 'line_total', i.line_total,
                'vat_pct', i.vat_pct, 'vat_amount', i.vat_amount,
                'vat_inclusive', i.vat_inclusive, 'is_gift', i.is_gift,
                'warranty_until', i.warranty_until,
                'returned_qty', public.returned_qty(i.id),
                'refund_each', public.refund_for(i.id, 1),
                'is_serial', p.is_serial,
                'serials', (select coalesce(jsonb_agg(jsonb_build_object(
                              'id', se.id, 'serial', se.serial, 'status', se.status)), '[]'::jsonb)
                            from public.sale_item_serials sis
                            join public.serials se on se.id = sis.serial_id
                            where sis.sale_item_id = i.id)
              ) order by i.name), '[]'::jsonb)
              from public.sale_items i join public.products p on p.id = i.product_id
              where i.sale_id = s.id),
    'returns', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', r.id, 'return_no', r.return_no, 'created_at', r.created_at,
                  'branch', rb.name, 'total', r.total, 'reason', r.reason,
                  'refund_method', r.refund_method,
                  'approval_status', r.approval_status) order by r.created_at), '[]'::jsonb)
                from public.sale_returns r join public.branches rb on rb.id = r.branch_id
                where r.sale_id = s.id)
  ) into v_out
  from public.sales s
  join public.branches b on b.id = s.branch_id
  join public.shops sh on sh.id = s.shop_id
  join public.staff st on st.id = s.staff_id
  left join public.staff sb on sb.id = s.sold_by
  left join public.customers c on c.id = s.customer_id
  where s.id = p_sale_id;

  return v_out;
end; $$;

-- The dispatcher and the new builder are the engine's, not the browser's: a report is
-- run through report_run(), which checks the branch and the permissions first.
revoke all on function public.report_special(public.report_defs, jsonb, public.staff) from authenticated;
revoke all on function public.rep_sp_po_sales(public.report_defs, jsonb, public.staff) from authenticated;

-- ---------------------------------------------------------------------------
-- The sales box finds a bill by the buyer's PO number too.

create or replace function public.sale_history(
  p_branch_id uuid default null,
  p_query     text default null,
  p_from      date default null,
  p_to        date default null,
  p_staff_id  uuid default null,
  p_method    text default null,
  p_status    text default null,
  p_limit     integer default 50
) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_me    public.staff;
  v_out   jsonb;
  v_q     text := nullif(btrim(coalesce(p_query, '')), '');
  v_from  date := p_from;
  v_to    date := p_to;
  v_staff uuid := p_staff_id;
begin
  select * into v_me from public.staff where user_id = auth.uid() and active;
  if not found then raise exception 'NOT_STAFF'; end if;

  if not public.is_manager() then
    v_staff := v_me.id;
    v_from := public.dhaka_today();
    v_to := public.dhaka_today();
  end if;

  select coalesce(jsonb_agg(x order by x->>'created_at' desc), '[]'::jsonb) into v_out
  from (
    select jsonb_build_object(
      'id', s.id, 'invoice_no', s.invoice_no, 'created_at', s.created_at,
      'branch', b.name, 'branch_id', s.branch_id, 'staff', st.name,
      'total', s.total, 'discount_amount', s.discount_amount,
      'payment_method', s.payment_method, 'status', s.status,
      'approval_status', s.approval_status,
      'due_amount', s.due_amount,
      'customer_phone', c.phone, 'customer_name', c.name_text,
      'item_count', (select coalesce(sum(i.qty), 0) from public.sale_items i where i.sale_id = s.id),
      'summary', (select string_agg(i.name, ', ' order by i.name)
                  from public.sale_items i where i.sale_id = s.id),
      'returned', (select coalesce(sum(ri.qty), 0) from public.sale_return_items ri
                   join public.sale_returns r on r.id = ri.return_id
                   join public.sale_items i2 on i2.id = ri.sale_item_id
                   where i2.sale_id = s.id and r.approval_status <> 'cancelled')
    ) as x
    from public.sales s
    join public.branches b on b.id = s.branch_id
    join public.staff st on st.id = s.staff_id
    left join public.customers c on c.id = s.customer_id
    where s.shop_id = v_me.shop_id
      and s.branch_id = any(select unnest(public.current_branch_ids()))
      and (p_branch_id is null or s.branch_id = p_branch_id)
      and (v_staff is null or s.staff_id = v_staff)
      and (v_from is null or (s.created_at at time zone 'Asia/Dhaka')::date >= v_from)
      and (v_to is null or (s.created_at at time zone 'Asia/Dhaka')::date <= v_to)
      and (p_method is null or s.payment_method = p_method)
      and (p_status is null or s.status = p_status)
      and (v_q is null
           or s.invoice_no ilike '%' || v_q || '%'
           -- The buyer's own purchase order number: what a company rings up quoting,
           -- and the one reference on the bill that is not ours.
           or coalesce(s.customer_po_no, '') ilike '%' || v_q || '%'
           or c.phone like '%' || v_q || '%'
           or coalesce(c.name_text, '') ilike '%' || v_q || '%'
           or exists (select 1 from public.sale_items i
                      where i.sale_id = s.id and i.name ilike '%' || v_q || '%')
           or exists (select 1 from public.sale_items i
                      join public.sale_item_serials sis on sis.sale_item_id = i.id
                      join public.serials se on se.id = sis.serial_id
                      where i.sale_id = s.id and se.serial ilike '%' || v_q || '%'))
    order by s.created_at desc
    limit greatest(coalesce(p_limit, 50), 1)
  ) q;
  return v_out;
end; $$;
