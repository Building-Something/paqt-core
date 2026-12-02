-- ============================================================================
-- Paqt — marketing referral commission
--
-- The first migration tracked gross first-purchase revenue. This one turns that
-- revenue into the amount Paqt actually owes an agent:
--
--   25% of the gross amount of a referred user's FIRST paid subscription.
--
-- Rules, all enforced by the data model:
--
--   * Commission is calculated only from `referral_sales`, which already has one
--     row per referred user. Renewals and upgrades therefore earn nothing.
--   * Commission is based on the provider's gross order amount. Payment fees and
--     taxes are not deducted.
--   * Fractional minor units are rounded to the nearest cent.
--   * Cancellation does not remove commission (Paqt has no refund flow).
--   * This is an earnings calculation, not a payout ledger. No money is moved.
--
-- The rate lives on each agent (`commission_rate`), defaulting to 0.25, so a
-- future exception is a data change rather than a schema change.
-- ============================================================================

alter table public.marketing_agents
  add column if not exists commission_rate numeric not null default 0.25;

alter table public.marketing_agents
  drop constraint if exists marketing_agents_commission_rate_check;

alter table public.marketing_agents
  add constraint marketing_agents_commission_rate_check
  check (commission_rate >= 0 and commission_rate <= 1);

comment on column public.marketing_agents.commission_rate is
  'Fraction of the gross first-purchase amount paid as commission. 0.25 = 25%.';

-- ---------------------------------------------------------------------------
-- Nearest-cent commission for one sale.
--
-- Amounts are in minor units, so rounding the numeric result to a whole bigint
-- is exactly rounding to the smallest currency unit. PostgreSQL rounds halves
-- away from zero, which is the expected "nearest cent" behaviour for positive
-- order amounts.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_commission_amount(
  p_amount bigint,
  p_rate numeric
)
returns bigint
language sql
immutable
as $$
  select case
    when p_amount is null then null
    else round(p_amount::numeric * coalesce(p_rate, 0))::bigint
  end;
$$;

revoke all on function public.paqt_commission_amount(bigint, numeric) from public, anon, authenticated;
grant execute on function public.paqt_commission_amount(bigint, numeric) to service_role;

-- ---------------------------------------------------------------------------
-- Portal report: same shape as before, plus commission.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_partner_report(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_agent public.marketing_agents%rowtype;
  v_signups integer := 0;
  v_paid integer := 0;
  v_revenue bigint := 0;
  v_commission bigint := 0;
  v_currency text;
  v_rows jsonb := '[]'::jsonb;
begin
  select * into v_agent
    from public.marketing_agents
   where token_hash = public.paqt_hash_portal_token(p_token)
     and is_active
   limit 1;

  if v_agent.id is null then
    return jsonb_build_object('ok', false, 'reason', 'invalid_token');
  end if;

  select
    count(*)::integer,
    count(s.id)::integer,
    coalesce(sum(s.amount), 0)::bigint,
    coalesce(sum(public.paqt_commission_amount(s.amount, v_agent.commission_rate)), 0)::bigint,
    (array_agg(s.currency order by s.occurred_at desc) filter (where s.currency is not null))[1]
  into v_signups, v_paid, v_revenue, v_commission, v_currency
  from public.referrals r
  left join public.referral_sales s on s.referral_id = r.id
  where r.agent_id = v_agent.id;

  select coalesce(jsonb_agg(row_data order by signed_up_at desc), '[]'::jsonb)
  into v_rows
  from (
    select
      r.attributed_at as signed_up_at,
      jsonb_build_object(
        -- Only a masked address leaves the database. The raw email and the
        -- user id are never part of this payload.
        'masked_email', public.paqt_mask_email(u.email),
        'signed_up_at', r.attributed_at,
        'plan_name', s.plan_name,
        'amount', s.amount,
        'currency', s.currency,
        'commission', public.paqt_commission_amount(s.amount, v_agent.commission_rate),
        'purchased_at', s.occurred_at,
        'status', case when s.id is null then 'signed_up' else 'paid' end
      ) as row_data
    from public.referrals r
    left join public.referral_sales s on s.referral_id = r.id
    left join auth.users u on u.id = r.user_id
    where r.agent_id = v_agent.id
    order by r.attributed_at desc
  ) rows;

  return jsonb_build_object(
    'ok', true,
    'agent', jsonb_build_object(
      'code', v_agent.code,
      'name', v_agent.name,
      'commission_rate', v_agent.commission_rate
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
        else round((v_paid::numeric / v_signups::numeric) * 100, 1)
      end
    ),
    'referrals', v_rows
  );
end;
$$;

revoke all on function public.paqt_partner_report(text) from public, anon, authenticated;
grant execute on function public.paqt_partner_report(text) to service_role;

-- ---------------------------------------------------------------------------
-- Admin read model: revenue plus commission owed, per agent.
-- ---------------------------------------------------------------------------
drop view if exists public.marketing_agent_summary;

create view public.marketing_agent_summary as
select
  a.id,
  a.code,
  a.name,
  a.email,
  a.is_active,
  a.commission_rate,
  a.created_at,
  count(distinct r.id)::integer as signups,
  count(distinct s.id)::integer as paid_customers,
  coalesce(sum(s.amount), 0)::bigint as first_purchase_revenue,
  coalesce(
    sum(public.paqt_commission_amount(s.amount, a.commission_rate)),
    0
  )::bigint as commission_owed
from public.marketing_agents a
left join public.referrals r on r.agent_id = a.id
left join public.referral_sales s on s.referral_id = r.id
group by a.id, a.code, a.name, a.email, a.is_active, a.commission_rate, a.created_at;

revoke all on public.marketing_agent_summary from anon, authenticated;
grant select on public.marketing_agent_summary to service_role;
