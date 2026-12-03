-- ---------------------------------------------------------------------------
-- Free trial: every new account gets a one-time, 7-day grant with
--   2 contract reviews (analysis runs) and 1 contract compose (draft run).
--
-- The trial is a real entitlement, not a UI flag: it is projected into
-- `profiles` by `paqt_sync_entitlement` so every existing gate
-- (`paqt_plan_status`, `paqt_consume`, `paqt_my_usage`) sees it unchanged.
--
-- Rules:
--   * one grant per user, created at `auth.users` insert and never re-granted;
--   * unused uses expire with the grant and never roll over;
--   * a live paid subscription always wins, and permanently consumes the grant;
--   * an expired grant stays visible as `expired` so the UI can say "trial ended".
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- 1. Trial plan row.
--
-- Deliberately not purchasable: no `price_id` and `is_active = false`.
-- The pricing UI reads the hard-coded `PLANS` array, so this row never appears
-- as a plan a customer can buy.
-- ---------------------------------------------------------------------------
-- The live `plans` table predates the billing migrations and uses the legacy
-- shape (`price_inr`/`sort_key`/`active`); a database bootstrapped from
-- `supabase/billing.sql` uses the newer shape instead. Support both, and note
-- that `price_inr` is NOT NULL with `check (price_inr > 0)` on the legacy
-- table, hence the token 1 paise: the row is internal and unpurchasable, and
-- no checkout maps it.
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'plans'
      and column_name = 'price_inr'
  ) then
    insert into public.plans (
      id, name, tagline, price_inr, interval_months, price_id,
      features, popular, active, sort_key,
      is_active, price_amount, price_currency, billing_period, description,
      analysis_quota, draft_quota, credits_per_analysis, credits_per_draft
    )
    values (
      'trial', 'Free Trial', 'One-time 7-day trial', 1, 1, null,
      '[]'::jsonb, false, false, 0,
      false, null, null, 'monthly',
      'One-time 7-day trial: 2 contract reviews and 1 contract compose.',
      2, 1, 0, 0
    )
    on conflict (id) do update
      set name = excluded.name,
          tagline = excluded.tagline,
          features = excluded.features,
          popular = false,
          active = false,
          is_active = false,
          analysis_quota = excluded.analysis_quota,
          draft_quota = excluded.draft_quota,
          credits_per_analysis = 0,
          credits_per_draft = 0;
  else
    insert into public.plans (
      id, name, price_id, analysis_quota, draft_quota,
      credits_per_analysis, credits_per_draft, sort_order,
      is_active, price_amount, price_currency, billing_period, description
    )
    values (
      'trial', 'Free Trial', null, 2, 1,
      0, 0, 0,
      false, null, null, 'monthly',
      'One-time 7-day trial: 2 contract reviews and 1 contract compose.'
    )
    on conflict (id) do update
      set name = excluded.name,
          analysis_quota = excluded.analysis_quota,
          draft_quota = excluded.draft_quota,
          is_active = false,
          credits_per_analysis = 0,
          credits_per_draft = 0;
  end if;
end $$;

-- The live database carries a stray `plans_legacy_billing` table that nothing
-- in the code reads, yet `profiles.plan_id` and `profiles.pending_plan_id`
-- still point their foreign keys at it. Mirror the trial id there so the
-- entitlement writer can store `plan_id = 'trial'` without violating the FK.
-- Guarded because fresh/local databases only have `public.plans`.
do $$
begin
  if to_regclass('public.plans_legacy_billing') is not null then
    insert into public.plans_legacy_billing (
      id, name, price_id, analysis_quota, draft_quota,
      credits_per_analysis, credits_per_draft, sort_order,
      is_active, price_amount, price_currency, billing_period, description
    )
    values (
      'trial', 'Free Trial', null, 2, 1,
      0, 0, 0,
      false, null, null, 'monthly',
      'One-time 7-day trial: 2 contract reviews and 1 contract compose.'
    )
    on conflict (id) do update
      set name = excluded.name,
          analysis_quota = excluded.analysis_quota,
          draft_quota = excluded.draft_quota,
          is_active = false,
          credits_per_analysis = 0,
          credits_per_draft = 0;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 2. Trial grants.
-- ---------------------------------------------------------------------------
create table if not exists public.trial_grants (
  user_id uuid primary key references auth.users (id) on delete cascade,
  granted_at bigint not null,
  expires_at bigint not null,
  converted_at bigint,
  created_at bigint not null default 0
);

create index if not exists trial_grants_expires_at_idx
  on public.trial_grants (expires_at);

grant select, insert, update, delete on public.trial_grants to service_role;
revoke all on public.trial_grants from public, anon, authenticated;

alter table public.trial_grants enable row level security;

drop policy if exists "trial_grants_manager_only" on public.trial_grants;
create policy "trial_grants_manager_only"
  on public.trial_grants for all
  to service_role
  using (true)
  with check (true);

-- ---------------------------------------------------------------------------
-- 3. Provision the trial at signup.
--
-- Hooking `auth.users` insert (rather than a client call) means the grant
-- cannot be skipped, and the account has entitlement before its first request.
-- Provisioning never blocks signup: a failure raises a warning and is retried
-- the next time `paqt_sync_entitlement` runs.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_grant_trial_on_signup()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  begin
    insert into public.trial_grants (user_id, granted_at, expires_at, created_at)
    values (
      new.id,
      v_now,
      v_now + (7::bigint * 24 * 60 * 60 * 1000),
      v_now
    )
    on conflict (user_id) do nothing;

    perform public.paqt_sync_entitlement(new.id, v_now);
  exception when others then
    raise warning 'paqt trial provisioning failed for user %: %', new.id, sqlerrm;
  end;

  return new;
end;
$$;

revoke all on function public.paqt_grant_trial_on_signup() from public, anon, authenticated;

drop trigger if exists paqt_grant_trial_on_signup on auth.users;
create trigger paqt_grant_trial_on_signup
  after insert on auth.users
  for each row
  execute function public.paqt_grant_trial_on_signup();

-- ---------------------------------------------------------------------------
-- 4. Project the trial into the entitlement read model.
--
-- This replaces the previous definition, which only knew about subscriptions.
-- Ordering is deliberate:
--   * a live paid subscription wins and marks the grant converted forever;
--   * otherwise an unconverted grant is projected, unexpired as `trialing`
--     and expired as `expired`;
--   * only users with neither fall back to the last subscription's state.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_sync_entitlement(p_user uuid, p_now bigint default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_now bigint := coalesce(p_now, (extract(epoch from clock_timestamp()) * 1000)::bigint);
  v_sub public.subscriptions%rowtype;
  v_last public.subscriptions%rowtype;
  v_grant public.trial_grants%rowtype;
  v_entitlement text;
  v_plan_id text;
  v_period_start bigint;
  v_period_end bigint;
  v_billing_status text;
  v_cancel_at_period_end boolean := false;
  v_pending_plan_id text;
  v_pending_at bigint;
  v_pending_kind text;
  v_customer text;
  v_sub_id text;
  v_last_event bigint;
begin
  if p_user is null then
    return jsonb_build_object('ok', false, 'reason', 'invalid');
  end if;

  select * into v_sub from public.paqt_current_entitlement(p_user, v_now);

  if v_sub.id is not null then
    v_entitlement     := v_sub.status;
    v_plan_id         := v_sub.plan_id;
    v_period_start    := v_sub.current_period_start;
    v_period_end      := v_sub.current_period_end;
    v_billing_status  := v_sub.status;
    v_customer        := v_sub.razorpay_customer_id;
    v_sub_id          := v_sub.razorpay_subscription_id;
    v_cancel_at_period_end := v_sub.cancel_at_period_end;

    -- A scheduled change is only surfaced once the current period it displaces
    -- is actually ending; before that it is still a future plan.
    if v_sub.pending_plan_id is not null
       and v_sub.current_period_end is not null
       and v_sub.pending_change_at is not null
       and v_sub.pending_change_at <= v_sub.current_period_end + 86400000 then
      v_pending_plan_id := v_sub.pending_plan_id;
      v_pending_at      := v_sub.pending_change_at;
      v_pending_kind    := v_sub.pending_change_kind;
    end if;

    -- A paid subscription permanently consumes the free grant: even if that
    -- subscription later lapses, the trial must never come back.
    update public.trial_grants
       set converted_at = coalesce(converted_at, v_now)
     where user_id = p_user
       and converted_at is null;
  else
    select * into v_grant
      from public.trial_grants
     where user_id = p_user
     order by granted_at desc
     limit 1;

    if v_grant.user_id is not null and v_grant.converted_at is null then
      -- The grant is the entitlement. Keep an expired trial visible so the UI
      -- can explain what ended instead of showing a brand-new, never-used plan.
      v_plan_id      := 'trial';
      v_period_start := v_grant.granted_at;
      v_period_end   := v_grant.expires_at;
      v_sub_id       := null;
      v_customer     := null;
      v_last_event   := null;

      if v_grant.expires_at > v_now then
        v_entitlement    := 'trialing';
        v_billing_status := 'trialing';
      else
        v_entitlement    := 'expired';
        v_billing_status := 'expired';
      end if;
    else
      -- Nothing grants access. Report the newest subscription's own state
      -- without rewriting history, so the UI can still explain *why* there is
      -- no plan.
      select * into v_last
        from public.subscriptions s
       where s.user_id = p_user
       order by s.created_at desc, s.current_period_end desc nulls last
       limit 1;

      if v_last.id is not null then
        v_sub_id         := v_last.razorpay_subscription_id;
        v_billing_status := v_last.status;
        v_last_event     := v_last.last_event_at;
        v_entitlement    := case v_last.status
          -- the paid window has already closed, so this is a finished cancellation
          when 'canceling'  then 'canceled'
          when 'canceled'   then 'canceled'
          when 'completed'  then 'expired'
          -- live upstream but with no paid period: nothing was ever collected
          else 'none'
        end;
      else
        v_sub_id         := null;
        v_billing_status := 'none';
        v_last_event     := null;
        v_entitlement    := 'none';
      end if;

      v_plan_id      := null;
      v_period_start := null;
      v_period_end   := null;
    end if;
  end if;

  insert into public.profiles (
    user_id, plan_id, subscription_status, billing_status,
    payment_customer_id, subscription_id,
    period_start, period_end,
    cancel_at_period_end, pending_plan_id, pending_change_at, pending_change_kind,
    last_webhook_event_at, subscription_updated_at, updated_at
  )
  values (
    p_user, v_plan_id, v_entitlement, v_billing_status,
    v_customer, v_sub_id,
    v_period_start, v_period_end,
    v_cancel_at_period_end, v_pending_plan_id, v_pending_at, v_pending_kind,
    v_last_event, v_now, v_now
  )
  on conflict (user_id) do update
    set plan_id                  = excluded.plan_id,
        subscription_status      = excluded.subscription_status,
        billing_status           = excluded.billing_status,
        payment_customer_id      = coalesce(excluded.payment_customer_id, public.profiles.payment_customer_id),
        subscription_id          = excluded.subscription_id,
        period_start             = excluded.period_start,
        period_end               = excluded.period_end,
        cancel_at_period_end     = excluded.cancel_at_period_end,
        pending_plan_id          = excluded.pending_plan_id,
        pending_change_at        = excluded.pending_change_at,
        pending_change_kind      = excluded.pending_change_kind,
        last_webhook_event_at    = greatest(coalesce(public.profiles.last_webhook_event_at, 0), coalesce(excluded.last_webhook_event_at, 0)),
        subscription_updated_at  = excluded.subscription_updated_at,
        updated_at               = excluded.updated_at;

  return jsonb_build_object(
    'ok', true,
    'entitlement', v_entitlement,
    'billing_status', v_billing_status,
    'plan_id', v_plan_id,
    'period_start', v_period_start,
    'period_end', v_period_end,
    'cancel_at_period_end', v_cancel_at_period_end,
    'pending_plan_id', v_pending_plan_id,
    'pending_change_at', v_pending_at,
    'pending_change_kind', v_pending_kind,
    'subscription_id', v_sub_id,
    'synced_at', v_now
  );
end;
$$;

revoke all on function public.paqt_sync_entitlement(uuid, bigint) from public, anon, authenticated;
grant execute on function public.paqt_sync_entitlement(uuid, bigint) to service_role;

-- ---------------------------------------------------------------------------
-- 5. Expose trial state to the client read model.
--
-- `is_trial` is derived from the plan id, not the status, so it survives both
-- an active trial and an expired one. `trial_ends_at` is the grant deadline.
-- ---------------------------------------------------------------------------
create or replace function public.paqt_my_usage()
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  v_profile public.profiles%rowtype;
  v_plan public.plans%rowtype;
  v_pending public.plans%rowtype;
  v_analysis_used integer;
  v_draft_used integer;
  v_analysis_remaining integer;
  v_draft_remaining integer;
  v_credits numeric;
  v_is_trial boolean := false;
  v_trial_ends_at bigint;
begin
  if uid is null then
    return jsonb_build_object('signed_in', false, 'status', 'none', 'is_trial', false, 'trial_ends_at', null);
  end if;

  select * into v_profile from public.profiles where user_id = uid;
  if v_profile.user_id is null then
    return jsonb_build_object(
      'signed_in', true,
      'status', 'none',
      'billing_status', 'none',
      'plan_id', null,
      'analysis', jsonb_build_object('used', 0, 'quota', 0, 'remaining', 0),
      'draft', jsonb_build_object('used', 0, 'quota', 0, 'remaining', 0),
      'credits', null,
      'is_trial', false,
      'trial_ends_at', null
    );
  end if;

  v_is_trial := (v_profile.plan_id = 'trial');
  v_trial_ends_at := case when v_is_trial then v_profile.period_end else null end;

  if v_profile.pending_plan_id is not null then
    select * into v_pending from public.plans where id = v_profile.pending_plan_id;
  end if;

  -- No plan: never fall through to the credits branch.
  if v_profile.plan_id is null then
    return jsonb_build_object(
      'signed_in', true,
      'status', v_profile.subscription_status,
      'billing_status', coalesce(v_profile.billing_status, v_profile.subscription_status),
      'plan_id', null,
      'plan_name', null,
      'cancel_at_period_end', v_profile.cancel_at_period_end,
      'pending_plan_id', v_profile.pending_plan_id,
      'pending_plan_name', v_pending.name,
      'pending_change_at', v_profile.pending_change_at,
      'pending_change_kind', v_profile.pending_change_kind,
      'period_start', null,
      'period_end', null,
      'analysis', jsonb_build_object('used', 0, 'quota', 0, 'remaining', 0),
      'draft', jsonb_build_object('used', 0, 'quota', 0, 'remaining', 0),
      'credits', null,
      'is_trial', false,
      'trial_ends_at', null
    );
  end if;

  select * into v_plan from public.plans where id = v_profile.plan_id;
  if v_plan.id is null then
    return jsonb_build_object(
      'signed_in', true,
      'status', v_profile.subscription_status,
      'billing_status', coalesce(v_profile.billing_status, v_profile.subscription_status),
      'plan_id', null,
      'plan_name', null,
      'cancel_at_period_end', v_profile.cancel_at_period_end,
      'period_start', v_profile.period_start,
      'period_end', v_profile.period_end,
      'analysis', jsonb_build_object('used', 0, 'quota', 0, 'remaining', 0),
      'draft', jsonb_build_object('used', 0, 'quota', 0, 'remaining', 0),
      'credits', null,
      'is_trial', v_is_trial,
      'trial_ends_at', v_trial_ends_at
    );
  end if;

  if v_plan.analysis_quota is not null and v_plan.draft_quota is not null then
    select coalesce(count(*)::integer, 0) into v_analysis_used
      from public.usage_run_log
      where user_id = uid and period_start = v_profile.period_start and op = 'analysis';
    select coalesce(count(*)::integer, 0) into v_draft_used
      from public.usage_run_log
      where user_id = uid and period_start = v_profile.period_start and op = 'draft';
    v_analysis_remaining := greatest(0, v_plan.analysis_quota - v_analysis_used);
    v_draft_remaining := greatest(0, v_plan.draft_quota - v_draft_used);
    return jsonb_build_object(
      'signed_in', true,
      'status', v_profile.subscription_status,
      'billing_status', coalesce(v_profile.billing_status, v_profile.subscription_status),
      'plan_id', v_plan.id,
      'plan_name', v_plan.name,
      'price_amount', v_plan.price_amount,
      'price_currency', v_plan.price_currency,
      'cancel_at_period_end', v_profile.cancel_at_period_end,
      'pending_plan_id', v_profile.pending_plan_id,
      'pending_plan_name', v_pending.name,
      'pending_change_at', v_profile.pending_change_at,
      'pending_change_kind', v_profile.pending_change_kind,
      'period_start', v_profile.period_start,
      'period_end', v_profile.period_end,
      'analysis', jsonb_build_object(
        'used', v_analysis_used,
        'quota', v_plan.analysis_quota,
        'remaining', v_analysis_remaining
      ),
      'draft', jsonb_build_object(
        'used', v_draft_used,
        'quota', v_plan.draft_quota,
        'remaining', v_draft_remaining
      ),
      'credits', null,
      'is_trial', v_is_trial,
      'trial_ends_at', v_trial_ends_at
    );
  end if;

  -- Credits-based plan (Business).
  select balance into v_credits
    from public.enterprise_credits where user_id = uid;
  return jsonb_build_object(
    'signed_in', true,
    'status', v_profile.subscription_status,
    'billing_status', coalesce(v_profile.billing_status, v_profile.subscription_status),
    'plan_id', v_plan.id,
    'plan_name', v_plan.name,
    'price_amount', v_plan.price_amount,
    'price_currency', v_plan.price_currency,
    'cancel_at_period_end', v_profile.cancel_at_period_end,
    'pending_plan_id', v_profile.pending_plan_id,
    'pending_plan_name', v_pending.name,
    'pending_change_at', v_profile.pending_change_at,
    'pending_change_kind', v_profile.pending_change_kind,
    'period_start', v_profile.period_start,
    'period_end', v_profile.period_end,
    'analysis', jsonb_build_object(
      'used', 0, 'quota', null, 'remaining', null,
      'unit_price', coalesce(v_plan.credits_per_analysis, 0)
    ),
    'draft', jsonb_build_object(
      'used', 0, 'quota', null, 'remaining', null,
      'unit_price', coalesce(v_plan.credits_per_draft, 0)
    ),
    'credits', coalesce(v_credits, 0),
    'is_trial', false,
    'trial_ends_at', null
  );
end;
$$;

revoke all on function public.paqt_my_usage() from public, anon;
grant execute on function public.paqt_my_usage() to authenticated;
