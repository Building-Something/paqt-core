-- ============================================================================
-- Paqt — short, typeable partner portal tokens
--
-- The original portal token was 64 hex characters. That is secure but
-- impossible to read out loud or type from a screenshot. New tokens are:
--
--     <agent-code>-<12 random hex>
--     e.g. smiti-3f9a2c7b1d4e
--
-- The code prefix makes the link recognizable and guarantees uniqueness between
-- agents. The 12 hex characters (48 bits) are the secret; only their SHA-256
-- hash is stored, exactly as before.
--
-- Legacy 64-hex tokens remain valid. Rotating an agent switches that agent to
-- the short format and invalidates their previous link.
-- ============================================================================

create or replace function public.paqt_generate_portal_token(p_code text)
returns text
language sql
volatile
as $$
  select lower(trim(p_code)) || '-' ||
         substr(replace(gen_random_uuid()::text, '-', ''), 1, 12);
$$;

revoke all on function public.paqt_generate_portal_token(text) from public, anon, authenticated;
grant execute on function public.paqt_generate_portal_token(text) to service_role;

comment on function public.paqt_generate_portal_token(text) is
  'Builds a short portal token: <agent-code>-<12 random hex characters>.';

-- ---------------------------------------------------------------------------
-- Create an agent, returning a short portal link once.
-- ---------------------------------------------------------------------------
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

  v_token := public.paqt_generate_portal_token(v_code);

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

-- ---------------------------------------------------------------------------
-- Rotate an agent's portal link, returning the new short link once.
-- ---------------------------------------------------------------------------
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

  v_token := public.paqt_generate_portal_token(v_agent.code);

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
