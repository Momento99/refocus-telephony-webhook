-- Страница «Накопления» (/admin/budget) падала с «canceling statement due to statement timeout»:
-- она читала зарплату из public.v_payroll_daily, а вьюха считает payroll_daily_canonical(NULL, NULL)
-- за ВСЮ историю и только потом фильтрует по дате (~11 с при лимите authenticated 8 с).
-- То же в budget_period_summary (блок «Чистая прибыль») — через v_payroll_daily_canonical.
--
-- Решение: считать зарплату сразу за нужный период.
--   1) public.budget_payroll_by_branch — сумма net_day по филиалам за период (та же логика,
--      что v_payroll_daily: private.payroll_daily_range = точная копия вьюхи с периодом).
--   2) budget_period_summary — источник зарплаты payroll_daily_canonical(from_dt, to_dt, …)
--      вместо v_payroll_daily_canonical; формула и результат прежние.

BEGIN;

CREATE OR REPLACE FUNCTION public.budget_payroll_by_branch(from_dt date, to_dt date, branch_ids integer[])
RETURNS TABLE(branch_id integer, payroll numeric)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF NOT public._payroll_is_owner_strict_v5() THEN
    RAISE EXCEPTION 'Недостаточно прав' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT r.branch_id::integer, COALESCE(SUM(r.net_day), 0)::numeric
  FROM private.payroll_daily_range(from_dt, to_dt) r
  WHERE r.branch_id = ANY(branch_ids)
  GROUP BY r.branch_id
  ORDER BY r.branch_id;
END;
$function$;

COMMENT ON FUNCTION public.budget_payroll_by_branch(date, date, integer[]) IS
  'Зарплата (net_day как в v_payroll_daily) по филиалам за период — для /admin/budget. Только владелец.';

REVOKE ALL ON FUNCTION public.budget_payroll_by_branch(date, date, integer[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.budget_payroll_by_branch(date, date, integer[]) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.budget_period_summary(from_dt date, to_dt date, branch_ids integer[])
 RETURNS TABLE(revenue numeric, refunds numeric, cogs_total numeric, cogs_frames numeric, cogs_lenses numeric, cogs_cons numeric, opex_total numeric, opex_rent numeric, opex_utilities numeric, opex_tax numeric, opex_manual numeric, opex_daily numeric, payroll_total numeric, master_total numeric, net_profit numeric, master_by_branch jsonb, n_days integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with
  ndays as (select greatest(to_dt - from_dt + 1, 0) as n),
  nbr   as (select coalesce(array_length(branch_ids,1),0) as k),
  rev as (
    select coalesce(sum(p.amount),0) as v
    from payments p join orders o on o.id=p.order_id
    where o.branch_id = any(branch_ids)
      and (p.created_at at time zone 'Asia/Bishkek')::date between from_dt and to_dt
  ),
  refs as (
    select coalesce(sum(r.amount),0) as v
    from refunds r join orders o on o.id=r.order_id
    where o.branch_id = any(branch_ids)
      and (r.created_at at time zone 'Asia/Bishkek')::date between from_dt and to_dt
  ),
  rate_class as (
    select branch_id, amount_per_order,
      case
        when lower(translate(item,'ёЁ','ее')) ~ 'листов|leaflet' then 'leaflet'
        when lower(translate(item,'ёЁ','ее')) ~ 'футляр|пакет|салфет|платоч|тряпоч|премиал|подароч' then 'cons'
        when lower(translate(item,'ёЁ','ее')) ~ 'оправ|frame' then 'frame'
        when lower(translate(item,'ёЁ','ее')) ~ 'линз|lens' then 'lens'
        else 'cons'
      end as cls
    from cogs_per_order_rates where is_active and branch_id = any(branch_ids)
  ),
  branch_rate as (
    select branch_id,
      coalesce(sum(amount_per_order) filter (where cls='frame'),0) as frame_rate,
      coalesce(sum(amount_per_order) filter (where cls='cons'),0)  as cons_rate
    from rate_class group by branch_id
  ),
  ord as (
    select o.id, o.branch_id,
      exists(select 1 from order_items oi where oi.order_id=o.id and oi.item_type='frame') as hf,
      public._order_lens_cogs(o.id) as lens_cogs
    from orders o
    where o.branch_id = any(branch_ids) and o.is_deleted = false
      and (o.created_at at time zone 'Asia/Bishkek')::date between from_dt and to_dt
  ),
  cogs as (
    select
      coalesce(sum(case when ord.hf then coalesce(br.frame_rate,0) else 0 end),0) as frames,
      coalesce(sum(ord.lens_cogs),0) as lenses,
      coalesce(sum(coalesce(br.cons_rate,0)),0) as cons
    from ord left join branch_rate br on br.branch_id=ord.branch_id
  ),
  opx as (
    select
      coalesce(sum(daily_rate) filter (where lower(translate(category,'ёЁ','ее')) ~ '^аренда'),0)  as rent_daily,
      coalesce(sum(daily_rate) filter (where lower(translate(category,'ёЁ','ее')) ~ '^коммунал'),0) as util_daily
    from opex_daily_rates where is_active and branch_id = any(branch_ids)
  ),
  tax_rate as (
    select coalesce(
      (select e.monthly_amount from budget_extra_items e
        where e.is_active and e.key = case when extract(month from to_dt)::int in (1,4,7,10)
                                           then 'tax_branch_quarter' else 'tax_branch_normal' end
        limit 1),
      case when extract(month from to_dt)::int in (1,4,7,10) then 6200 else 4200 end
    ) as tax_monthly
  ),
  opx_manual as (
    select coalesce(sum(e.amount),0) as v from expenses e
    where e.expense_date between from_dt and to_dt and (e.branch_id = any(branch_ids) or e.branch_id is null)
  ),
  master_ids as (select distinct employee_id from master_shift_output),
  pay as (
    -- было: v_payroll_daily_canonical (= вся история) + фильтр по дате; теперь сразу за период
    select vp.branch_id, sum(vp.net_day) as payroll,
      coalesce(sum(vp.net_day) filter (where vp.employee_id in (select employee_id from master_ids)),0) as master_pay
    from public.payroll_daily_canonical(from_dt, to_dt, null::bigint, null::bigint) vp
    where vp.branch_id = any(branch_ids) and vp.day between from_dt and to_dt
    group by vp.branch_id
  ),
  pay_tot as (
    select coalesce(sum(payroll),0) as payroll_total, coalesce(sum(master_pay),0) as master_total,
      coalesce(jsonb_agg(jsonb_build_object('branch_id',branch_id,'master_pay',round(master_pay,2)) order by branch_id)
          filter (where master_pay>0),'[]'::jsonb) as master_by_branch
    from pay
  ),
  calc as (
    select
      rev.v as revenue, refs.v as refunds,
      cogs.frames as cf, cogs.lenses as cl, cogs.cons as cc,
      round(opx.rent_daily * (select n from ndays),2) as rent,
      round(opx.util_daily * (select n from ndays),2) as util,
      round(tax_rate.tax_monthly * (select k from nbr) * (select n from ndays)/30.0,2) as tax,
      opx_manual.v as manual,
      pay_tot.payroll_total, pay_tot.master_total, pay_tot.master_by_branch
    from rev, refs, cogs, opx, tax_rate, opx_manual, pay_tot
  )
  select
    round(revenue,2), round(refunds,2),
    round(cf+cl+cc,2), round(cf,2), round(cl,2), round(cc,2),
    round(rent+util+tax+manual,2), round(rent,2), round(util,2), round(tax,2), round(manual,2),
    round(rent+util,2),
    round(payroll_total,2), round(master_total,2),
    round(revenue - refunds - (cf+cl+cc) - (rent+util+tax+manual) - payroll_total,2),
    master_by_branch, (select n from ndays)
  from calc;
$function$;

COMMIT;
