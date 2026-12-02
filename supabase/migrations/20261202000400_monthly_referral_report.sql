-- ============================================================================
-- Paqt — monthly partner report
--
-- Commissions are paid manually once a month, so the portal now reports one
-- calendar month at a time (UTC) and keeps earlier months available:
--
--   * A sale belongs to the month of its first purchase (`occurred_at`).
--     That is the month it is paid in.
--   * An unpaid signup belongs to the month it signed up (`attributed_at`).
--     Once that person pays, their row moves to the purchase month.
--   * The month list returns each month's totals so an agent can go back and
--     see what was earned earlier.
--
-- This is still tracking only: no payout is executed or marked as paid here.
-- ============================================================================

create or replace function public.paqt_partner_report(
  p_token text,
  p_month text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_agent public.marketing_agents%rowtype;
  v_current text := to_char(now() at time zone 'UTC', 'YYYY-MM');
  v_month text;
  v_start bigint;
  v_end bigint;
  v_signups integer := 0;
  v_converted integer := 0;
  v_paid integer := 0;
  v_revenue bigint := 0;
  v_commission bigint := 0;
  v_currency text;
  v_rows jsonb := '[]'::jsonb;
  v_months jsonb := '[]'::jsonb;
begin
  select * into v_agent
    from public.marketing_agents
   where token_hash = public.paqt_hash_portal_token(p_token)
     and is_active
   limit 1;

  if v_agent.id is null then
    return jsonb_build_object('ok', false, 'reason', 'invalid_token');
  end if;

  v_month := nullif(trim(coalesce(p_month, '')), '');
  if v_month is null or v_month !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' then
    v_month := v_current;
  end if;

  v_start := (extract(epoch from (
    (v_month || '-01')::date::timestamp at time zone 'UTC'
  )) * 1000)::bigint;
  v_end := (extract(epoch from (
    ((v_month || '-01')::date + interval '1 month')::timestamp at time zone 'UTC'
  )) * 1000)::bigint;

  -- Sales in the selected calendar month.
  select
    count(s.id)::integer,
    coalesce(sum(s.amount), 0)::bigint,
    coalesce(sum(public.paqt_commission_amount(s.amount, v_agent.commission_rate)), 0)::bigint,
    (array_agg(s.currency order by s.occurred_at desc) filter (where s.currency is not null))[1]
  into v_paid, v_revenue, v_commission, v_currency
  from public.referral_sales s
  where s.agent_id = v_agent.id
    and s.occurred_at >= v_start
    and s.occurred_at < v_end;

  -- Signups attributed in the selected month.
  select count(*)::integer
  into v_signups
  from public.referrals r
  where r.agent_id = v_agent.id
    and r.attributed_at >= v_start
    and r.attributed_at < v_end;

  -- Of those signups, how many have paid by now (cohort conversion).
  select count(*)::integer
  into v_converted
  from public.referrals r
  where r.agent_id = v_agent.id
    and r.attributed_at >= v_start
    and r.attributed_at < v_end
    and exists (
      select 1 from public.referral_sales s where s.referral_id = r.id
    );

  -- Paid rows belong to the purchase month; unpaid rows to the signup month.
  -- That way every customer appears in exactly one month's table.
  select coalesce(jsonb_agg(row_data order by sort_at desc), '[]'::jsonb)
  into v_rows
  from (
    select
      s.occurred_at as sort_at,
      jsonb_build_object(
        'masked_email', public.paqt_mask_email(u.email),
        'signed_up_at', r.attributed_at,
        'plan_name', s.plan_name,
        'amount', s.amount,
        'currency', s.currency,
        'commission', public.paqt_commission_amount(s.amount, v_agent.commission_rate),
        'purchased_at', s.occurred_at,
        'status', 'paid'
      ) as row_data
    from public.referral_sales s
    join public.referrals r on r.id = s.referral_id
    left join auth.users u on u.id = r.user_id
    where s.agent_id = v_agent.id
      and s.occurred_at >= v_start
      and s.occurred_at < v_end

    union all

    select
      r.attributed_at as sort_at,
      jsonb_build_object(
        'masked_email', public.paqt_mask_email(u.email),
        'signed_up_at', r.attributed_at,
        'plan_name', null,
        'amount', null,
        'currency', null,
        'commission', null,
        'purchased_at', null,
        'status', 'signed_up'
      ) as row_data
    from public.referrals r
    left join auth.users u on u.id = r.user_id
    where r.agent_id = v_agent.id
      and r.attributed_at >= v_start
      and r.attributed_at < v_end
      and not exists (
        select 1 from public.referral_sales s where s.referral_id = r.id
      )
  ) rows;

  -- Every month that has a signup or a sale, plus the current month. The
  -- totals let the portal show a month picker without extra round trips.
  select coalesce(jsonb_agg(jsonb_build_object(
    'month', m.month,
    'label', to_char((m.month || '-01')::date, 'FMMonth YYYY'),
    'is_current', m.month = v_current,
    'signups', coalesce(sg.signups, 0),
    'paid_customers', coalesce(sa.paid, 0),
    'first_purchase_revenue', coalesce(sa.revenue, 0),
    'commission', coalesce(sa.commission, 0)
  ) order by m.month desc), '[]'::jsonb)
  into v_months
  from (
    select distinct to_char(
      to_timestamp(r.attributed_at::double precision / 1000.0) at time zone 'UTC',
      'YYYY-MM'
    ) as month
    from public.referrals r
    where r.agent_id = v_agent.id

    union

    select distinct to_char(
      to_timestamp(s.occurred_at::double precision / 1000.0) at time zone 'UTC',
      'YYYY-MM'
    )
    from public.referral_sales s
    where s.agent_id = v_agent.id

    union

    select v_current

    union

    select v_month
  ) m
  left join (
    select
      to_char(to_timestamp(r.attributed_at::double precision / 1000.0) at time zone 'UTC', 'YYYY-MM') as month,
      count(*)::integer as signups
    from public.referrals r
    where r.agent_id = v_agent.id
    group by 1
  ) sg on sg.month = m.month
  left join (
    select
      to_char(to_timestamp(s.occurred_at::double precision / 1000.0) at time zone 'UTC', 'YYYY-MM') as month,
      count(*)::integer as paid,
      coalesce(sum(s.amount), 0)::bigint as revenue,
      coalesce(sum(public.paqt_commission_amount(s.amount, v_agent.commission_rate)), 0)::bigint as commission
    from public.referral_sales s
    where s.agent_id = v_agent.id
    group by 1
  ) sa on sa.month = m.month;

  return jsonb_build_object(
    'ok', true,
    'agent', jsonb_build_object(
      'code', v_agent.code,
      'name', v_agent.name,
      'commission_rate', v_agent.commission_rate
    ),
    'period', jsonb_build_object(
      'month', v_month,
      'label', to_char((v_month || '-01')::date, 'FMMonth YYYY'),
      'is_current', v_month = v_current,
      'starts_at', v_start,
      'ends_at', v_end,
      'available_months', v_months
    ),
    'generated_at', (extract(epoch from clock_timestamp()) * 1000)::bigint,
    'summary', jsonb_build_object(
      'signups', v_signups,
      'paid_customers', v_paid,
      'first_purchase_revenue', v_revenue,
      'commission', v_commission,
      'commission_rate', v_agent.commission_rate,
      'currency', v_currency,
      'conversion_rate', case
        when v_signups = 0 then 0
        else round((v_converted::numeric / v_signups::numeric) * 100, 1)
      end
    ),
    'referrals', v_rows
  );
end;
$$;

revoke all on function public.paqt_partner_report(text, text) from public, anon, authenticated;
grant execute on function public.paqt_partner_report(text, text) to service_role;

-- Replace the old one-argument version so callers cannot accidentally get an
-- all-time (or ambiguous) report instead of a month.
drop function if exists public.paqt_partner_report(text);

notify pgrst, 'reload schema';
