-- ============================================================================
-- Paqt — marketing referral tracking
--
-- Three tables, one per thing the business needs to be able to answer:
--
--   marketing_agents  who a link belongs to (and its revocable portal token)
--   referrals         which user first arrived through which agent, once
--   referral_sales    the FIRST paid subscription of that referred user, once
--
-- Attribution is first-touch and decided at signup: the browser stores the first
-- agent code it sees, `signUp` forwards it in user metadata, and the trigger on
-- `auth.users` writes the immutable referral row. A referred user can therefore
-- never be re-attributed by later clicking another agent's link, and an existing
-- user is never attributed retroactively.
--
-- A sale is recorded only for the first successful purchase inside the 60-day
-- window measured from the ORIGINAL click. Renewals/upgrades hit the unique
-- constraint on `referral_sales.referral_id` and are ignored. There is no refund
-- handling here by design: Paqt has no refund flow, and a cancellation does not
-- undo a sale that happened.
--
-- Agents never touch these tables. They receive a per-agent portal link whose
-- token is stored only as a SHA-256 hash, and the server calls
-- `paqt_partner_report` with the service role to return that agent's masked,
-- read-only aggregate. Full emails, user ids and payment ids are never exposed.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- marketing_agents
-- ---------------------------------------------------------------------------
create table if not exists public.marketing_agents (
  id uuid primary key default gen_random_uuid(),
  code text not null,
  name text not null,
  email text,
  -- Only the hash is stored. The raw token is returned once by
  -- paqt_create_marketing_agent and can never be recovered from this table.
  token_hash text not null,
  is_active boolean not null default true,
  created_at bigint not null default 0,
  updated_at bigint not null default 0,
  constraint marketing_agents_code_lowercase check (code = lower(code)),
  constraint marketing_agents_code_format check (code ~ '^[a-z0-9][a-z0-9_-]{1,39}$')
);

create unique index if not exists marketing_agents_code_unique
  on public.marketing_agents (lower(code));
create unique index if not exists marketing_agents_token_unique
  on public.marketing_agents (token_hash);

comment on table public.marketing_agents is
  'Marketing agents/affiliates. Portal tokens are stored only as SHA-256 hashes.';

-- ---------------------------------------------------------------------------
-- referrals — one immutable first-touch row per signed-up user.
-- ---------------------------------------------------------------------------
create table if not exists public.referrals (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  agent_id uuid not null references public.marketing_agents (id) on delete restrict,
  code text not null,
  source text,
  -- When the link was first seen (ms epoch). The 60-day window starts here.
  clicked_at bigint not null,
  -- When the signup occurred (ms epoch).
  attributed_at bigint not null,
  expires_at bigint not null,
  created_at bigint not null default 0,
  constraint referrals_one_per_user unique (user_id)
);

create index if not exists referrals_agent_time_idx
  on public.referrals (agent_id, attributed_at desc);

comment on table public.referrals is
  'First-touch attribution: at most one agent per user, written at signup and never rewritten.';

-- ---------------------------------------------------------------------------
-- referral_sales — the first paid subscription only.
-- ---------------------------------------------------------------------------
create table if not exists public.referral_sales (
  id uuid primary key default gen_random_uuid(),
  referral_id uuid not null references public.referrals (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  agent_id uuid not null references public.marketing_agents (id) on delete restrict,
  provider text not null default 'polar',
  provider_order_id text not null,
  plan_id text references public.plans (id) on delete set null,
  plan_name text,
  amount bigint,
  currency text,
  -- Kept for forward compatibility and audit. No refund flow writes to it today.
  status text not null default 'paid',
  occurred_at bigint not null,
  created_at bigint not null default 0,
  constraint referral_sales_first_only unique (referral_id),
  constraint referral_sales_order_unique unique (provider, provider_order_id),
  constraint referral_sales_status_check check (status in ('paid'))
);

create index if not exists referral_sales_agent_time_idx
  on public.referral_sales (agent_id, occurred_at desc);

comment on table public.referral_sales is
  'First successful subscription purchase per referred user. Renewals cannot insert a second row.';

-- ---------------------------------------------------------------------------
-- Privilege hardening: service role only, deny-by-default for browsers.
-- ---------------------------------------------------------------------------
alter table public.marketing_agents enable row level security;
alter table public.referrals enable row level security;
alter table public.referral_sales enable row level security;

revoke all on public.marketing_agents from anon, authenticated;
revoke all on public.referrals from anon, authenticated;
revoke all on public.referral_sales from anon, authenticated;

grant all on public.marketing_agents to service_role;
grant all on public.referrals to service_role;
grant all on public.referral_sales to service_role;

-- ---------------------------------------------------------------------------
-- Small helpers.
-- ---------------------------------------------------------------------------

-- Never expose more than the first character of an email local part.
create or replace function public.paqt_mask_email(p_email text)
returns text
language sql
immutable
as $$
  select case
    when p_email is null or position('@' in p_email) = 0 then null
    else left(p_email, 1) || '***' || substring(p_email from position('@' in p_email))
  end;
$$;

-- Token material is generated without extensions: two UUIDs stripped of their
-- dashes give 64 hex characters (256 bits). Hashing uses PostgreSQL's built-in
-- `sha256`, so this works on a stock Supabase database.
create or replace function public.paqt_hash_portal_token(p_token text)
returns text
language sql
immutable
as $$
  select encode(sha256(convert_to(coalesce(p_token, ''), 'UTF8')), 'hex');
$$;

-- ---------------------------------------------------------------------------
-- Claim a referral at signup.
--
-- Safe to call more than once: `referrals_one_per_user` keeps the first touch,
-- so a replayed auth trigger or a second link click changes nothing.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_claim_referral_for_user(
  p_user uuid,
  p_code text,
  p_clicked_at bigint default null,
  p_source text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_code text := lower(trim(coalesce(p_code, '')));
  v_clicked bigint := coalesce(p_clicked_at, v_now);
  v_agent public.marketing_agents%rowtype;
  v_referral_id uuid;
  v_expires bigint;
begin
  if p_user is null or v_code = '' then
    return jsonb_build_object('ok', false, 'reason', 'missing_input');
  end if;

  -- A browser clock far in the future must not extend the window forever.
  if v_clicked > v_now + 300000 then
    v_clicked := v_now;
  end if;

  if v_clicked < v_now - (60::bigint * 24 * 60 * 60 * 1000) then
    return jsonb_build_object('ok', false, 'reason', 'window_expired');
  end if;

  select * into v_agent
    from public.marketing_agents
   where lower(code) = v_code
     and is_active
   limit 1;

  if v_agent.id is null then
    return jsonb_build_object('ok', false, 'reason', 'unknown_agent');
  end if;

  v_expires := v_clicked + (60::bigint * 24 * 60 * 60 * 1000);

  insert into public.referrals (
    user_id, agent_id, code, source, clicked_at, attributed_at, expires_at, created_at
  )
  values (
    p_user, v_agent.id, v_agent.code, nullif(trim(coalesce(p_source, '')), ''),
    v_clicked, v_now, v_expires, v_now
  )
  on conflict (user_id) do nothing
  returning id into v_referral_id;

  if v_referral_id is null then
    return jsonb_build_object('ok', true, 'recorded', false, 'reason', 'already_attributed');
  end if;

  return jsonb_build_object(
    'ok', true,
    'recorded', true,
    'referral_id', v_referral_id,
    'agent_code', v_agent.code,
    'expires_at', v_expires
  );
end;
$$;

revoke all on function public.paqt_claim_referral_for_user(uuid, text, bigint, text) from public, anon, authenticated;
grant execute on function public.paqt_claim_referral_for_user(uuid, text, bigint, text) to service_role;

-- ---------------------------------------------------------------------------
-- Auth trigger: metadata attached by `supabase.auth.signUp` is the one write a
-- user cannot forge after the fact, so attribution happens here rather than in a
-- later client call.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_capture_referral_on_signup()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_code text := lower(trim(coalesce(v_meta->>'ref_code', '')));
  v_clicked bigint;
begin
  if v_code = '' then
    return new;
  end if;

  begin
    v_clicked := nullif(v_meta->>'ref_at', '')::bigint;
  exception when others then
    v_clicked := null;
  end;

  -- Attribution is tracking, never a signup blocker. A malformed click timestamp
  -- or an unexpected database condition must not make auth.users insert fail.
  begin
    perform public.paqt_claim_referral_for_user(
      new.id,
      v_code,
      v_clicked,
      nullif(v_meta->>'ref_source', '')
    );
  exception when others then
    raise warning 'paqt referral attribution failed for user %: %', new.id, sqlerrm;
  end;

  return new;
end;
$$;

drop trigger if exists paqt_capture_referral_on_signup on auth.users;
create trigger paqt_capture_referral_on_signup
  after insert on auth.users
  for each row
  execute function public.paqt_capture_referral_on_signup();

-- ---------------------------------------------------------------------------
-- Record the first paid subscription for a referred user.
--
-- Called by the Polar webhook on `order.paid`. Returns rather than throws when
-- there is nothing to attribute; the webhook must never fail because a payment
-- came from an organic (non-referred) customer.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_record_referral_sale(p_sale jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_user uuid := nullif(p_sale->>'user_id', '')::uuid;
  v_provider text := coalesce(nullif(trim(p_sale->>'provider'), ''), 'polar');
  v_order text := nullif(trim(p_sale->>'provider_order_id'), '');
  v_product text := nullif(trim(coalesce(p_sale->>'provider_product_id', '')), '');
  v_plan_id text := nullif(trim(coalesce(p_sale->>'plan_id', '')), '');
  v_occurred bigint;
  v_plan_name text;
  v_referral public.referrals%rowtype;
  v_sale_id uuid;
begin
  if v_user is null or v_order is null then
    return jsonb_build_object('ok', false, 'reason', 'missing_input');
  end if;

  v_occurred := coalesce(nullif(p_sale->>'occurred_at', '')::bigint, v_now);

  select * into v_referral
    from public.referrals
   where user_id = v_user
   limit 1;

  if v_referral.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_referral');
  end if;

  -- The window is measured against when the purchase actually happened, not
  -- when the webhook happened to arrive.
  if v_referral.expires_at <= v_occurred then
    return jsonb_build_object('ok', false, 'reason', 'window_expired');
  end if;

  if exists (select 1 from public.referral_sales where referral_id = v_referral.id) then
    return jsonb_build_object('ok', true, 'recorded', false, 'reason', 'already_recorded');
  end if;

  -- The provider identifies the product, not the Paqt plan. Resolve it here so
  -- the portal shows a human plan name without trusting the caller.
  if v_product is not null then
    select pp.plan_id, p.name
      into v_plan_id, v_plan_name
      from public.plan_prices pp
      join public.plans p on p.id = pp.plan_id
     where pp.provider = v_provider
       and pp.provider_product_id = v_product
     limit 1;
  end if;

  if v_plan_id is null then
    v_plan_id := nullif(trim(coalesce(p_sale->>'plan_id', '')), '');
  end if;

  if v_plan_name is null and v_plan_id is not null then
    select p.name into v_plan_name from public.plans p where p.id = v_plan_id;
  end if;

  insert into public.referral_sales (
    referral_id, user_id, agent_id, provider, provider_order_id,
    plan_id, plan_name, amount, currency, status, occurred_at, created_at
  )
  values (
    v_referral.id, v_user, v_referral.agent_id, v_provider, v_order,
    v_plan_id, v_plan_name,
    nullif(p_sale->>'amount', '')::bigint,
    nullif(lower(trim(coalesce(p_sale->>'currency', ''))), ''),
    'paid',
    v_occurred,
    v_now
  )
  on conflict do nothing
  returning id into v_sale_id;

  if v_sale_id is null then
    return jsonb_build_object('ok', true, 'recorded', false, 'reason', 'already_recorded');
  end if;

  return jsonb_build_object(
    'ok', true,
    'recorded', true,
    'sale_id', v_sale_id,
    'agent_code', v_referral.code
  );
end;
$$;

revoke all on function public.paqt_record_referral_sale(jsonb) from public, anon, authenticated;
grant execute on function public.paqt_record_referral_sale(jsonb) to service_role;

-- ---------------------------------------------------------------------------
-- Per-agent portal report. The token IS the credential; an unknown or rotated
-- token returns the same shape as an inactive agent, so the caller cannot probe
-- which codes exist.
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
    (array_agg(s.currency order by s.occurred_at desc) filter (where s.currency is not null))[1]
  into v_signups, v_paid, v_revenue, v_currency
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
    'agent', jsonb_build_object('code', v_agent.code, 'name', v_agent.name),
    'generated_at', (extract(epoch from clock_timestamp()) * 1000)::bigint,
    'summary', jsonb_build_object(
      'signups', v_signups,
      'paid_customers', v_paid,
      'first_purchase_revenue', v_revenue,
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
-- Admin helpers (run in the Supabase SQL editor).
-- ---------------------------------------------------------------------------

-- Creates the agent and returns its portal link exactly once. Copy the link
-- before dismissing the result; only the hash is stored.
create or replace function public.paqt_create_marketing_agent(
  p_code text,
  p_name text,
  p_email text default null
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
  v_token text;
  v_agent_id uuid;
begin
  if v_code !~ '^[a-z0-9][a-z0-9_-]{1,39}$' then
    return jsonb_build_object('ok', false, 'reason', 'invalid_code');
  end if;
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'missing_name');
  end if;
  if exists (select 1 from public.marketing_agents where lower(code) = v_code) then
    return jsonb_build_object('ok', false, 'reason', 'code_taken');
  end if;

  v_token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');

  insert into public.marketing_agents (code, name, email, token_hash, is_active, created_at, updated_at)
  values (v_code, v_name, nullif(trim(coalesce(p_email, '')), ''),
          public.paqt_hash_portal_token(v_token), true, v_now, v_now)
  returning id into v_agent_id;

  return jsonb_build_object(
    'ok', true,
    'agent_id', v_agent_id,
    'code', v_code,
    'name', v_name,
    'portal_path', '/partner/' || v_token,
    -- Shown once. This is the only time the raw token exists outside the hash.
    'portal_token', v_token
  );
end;
$$;

revoke all on function public.paqt_create_marketing_agent(text, text, text) from public, anon, authenticated;
grant execute on function public.paqt_create_marketing_agent(text, text, text) to service_role;

-- Revokes the old link and returns a new one. Useful if a link is forwarded or
-- leaked; historical referrals and sales stay attached to the agent.
create or replace function public.paqt_rotate_marketing_agent_token(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_code text := lower(trim(coalesce(p_code, '')));
  v_token text;
  v_agent public.marketing_agents%rowtype;
begin
  select * into v_agent from public.marketing_agents where lower(code) = v_code limit 1;
  if v_agent.id is null then
    return jsonb_build_object('ok', false, 'reason', 'unknown_agent');
  end if;

  v_token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');

  update public.marketing_agents
     set token_hash = public.paqt_hash_portal_token(v_token),
         updated_at = v_now
   where id = v_agent.id;

  return jsonb_build_object(
    'ok', true,
    'agent_id', v_agent.id,
    'code', v_agent.code,
    'portal_path', '/partner/' || v_token,
    'portal_token', v_token
  );
end;
$$;

revoke all on function public.paqt_rotate_marketing_agent_token(text) from public, anon, authenticated;
grant execute on function public.paqt_rotate_marketing_agent_token(text) to service_role;

-- ---------------------------------------------------------------------------
-- Admin read model. Not granted to anon/authenticated: it deliberately contains
-- aggregate revenue per agent, which is not a browser-facing surface.
-- ---------------------------------------------------------------------------
drop view if exists public.marketing_agent_summary;

create view public.marketing_agent_summary as
select
  a.id,
  a.code,
  a.name,
  a.email,
  a.is_active,
  a.created_at,
  count(distinct r.id)::integer as signups,
  count(distinct s.id)::integer as paid_customers,
  coalesce(sum(s.amount), 0)::bigint as first_purchase_revenue
from public.marketing_agents a
left join public.referrals r on r.agent_id = a.id
left join public.referral_sales s on s.referral_id = r.id
group by a.id, a.code, a.name, a.email, a.is_active, a.created_at;

revoke all on public.marketing_agent_summary from anon, authenticated;
grant select on public.marketing_agent_summary to service_role;
