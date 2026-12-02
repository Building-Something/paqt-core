-- ============================================================================
-- Paqt — per-agent commission rates
--
-- Commission is already stored per agent (`marketing_agents.commission_rate`),
-- but the SQL helpers only ever used the 25% default. This migration makes the
-- rate easy to set and read while thinking in percentages:
--
--   select public.paqt_set_marketing_agent_commission('smiti', 10);
--   select public.paqt_set_marketing_agent_commission('smita', 15);
--
-- The column keeps the fractional form (0.10, 0.15) so existing commission
-- maths is unchanged. Helpers accept 0–100 and convert once at the boundary.
--
-- Note: commission is derived from the agent's current rate, not snapshotted
-- per sale. Changing a rate therefore recalculates that agent's reported
-- commission for all of their recorded first purchases, including earlier
-- months. Set the intended rate before paying a month out.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Create an agent with its own commission percentage (default 25%).
-- ---------------------------------------------------------------------------
drop function if exists public.paqt_create_marketing_agent(text, text, text);

create or replace function public.paqt_create_marketing_agent(
  p_code text,
  p_name text,
  p_email text default null,
  p_commission_percent numeric default 25
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_code text := lower(trim(coalesce(p_code, '')));
  v_name text := trim(coalesce(p_name, ''));
  v_percent numeric := coalesce(p_commission_percent, 25);
  v_token text;
  v_agent_id uuid;
begin
  if v_code !~ '^[a-z0-9][a-z0-9_-]{1,39}$' then
    return jsonb_build_object('ok', false, 'reason', 'invalid_code');
  end if;
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'missing_name');
  end if;
  if v_percent < 0 or v_percent > 100 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_commission_percent');
  end if;
  if exists (select 1 from public.marketing_agents where lower(code) = v_code) then
    return jsonb_build_object('ok', false, 'reason', 'code_taken');
  end if;

  v_token := public.paqt_generate_portal_token(v_code);

  insert into public.marketing_agents (
    code, name, email, token_hash, is_active,
    commission_rate, created_at, updated_at
  )
  values (
    v_code, v_name, nullif(trim(coalesce(p_email, '')), ''),
    public.paqt_hash_portal_token(v_token), true,
    round(v_percent, 6) / 100, v_now, v_now
  )
  returning id into v_agent_id;

  return jsonb_build_object(
    'ok', true,
    'agent_id', v_agent_id,
    'code', v_code,
    'name', v_name,
    'commission_percent', v_percent,
    'commission_rate', round(v_percent, 6) / 100,
    'portal_path', '/partner/' || v_token,
    -- Shown once. This is the only time the raw token exists outside the hash.
    'portal_token', v_token
  );
end;
$$;

revoke all on function public.paqt_create_marketing_agent(text, text, text, numeric)
  from public, anon, authenticated;
grant execute on function public.paqt_create_marketing_agent(text, text, text, numeric)
  to service_role;

comment on function public.paqt_create_marketing_agent(text, text, text, numeric) is
  'Creates an agent and returns its portal link once. p_commission_percent is 0–100 (25 = 25%).';

-- ---------------------------------------------------------------------------
-- Change an agent's commission percentage.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_set_marketing_agent_commission(
  p_code text,
  p_commission_percent numeric
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_code text := lower(trim(coalesce(p_code, '')));
  v_percent numeric := round(coalesce(p_commission_percent, -1), 6);
  v_agent public.marketing_agents%rowtype;
begin
  if v_percent < 0 or v_percent > 100 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_commission_percent');
  end if;

  select * into v_agent
    from public.marketing_agents
   where lower(code) = v_code
   limit 1;

  if v_agent.id is null then
    return jsonb_build_object('ok', false, 'reason', 'unknown_agent');
  end if;

  update public.marketing_agents
     set commission_rate = v_percent / 100,
         updated_at = v_now
   where id = v_agent.id;

  return jsonb_build_object(
    'ok', true,
    'code', v_agent.code,
    'name', v_agent.name,
    'commission_percent', v_percent,
    'commission_rate', v_percent / 100
  );
end;
$$;

revoke all on function public.paqt_set_marketing_agent_commission(text, numeric)
  from public, anon, authenticated;
grant execute on function public.paqt_set_marketing_agent_commission(text, numeric)
  to service_role;

comment on function public.paqt_set_marketing_agent_commission(text, numeric) is
  'Sets an agent commission percentage (0–100). Example: 10 for 10%.';

-- ---------------------------------------------------------------------------
-- Admin read model: show the rate in both forms.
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
  )::bigint as commission_owed,
  round(a.commission_rate * 100, 2) as commission_percent
from public.marketing_agents a
left join public.referrals r on r.agent_id = a.id
left join public.referral_sales s on s.referral_id = r.id
group by a.id, a.code, a.name, a.email, a.is_active, a.commission_rate, a.created_at;

revoke all on public.marketing_agent_summary from anon, authenticated;
grant select on public.marketing_agent_summary to service_role;

notify pgrst, 'reload schema';
