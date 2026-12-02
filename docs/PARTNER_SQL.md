# Marketing Agents — SQL Handbook

Everything needed to create, update, inspect, and retire marketing agents, and to read the commission numbers.

> **Where to run this**
> Use the **Supabase Dashboard → SQL Editor** (runs as `postgres`). The helpers are `security definer` and some internal functions are only granted to `service_role`, so a read-only CLI role may get `permission denied`.
>
> **Never** give an agent dashboard credentials, table access, or a service-role key. Agents only get their `/partner/<token>` link.
>
> The schema itself is managed by the migrations in `supabase/migrations/2026120200*.sql`. This guide covers the day-to-day SQL.

## Contents

1. [Cheat sheet](#1-cheat-sheet)
2. [Create an agent](#2-create-an-agent)
3. [Update an agent](#3-update-an-agent)
4. [View agents and earnings](#4-view-agents-and-earnings)
5. [Commission rules](#5-commission-rules)
6. [Link formats](#6-link-formats)
7. [Test data](#7-test-data)
8. [Schema reference](#8-schema-reference)
9. [Troubleshooting](#9-troubleshooting)

---

## 1. Cheat sheet

| Function | Purpose | Example |
|---|---|---|
| `paqt_create_marketing_agent(code, name, email, percent)` | Create an agent, return the portal link once | `select public.paqt_create_marketing_agent('smiti', 'Smiti Sharma', 'smiti@example.com', 10);` |
| `paqt_set_marketing_agent_commission(code, percent)` | Change an agent's commission rate | `select public.paqt_set_marketing_agent_commission('smiti', 15);` |
| `paqt_rotate_marketing_agent_token(code)` | Revoke the old portal link and issue a new one | `select public.paqt_rotate_marketing_agent_token('smiti');` |
| `paqt_partner_report(token, month)` | The exact JSON the portal uses | `select public.paqt_partner_report('smiti-abc123def456', '2026-11');` |
| `marketing_agent_summary` (view) | One row per agent with rate and money owed | `select * from public.marketing_agent_summary;` |

All money is stored in **minor units** (cents). Divide by `100.0` to display dollars.

Percentages are passed as `0`–`100` (`10` = 10%, `12.5` = 12.5%). The table stores the fractional form (`0.10`, `0.125`).

---

## 2. Create an agent

```sql
-- Default 25%
select public.paqt_create_marketing_agent(
  'smiti',                 -- code: lowercase letters, digits, _ or -, 2–40 chars
  'Smiti Sharma',          -- display name
  'smiti@example.com'      -- optional email
);

-- Custom rate: 10%
select public.paqt_create_marketing_agent(
  'smita',
  'Smita Sharma',
  'smita@example.com',
  10
);
```

Example result:

```json
{
  "ok": true,
  "agent_id": "9a0b6d82-1c8c-4af2-8609-34416e87590b",
  "code": "smiti",
  "name": "Smiti Sharma",
  "commission_percent": 10,
  "commission_rate": 0.1,
  "portal_path": "/partner/smiti-3f9a2c7b1d4e",
  "portal_token": "smiti-3f9a2c7b1d4e"
}
```

**Save `portal_token` / `portal_path` immediately.** Only a SHA-256 hash is stored; the raw token cannot be recovered later. If it is lost, rotate it (section 3.4).

The 4th argument is optional. Calls with 2 or 3 arguments still work and default to 25%.

Common failures:

| `reason` | Meaning |
|---|---|
| `invalid_code` | Code is empty, too short/long, or has uppercase/spaces |
| `missing_name` | Name is empty |
| `invalid_commission_percent` | Rate is below 0 or above 100 |
| `code_taken` | Another agent already uses that code |

The agent's referral links become:

```
https://<your-domain>/?ref=smiti
https://<your-domain>/r/smiti
https://<your-domain>/?=smiti
```

---

## 3. Update an agent

### 3.1 Change the commission percentage

```sql
-- 10%
select public.paqt_set_marketing_agent_commission('smiti', 10);

-- 15%
select public.paqt_set_marketing_agent_commission('smita', 15);

-- back to the default 25%
select public.paqt_set_marketing_agent_commission('smiti', 25);
```

Result:

```json
{
  "ok": true,
  "code": "smiti",
  "name": "Smiti Sharma",
  "commission_percent": 10,
  "commission_rate": 0.10
}
```

Unknown agent returns `{"ok": false, "reason": "unknown_agent"}`; an invalid rate returns `{"ok": false, "reason": "invalid_commission_percent"}` and changes nothing.

> Commission is calculated from the agent's **current** rate. Changing it recalculates that agent's reported commission for all recorded first purchases, including previous months. Set the intended rate before paying a month out.

### 3.2 Change the name or email

There is no helper for this; update the row directly.

```sql
update public.marketing_agents
   set name = 'Smiti Sharma (updated)',
       updated_at = (extract(epoch from clock_timestamp()) * 1000)::bigint
 where code = 'smiti';

update public.marketing_agents
   set email = 'new-address@example.com',
       updated_at = (extract(epoch from clock_timestamp()) * 1000)::bigint
 where code = 'smiti';
```

`updated_at` is milliseconds since the Unix epoch, stored as `bigint`.

### 3.3 Deactivate / reactivate

Deactivating **stops new attributions and closes the portal link**, but keeps every referral and sale attached to the agent.

```sql
-- Pause an agent
update public.marketing_agents
   set is_active = false,
       updated_at = (extract(epoch from clock_timestamp()) * 1000)::bigint
 where code = 'smiti';

-- Bring them back (the same portal link works again)
update public.marketing_agents
   set is_active = true,
       updated_at = (extract(epoch from clock_timestamp()) * 1000)::bigint
 where code = 'smiti';
```

### 3.4 Rotate the portal link

Use this if a link leaked or the token was lost. The old link stops working immediately; referrals and sales are untouched.

```sql
select public.paqt_rotate_marketing_agent_token('smiti');
```

```json
{
  "ok": true,
  "agent_id": "9a0b6d82-1c8c-4af2-8609-34416e87590b",
  "code": "smiti",
  "portal_path": "/partner/smiti-9f2c1d7e4b6a",
  "portal_token": "smiti-9f2c1d7e4b6a"
}
```

Copy the new token right away. Rotating also switches a legacy 64-character link to the short format.

### 3.5 Delete an agent

Agents with referrals cannot be deleted because the foreign key is `on delete restrict`. Prefer **deactivate** instead.

If the agent truly has no referrals, this safe delete only removes an empty agent:

```sql
delete from public.marketing_agents a
 where a.code = 'old-agent'
   and not exists (
     select 1 from public.referrals r where r.agent_id = a.id
   );
```

### 3.6 Do not change the `code`

`code` is the identifier used in referral links (`?ref=smiti`), the portal token prefix, and the stored referral rows. Editing it in place breaks those links. To rename, create a new agent, rotate/deactivate the old one, and let existing attribution stay where it is.

---

## 4. View agents and earnings

### 4.1 All agents

```sql
select
  code,
  name,
  commission_percent,
  is_active,
  signups,
  paid_customers,
  first_purchase_revenue / 100.0 as revenue_usd,
  commission_owed / 100.0       as commission_usd
from public.marketing_agent_summary
order by commission_owed desc;
```

### 4.2 One agent

```sql
select *
from public.marketing_agent_summary
where code = 'smiti';
```

### 4.3 All referrals and first purchases for one agent

```sql
select
  u.email,
  to_char(
    to_timestamp(r.attributed_at::double precision / 1000.0) at time zone 'UTC',
    'YYYY-MM-DD HH24:MI'
  ) as signed_up_at,
  s.plan_name,
  s.amount / 100.0 as amount,
  s.currency,
  public.paqt_commission_amount(s.amount, a.commission_rate) / 100.0 as commission,
  to_char(
    to_timestamp(s.occurred_at::double precision / 1000.0) at time zone 'UTC',
    'YYYY-MM-DD HH24:MI'
  ) as purchased_at
from public.referrals r
join public.marketing_agents a on a.id = r.agent_id
left join auth.users u on u.id = r.user_id
left join public.referral_sales s on s.referral_id = r.id
where a.code = 'smiti'
order by r.attributed_at desc;
```

A row with `amount` / `purchased_at` as `null` is a signup who has not purchased yet.

### 4.4 Monthly totals for every agent

```sql
select
  a.code,
  to_char(
    to_timestamp(s.occurred_at::double precision / 1000.0) at time zone 'UTC',
    'YYYY-MM'
  ) as month,
  count(*) as paid_customers,
  sum(s.amount) / 100.0 as revenue_usd,
  sum(public.paqt_commission_amount(s.amount, a.commission_rate)) / 100.0 as commission_usd
from public.referral_sales s
join public.marketing_agents a on a.id = s.agent_id
group by 1, 2
order by a.code, month desc;
```

### 4.5 Inspect the exact portal payload

This is what `GET /api/partner/report/<token>?month=YYYY-MM` returns. Omit the month for the current month.

```sql
select jsonb_pretty(public.paqt_partner_report('smiti-3f9a2c7b1d4e'));

select jsonb_pretty(public.paqt_partner_report('smiti-3f9a2c7b1d4e', '2026-11'));
```

Only works if you know the raw token. If you do not have it, rotate the agent and use the new one.

---

## 5. Commission rules

- **Per-agent rate.** Stored in `marketing_agents.commission_rate` (`0.10` = 10%). New agents default to `0.25`.
- **First purchase only.** `referral_sales` has one row per referred user. Renewals and upgrades cannot insert a second row, so they earn nothing.
- **Gross amount.** Commission is based on the provider's order amount; fees and taxes are not deducted.
- **Nearest cent.** `paqt_commission_amount(amount, rate)` rounds to the nearest minor unit. PostgreSQL rounds halves away from zero.
- **Current rate is applied to history.** Commission is derived, not snapshotted. Changing a rate changes all reported months for that agent.
- **No payout automation.** The portal reports what is owed. Paying the agent is manual; there is no payout ledger and no "paid" marker.
- **No refunds.** A cancellation does not remove the recorded first sale or its commission.

Examples at different rates:

| First payment | 10% | 15% | 25% |
|---|---|---|---|
| `$39.00` | `$3.90` | `$5.85` | `$9.75` |
| `$59.00` | `$5.90` | `$8.85` | `$14.75` |

---

## 6. Link formats

Referral links (all equivalent, codes are lowercased):

```
https://<your-domain>/?ref=smiti
https://<your-domain>/r/smiti
https://<your-domain>/?=smiti
```

Read-only portal:

```
https://<your-domain>/partner/<portal_token>
https://<your-domain>/partner/<portal_token>?month=2026-11
```

- Attribution is **first touch**, valid for **60 days** from the click.
- Only **new signups** are attributed; existing users are never attributed retroactively.
- The portal opens on the **current UTC month**. Months are UTC calendar months.
- A paid sale belongs to its purchase month; an unpaid signup belongs to its signup month.
- New months and year rollovers appear automatically — the month list is computed from `now()` on each request.

---

## 7. Test data

The project currently has 13 months of dummy data for `smiti` and `smita` (`paid-…@dummy.monthly.test`, metadata `{"dummy_monthly": true}`).

Remove **all** monthly dummy users (this cascades to their referrals and sales):

```sql
delete from auth.users
 where raw_user_meta_data->>'dummy_monthly' = 'true';
```

Remove the older dummy set, if any is still around:

```sql
delete from auth.users
 where email like '%@dummy.test'
   and raw_user_meta_data->>'dummy' = 'true';
```

Remove every referral/sale for one agent without deleting the agent (useful when re-seeding):

```sql
delete from auth.users u
 using public.referrals r
 join public.marketing_agents a on a.id = r.agent_id
 where u.id = r.user_id
   and a.code = 'smiti'
   and u.email like '%@dummy.monthly.test';
```

> This deletes the auth users, which cascades to `referrals` and `referral_sales`. Only use it on dummy accounts.

Reset one agent's rate to the default:

```sql
select public.paqt_set_marketing_agent_commission('smiti', 25);
```

---

## 8. Schema reference

### `public.marketing_agents`

| Column | Type | Notes |
|---|---|---|
| `id` | `uuid` | Primary key |
| `code` | `text` | Lowercase, unique, used in referral links |
| `name` | `text` | Display name |
| `email` | `text` | Optional |
| `token_hash` | `text` | SHA-256 of the portal token; raw token never stored |
| `is_active` | `boolean` | Inactive agents cannot be attributed and their portal 404s |
| `commission_rate` | `numeric` | `0`–`1`; `0.15` = 15% |
| `created_at` | `bigint` | Milliseconds since epoch |
| `updated_at` | `bigint` | Milliseconds since epoch |

### `public.referrals`

One immutable row per user.

| Column | Type | Notes |
|---|---|---|
| `id` | `uuid` | Primary key |
| `user_id` | `uuid` | Unique; references `auth.users` |
| `agent_id` | `uuid` | References `marketing_agents` |
| `code` | `text` | Agent code captured at signup |
| `source` | `text` | Where the click came from (`query`, `path`, …) |
| `clicked_at` | `bigint` | Milliseconds since epoch |
| `attributed_at` | `bigint` | Signup time, milliseconds since epoch |
| `expires_at` | `bigint` | 60 days after the click |

### `public.referral_sales`

One row per referred user — the first paid subscription only.

| Column | Type | Notes |
|---|---|---|
| `id` | `uuid` | Primary key |
| `referral_id` | `uuid` | Unique; prevents renewals/upgrades |
| `user_id` | `uuid` | References `auth.users` |
| `agent_id` | `uuid` | References `marketing_agents` |
| `provider` | `text` | `polar` |
| `provider_order_id` | `text` | Unique per provider |
| `plan_id` / `plan_name` | `text` | Plan display data |
| `amount` | `bigint` | Gross first payment, minor units |
| `currency` | `text` | e.g. `usd` |
| `status` | `text` | `paid` |
| `occurred_at` | `bigint` | Purchase time, milliseconds since epoch |

### `public.marketing_agent_summary` (view)

| Column | Notes |
|---|---|
| `code`, `name`, `email`, `is_active` | Agent identity |
| `commission_rate` | Fractional (`0.15`) |
| `commission_percent` | Human form (`15`) |
| `signups` | Referred signups |
| `paid_customers` | Referred users with a first purchase |
| `first_purchase_revenue` | Minor units |
| `commission_owed` | Minor units, current rate |
| `created_at` | Milliseconds since epoch |

---

## 9. Troubleshooting

| Symptom | Check / fix |
|---|---|
| Portal says **invalid or rotated** | Confirm the agent is active; rotate the token and use the new link |
| `?month=…` does nothing | Restart the local dev server — server files do not hot-reload |
| `permission denied for function …` | Run the SQL in the Supabase SQL Editor (as `postgres`), not a read-only CLI role |
| `code_taken` on create | Pick another code or inspect the existing agent |
| Delete fails with a foreign-key error | The agent has referrals; deactivate instead |
| Production `/api/partner/report/…` returns 404 | The branch is not deployed to `main` yet |
| Commission looks wrong after a rate change | The current rate is applied to all history by design; set the rate before paying a month |

---

## Useful one-liners

```sql
-- Every agent, newest first
select code, name, commission_percent, is_active
from public.marketing_agent_summary
order by created_at desc;

-- Who is active and at what rate
select code, name, commission_percent
from public.marketing_agent_summary
where is_active
order by code;

-- Total owed across all agents (minor units → dollars)
select sum(commission_owed) / 100.0 as total_commission_usd
from public.marketing_agent_summary;

-- This month's sales for one agent
select count(*) as paid_customers,
       sum(s.amount) / 100.0 as revenue_usd,
       sum(public.paqt_commission_amount(s.amount, a.commission_rate)) / 100.0 as commission_usd
from public.referral_sales s
join public.marketing_agents a on a.id = s.agent_id
where a.code = 'smiti'
  and s.occurred_at >= (extract(epoch from date_trunc('month', now() at time zone 'UTC') at time zone 'UTC') * 1000)::bigint;
```
