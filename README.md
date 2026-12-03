# Paqt

Paqt is an AI-assisted contract review workspace. It identifies potentially important clauses in a contract, links every finding to the exact page and quote, and lets users ask follow-up questions. It also composes agreements from a plain-English brief and runs the same review pipeline over the result.

> Paqt is a decision-support tool, not legal advice.

## Product surface

The app is organized as a contract workspace with a sidebar shell:

- **Dashboard** (`/dashboard`) — stats, quick actions, and recent activity across analyses and drafts. History syncs to your Supabase account and is cached per-user in `localStorage` (`paqt.history.v1.<user-id>`).
- **Analyze** (`/analyze`) — upload a PDF for a risk review, or reopen past reviews from your account history.
- **Workspace** (`/analysis?id=<history-id>`) — the full-width three-zone review: decision brief + risk list, document viewer (PDF or generated-draft sections), and the contract assistant. File analyses reopen as a read-only archive; generated-draft analyses re-run the review from the stored markdown.
- **Compose** (`/generate`) — a horizontal split view: the composer on the right (brief → clarifying questions → revise), and a Google-Docs-style rich text editor on the left where the drafted agreement is directly editable and automatically saved. One click exports a professionally formatted legal PDF. Drafts persist to browser history and reopen with `/generate?draft=<history-id>`.

## Quick start

Requirements: Node 20+, npm.

```bash
npm ci
cp .env.example .env     # then set GROQ_API_KEY + Supabase keys (below)
npm run dev
```

- SPA (Vite): <http://localhost:5173>
- API (Express): <http://localhost:3001> — Vite proxies `/api` to it in development.

Production:

```bash
npm ci
npm run build
npm start       # serves dist/ + API, honors $PORT (default 3001)
```

## Scripts

| Script            | Purpose                                              |
| ----------------- | ---------------------------------------------------- |
| `npm run dev`     | Vite + Express together (SPA on 5173, API proxied)   |
| `npm run build`   | `tsc -b` type-check then production bundle           |
| `npm start`       | Serve `dist/` and the API from Express               |
| `npm run preview` | Preview the built bundle                             |
| `npm run lint`    | ESLint over the repo                                 |
| `npm test`        | Run the Vitest + Testing Library suite (jsdom)        |
| `npm run test:watch` | Run Vitest in watch mode                           |
| `docker compose up --build -d` | Run frontend + backend containers       |

## Repository layout

```
server/               Express server (Node, no build step)
  index.mjs           static SPA + /api/groq proxy + /api/health, $PORT support
  groqProxy.mjs       Groq request; server-owned model/temperature/reasoning
  dev.mjs             dev bootstrap (Vite + API)
src/
  main.tsx, App.tsx   entry + routes; AnalysisProvider wraps the app
  components/         sidebar shell, three-zone workspace, markdown, chat, dropzone,
                      ContractEditor + ContractToolbar (TipTap rich text), …
  pages/              Dashboard, AnalyzeHub, Analysis (workspace), Generate, About, Privacy
  contexts/           AnalysisContext — session state, pipeline, chat, history record
  services/           pdfService (pdf.js extraction), groqService (chat + batch analyze),
                      draftService (ask/generate/revise), historyService (localStorage),
                      exportService (downloads), pdfExportService (PDF via pdfmake)
  hooks/              useServerHealth, useHistory (live subscription to history)
  utils/              batching, risk normalization/dedup/scoring, draft sectioning,
                      contractDocument (markdown <-> editor JSON + pdfmake doc-definition),
                      JSON parsing
  types/              shared types (risk, analysis, session, progress…)
public/fonts/         Liberation Serif TTFs (on-screen editor + embedded in PDF exports)
scripts/
  verify-core.ts      browser-free assertion suite for the core logic (npx tsx)
  verify-compose.ts   markdown <-> editor JSON round-trips + PDF doc-definition checks
  verify-pdf.ts       end-to-end pdfmake render (multi-page PDF with embedded fonts)
instructions/         product/architecture specs the implementation was built against
```

## How the review pipeline works

1. **Extraction (client).** pdf.js pulls text from the PDF in the browser — the raw file never leaves the client.
2. **Routing.** A true single-page document (up to 25k chars, `src/constants/pipeline.ts`) uses one AI call. Every document with more than one page switches to **per-page streaming**: each page is analyzed individually and in order so every page gets focused attention, findings accumulate live into the risk breakdown, and the analysis can be interrupted, left, and resumed from the last analyzed page instead of restarting.
3. **Analysis (server).** Each page is sent to Groq through Paqt’s `/api/groq` proxy with strict server-side model, temperature, and reasoning settings. The model returns structured findings (JSON) — parsing is defensive (`src/utils/json.ts`).
4. **Checkpoints (client).** After every analyzed page, progress is saved under `paqt.checkpoints.v1` (`src/services/checkpointService.ts`) — findings, key terms, the page reached, and (when the PDF is small enough) the file itself, so a paused review can resume later or after a reload. Completed analyses move into history and the checkpoint is cleared.
5. **Cross-clause pass (server).** Because single-page extraction cannot see risks hidden across clauses, a document-wide pass hunts for conflicts, contradictions, compounded exposures, broken cross-references, and undermined protections. To stay inside the model's per-minute token budget it runs in **overlapping windows** (a bounded slice of pages per call, `INTERACTION_WINDOW_CHAR_LIMIT`) instead of one giant full-text request, always at the highest supported reasoning effort (`high`). Every new finding is deterministically verified against the real page text — quotes are matched (exact then fuzzy), page numbers re-pinned, and anything unverifiable is dropped (`src/utils/riskVerify.ts`, `groqService.findInteractionRisks`). Interaction risks can carry a `relatedPages` list shown in the UI.
6. **Normalization.** Risks are deduplicated, typed, sorted by page then severity, and scored with a deterministic heuristic (`src/utils/risks.ts`). Scores are 0–100 decision-support signals, defaulting to 10 when no risks are found.
7. **Chat.** The assistant answers with a **capped, page-aware excerpt** of the extracted text (the asked-about page plus neighbors, or the document head, ≤ `ANALYSIS_CONTEXT_LIMIT` chars) plus the full analysis, so answers reference real clauses without burning the whole contract per message.

All AI configuration (model, key, timeout, reasoning prompts) lives on the server. The browser bundle never contains `GROQ_API_KEY`.

## Accounts, auth, and cloud history

Paqt uses **Supabase** for authentication and account storage. Sign-up/sign-in are email + password. The marketing pages (`/`, `/features`, `/about`, `/privacy`) are public; the workspace routes (`/dashboard`, `/analyze`, `/generate`, `/analysis`) require a signed-in session and redirect to `/signin` otherwise. `src/contexts/AuthContext.tsx` owns the session, and `src/components/RequireAuth.tsx` guards the routes.

> **Note on Vite env vars:** Vite only exposes variables prefixed with `VITE_` to the browser, so the (public) Supabase publishable key lives in `.env` as `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` — not `NEXT_PUBLIC_*`. This is a Vite SPA, so only `@supabase/supabase-js` is used; `@supabase/ssr` (cookie/auth helpers for server-rendered frameworks like Next.js) is not needed here.

### Supabase setup (one-time)

1. Create a project and copy the publishable key from **Project Settings → API**.
2. Paste this into `.env`:
   ```
   VITE_SUPABASE_URL=https://<project-ref>.supabase.co
   VITE_SUPABASE_PUBLISHABLE_KEY=sb_publishable_...
   ```
3. Open the Dashboard **SQL editor**, paste the contents of `supabase/schema.sql`, and run it. That file creates the `documents` table with per-user RLS (users only ever read/write their own rows) and extracted-page-text retention. Then run `supabase/storage.sql` to create the private `documents` bucket and its owner-scoped policies for previews/PDFs. (If `storage.sql` reports `permission denied for schema storage`, your editor role can't touch the managed `storage` schema — create the bucket named `documents` (private) via the Dashboard **Storage** UI instead, then skip that file; everything except PDF retention/thumbnails still works.) Billing and referral features are added by the files under `supabase/migrations/`; run them in filename order.
4. Restart `npm run dev` (`.env` is read at boot).

### How history is stored (the storage-efficient model)

To keep the free tier healthy across a 300–500 user base, Paqt stores a compact **row + preview + PDF** combination — never the full contract text in the DB:

- **Rows, not files.** Each analysis/draft is one row in `documents` holding metadata + the finished analysis/draft JSON (a few KB), plus the **extracted per-page text** (`page_texts`, capped at ~200K chars) so the assistant always works from history, even when a PDF has been trimmed or predates retention.
- **Retained PDFs.** For every fresh PDF review, the **original document is uploaded** to the private `documents` bucket (`{userId}/{docId}/document.pdf`) so archived reviews keep their page-by-page viewer, PDF download, and chat. Files *over* `MAX_PDF_STORE_BYTES` (25 MB) are not uploaded — the row keeps its findings, texts, and thumbnail and opens read-only for the viewer. The PDF is stored byte-for-byte: a lossy client-side re-encode would destroy the text layer the assistant needs.
- **Compressed previews.** Page 1 is also rendered to a small JPEG (~30–90 KB, `{userId}/{docId}/preview.jpg`) for list thumbnails, so lists never download the full PDF.
- **Client cache.** The browser keeps a scoped `localStorage` mirror for offline/fast reads. Guest (signed-out) entries are migrated into your account on the first sign-in, then cleared.
- **Budgets (trimmed automatically, oldest first):** ≤ 40 history rows per user, ≤ 15 previews per user, ≤ 10 stored PDFs per user. Trimming only removes the blobs; the rows (with findings) and history stay intact.

Signed-out users can still run the whole workspace, but nothing persists to the cloud until they sign in.

## Marketing referral tracking

Paqt can attribute new signups to a marketing agent, record the **first subscription purchase** of each referred user, and calculate the **per-agent commission** owed on that first payment. Each agent has their own rate (25% by default; commonly 10% or 15%). Commission is gross (no payment-fee or tax deduction), rounded to the nearest cent. There is no payout ledger and no refund math; Razorpay paths are untouched (Polar `order.paid` is the only writer).

For copy-paste SQL to create, update, inspect, and retire agents, see **[docs/PARTNER_SQL.md](docs/PARTNER_SQL.md)**.

The database side lives in these migrations:

- `supabase/migrations/20261202000100_referral_tracking.sql` — `marketing_agents`, `referrals`, `referral_sales`, the signup trigger, and the report function.
- `supabase/migrations/20261202000200_referral_commission.sql` — the per-agent `commission_rate` (default `0.25`), nearest-cent commission calculation, and commission fields in the portal report and admin view.
- `supabase/migrations/20261202000300_short_portal_tokens.sql` — short, typeable portal links such as `/partner/smiti-3f9a2c7b1d4e`.
- `supabase/migrations/20261202000400_monthly_referral_report.sql` — month-by-month reporting for manual commission payments.
- `supabase/migrations/20261202000500_per_agent_commission_rates.sql` — percent-based helpers for creating an agent with a rate and changing it later.

### Create an agent (SQL editor)

```sql
-- 25% by default
select public.paqt_create_marketing_agent('smiti', 'Smiti Sharma', 'smiti@example.com');

-- or choose a rate: 10 = 10%, 15 = 15%, decimals such as 12.5 are allowed
select public.paqt_create_marketing_agent('smita', 'Smita Sharma', 'smita@example.com', 15);
```

Change an existing agent's rate without touching their referrals, sales, or portal link:

```sql
select public.paqt_set_marketing_agent_commission('smiti', 10);
select public.paqt_set_marketing_agent_commission('smita', 15);
```

Rates are percentages from `0` to `100`; the database stores the fractional form (`0.10`, `0.15`). Because commission is derived from the agent's current rate, changing it recalculates that agent's reported commission for all recorded first purchases, including earlier months — set the intended rate before paying a month out. The portal reads the rate automatically, so nothing else needs redeploying.

The result includes `portal_token` and `portal_path` **once** — copy the link before dismissing it. Only a SHA-256 hash is stored, so the raw token cannot be recovered later. The agent's referral link is:

```
https://<your-domain>/?ref=smiti
https://<your-domain>/r/smiti
```

Their portal link is short and typeable:

```
https://<your-domain>/partner/smiti-3f9a2c7b1d4e
```

The `smiti-` prefix comes from the agent code; the 12 random hex characters are the secret. Legacy 64-character portal links still work, but rotating an agent switches them to the short format.

`?=smiti` is also accepted for compatibility with short links. Codes are lowercase letters/digits/`_`/`-`, 2–40 characters. To revoke a leaked link (referrals and sales stay attached to the agent), run:

```sql
select public.paqt_rotate_marketing_agent_token('smiti');
```

### Attribution rules

- **First touch wins.** The browser stores the first valid code it sees in `localStorage` (`paqt.referral.v1`) and never replaces it with a later click.
- **60-day window** from the original click. After that the stored code is discarded and a fresh click can start a new attribution.
- **Captured at signup.** `AuthContext.signUp` forwards the code as Supabase user metadata; a trigger on `auth.users` writes one immutable `referrals` row. Existing users are never attributed retroactively, and a user cannot be re-attributed.
- **First purchase only.** The Polar webhook calls `paqt_record_referral_sale` on `order.paid`; a unique constraint on the referral makes renewals and upgrades no-ops. Customers who sign up but never buy appear as `signed_up` with no amount.
- **Per-agent commission.** Each agent has their own `commission_rate` (default `0.25`, i.e. 25%). Commission is `round(first_purchase_amount × commission_rate)` in minor units, so a $39.00 first payment earns $9.75 at 25%, $3.90 at 10%, or $5.85 at 15%. Renewals and upgrades earn nothing because they cannot create a `referral_sales` row.
- **No refunds by design.** Paqt has no refund flow; a cancellation does not remove the recorded first sale or its commission.

### Agent portal

Each agent gets a separate read-only link, for example `/partner/smiti-3f9a2c7b1d4e`. `GET /api/partner/report/:token` hashes the token, calls the `security definer` report function with the service role, and returns only that agent's data: masked emails, signup date, plan, first-purchase amount/currency, commission per sale, status, signups, paid customers, first-purchase revenue, total commission, and conversion rate. The browser never gets a Supabase key, and the endpoint is rate-limited, `no-store`, and `noindex`. Revoked and unknown tokens both return 404.

The portal opens on the **current month** and lets the agent move to earlier months. Add `?month=YYYY-MM` to deep-link a month, or omit it for the current one:

```
/partner/smiti-3f9a2c7b1d4e?month=2026-11
```

Months are UTC calendar months. A first purchase is counted in the month it was paid, which is the month its commission is paid in; unpaid signups are counted in the month they signed up. Each month's summary shows signups, paid customers, first-purchase revenue, commission, and how many of that month's signups have paid by now. Payouts themselves are still manual — the portal only reports what is owed for the selected month.

Admins can inspect every agent in the SQL editor:

```sql
select
  code,
  name,
  commission_percent,
  signups,
  paid_customers,
  first_purchase_revenue,
  commission_owed
from public.marketing_agent_summary
order by commission_owed desc;
```

Agents must never be given Supabase dashboard credentials or table access. Share only their `/partner/<token>` link.

## Free trial

Every new account gets a **one-time, 7-day free trial** with **2 contract reviews** (analysis runs) and **1 contract compose** (draft run). The trial starts when the account is created and is provisioned by a trigger on `auth.users`, so it cannot be skipped and the account has entitlement before its first request.

- **One grant per account.** `trial_grants` is keyed by user and never re-created; cancelling and resubscribing does not re-grant it.
- **A real entitlement, not a UI flag.** `paqt_sync_entitlement` projects an active grant as `plan_id = 'trial'`, `status = 'trialing'`, so the existing `paqt_consume` gate enforces the 2/1 quotas with no separate code path.
- **Paid always wins.** The first live subscription permanently stamps `converted_at`; the trial can never come back after a paid plan lapses.
- **Expiry is visible, not a lockout.** An expired grant stays attached to the profile with `status = 'expired'`, so the dashboard can say "trial ended" and offer an upgrade instead of hiding the account's history.
- The `trial` row in `public.plans` is internal (`is_active = false`, no price) and is not purchasable.

The database side lives in `supabase/migrations/20261203000100_free_trial.sql`.

## AI rate limiting

The Groq free plan publishes tight limits for `openai/gpt-oss-120b`: 30 requests/min, 1,000 requests/day, and **8K tokens/min (TPM)**. Paqt applies defense-in-depth so those limits surface as slow-but-working, not hard failures:

- **Reset-aware retries** — the proxy forwards Groq's `retry-after` and `x-ratelimit-*` headers and puts a machine-readable `retryAfterMs` on every 429 body. The client retries after the *real* reset window (capped at `MAX_RATE_LIMIT_WAIT_MS`) instead of a fixed ~1s guess that just burns the window and re-429s.
- **Client-side token pacing** — every request reserves an estimated token budget (chars/4 + output + overhead) from a sliding per-minute bucket (`CLIENT_TOKEN_BUDGET_PER_MINUTE`, `src/services/tokenPacer.ts`). Calls that would land a doomed request simply wait until budget refills, which smoothly spaces large-document pipelines.
- **Budget-sane call sizes** — per-page extraction ships ≤ `PER_PAGE_MAX_TOKENS` of output, the interaction pass runs in ≤ `INTERACTION_WINDOW_CHAR_LIMIT` overlapping windows, and chat context is capped at `ANALYSIS_CONTEXT_LIMIT` chars — so no single call approaches the ~8K tokens/min ceiling by itself.
- **Honest, unobtrusive states** — rate-limit waits are developer-facing only (console). The progress panel keeps showing the current step ("Analyzing page 3 of 9…") with a neutral "Still working on the contract…" label during retries. If an individual request still fails after retries, that page or interaction window is skipped and logged, and the brief is synthesized deterministically from the findings already gathered — the analysis completes instead of dying at the last step.

If the free tier is too slow for production use, upgrade to the Groq Developer plan for higher RPM/TPM, or raise `CLIENT_TOKEN_BUDGET_PER_MINUTE` alongside it.

## Drafting flow

`/generate` runs a small agentic loop:

1. **Brief** → the drafting service asks a few targeted clarifying questions.
2. **Questions** → answers (or skips) → a full legal-style Markdown agreement with numbered sections (`## 1. …`, `### 1.1 …`), WHEREAS recitals, placeholder brackets like `[Client Full Legal Name]`, and a `## SIGNATURES` section (`src/services/draftService.ts`).
3. **Draft** → Markdown is converted to TipTap editor JSON (`markdownToDoc` in `src/utils/contractDocument.ts`) and opened in a rich text editor (StarterKit + Underline + TextAlign) on the left, styled like a legal document in `Liberation Serif`. Edits flow back through `docToMarkdown` and are autosaved to history (debounced), plus persisted to `draftDoc` so the exact formatting is preserved on reopen.
4. **Revise** → a natural-language instruction rewrites the whole agreement consistently.
5. **Export PDF** → `pdfExportService` loads the Liberation Serif TTFs (TTF → base64 → pdfmake vfs), builds a letter-size legal layout (`buildContractPdfDoc`: margins, title block, justified sections, uppercase section headings, page footer, auto-generated signature lines after IN WITNESS WHEREOF), and downloads the PDF.
6. **Analyze for risks** → the live Markdown of the draft becomes analysis pages and runs through the same review pipeline (`beginWithText`).

## Client-side history

`src/services/historyService.ts` stores up to 40 entries in a user-scoped `localStorage` key (`paqt.history.v1`, or `paqt.history.v1.<user-id>` when signed in):

- `kind: 'analysis'` — the full `ContractAnalysis` payload (summary, score, risks, recommendations) plus `pageCount`; generated-draft analyses also store the draft markdown; PDF reviews carry `previewPath` (thumbnail) and, when within size budget, `pdfPath` (the retained original document). Opening such a review re-downloads and re-extracts the PDF, restoring the viewer and chat.
- `kind: 'draft'` — brief, markdown, editor JSON (`draftDoc`, optional for older entries), and section count for composition.

Entries are written on analysis completion and draft generation, and are re-opened via query params (`?id=`, `?draft=`). When a user is signed in, every local mutation is mirrored to Supabase (`src/services/supabaseHistoryService.ts`), and on sign-in the account's rows are fetched and merged back — so history follows the user across devices. A tiny pub/sub (`subscribeHistory`) keeps dashboard/analyze lists live; `useHistory` wraps it in a hook.

## Verified routes (production server)

```bash
curl http://localhost:3001/api/health      # {"configured":true} when GROQ_API_KEY is set
curl http://localhost:3001/                # SPA
curl http://localhost:3001/analyze         # SPA fallback
```

## Verification

```bash
npm run lint
npx tsc --noEmit -p tsconfig.app.json      # strict type-check
npm test                                  # component + unit tests (Vitest, jsdom)
npm run build
npx tsx scripts/verify-core.ts             # core-logic assertions (ALL PASS)
npx tsx scripts/verify-compose.ts          # markdown <-> editor JSON / PDF def checks
npx tsx scripts/verify-pdf.ts              # end-to-end pdfmake render (multi-page PDF)
```

### Tests

`npm test` runs the Vitest suite in a jsdom environment (React Testing Library for

components, plain Vitest for pure logic). Note that each gate above serves a distinct

purpose:

- `scripts/verify-*.ts` run with `npx tsx` as a before-you-commit sanity check on pure

  logic (they exit non-zero on failure but are not a test runner).
- `npm test` is the real regression suite and should be kept green as features evolve:

  - `src/pages/GeneratePage.test.tsx` — brief/draft rendering and the draft → analyze

    navigation (verifies Analyze for risks navigates immediately, before the Groq

    pipeline resolves).
  - `src/utils/contractDocument.test.ts` — markdown ↔ editor-JSON round-trips, marks,

    flattening, signature detection, and the pdfmake doc-definition structure.

Add a test alongside any new feature; run `npm run test:watch` while developing.

## Deployment

### Docker (recommended)

Two containers on a bridge network:

- `paqt-frontend` — builds the SPA in a Node stage, serves it with nginx (hashed-asset immutable caching, SPA fallback), proxies `/api` to the backend. Published on `8080`.
- `paqt-backend` — Node/Express, API only. Not published to the host; reachable only from nginx.

```bash
docker compose up --build -d
# frontend: http://localhost:8080
```

- `GROQ_API_KEY` is loaded from the local `.env` via compose `env_file` — never baked into an image.
- Both services have healthchecks and `restart: unless-stopped`.
- Stop: `docker compose down`.

### Plain Node (no Docker)

`npm ci && npm run build && npm start` with `GROQ_API_KEY` set. Works on Render, Railway, Fly.io, or any platform that runs a Node process with a public port (`$PORT` is honored).

## Privacy model

PDF extraction happens in the browser. Extracted contract text is sent to Groq through Paqt’s server proxy for analysis. Paqt stores finished review/draft summaries, one small page preview, and the original PDF (within size/quota budgets) in your private Supabase account — the full text layer never sits in the database, and chat conversations are never stored.

## Legal disclaimer

Paqt provides AI-generated informational analysis and is not a substitute for qualified legal counsel. Users should obtain professional advice before making material legal or commercial decisions.