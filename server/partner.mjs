/**
 * Read-only partner portal API.
 *
 * The browser never receives a Supabase key. This endpoint takes the per-agent
 * token from the URL, lets the database hash it and resolve the agent, and
 * returns only that agent's masked aggregate. Unknown and rotated tokens are
 * indistinguishable from one another (404), so the endpoint cannot be used to
 * enumerate agents.
 */
import { createClient } from '@supabase/supabase-js';

// New links look like `smiti-3f9a2c7b1d4e`: a recognizable agent-code prefix
// plus 12 random hex characters. The original 64-hex tokens remain valid so
// links handed out before the format changed keep working.
const TOKEN_PATTERN = /^(?:[a-f0-9]{64}|[a-z0-9][a-z0-9_-]{0,39}-[a-f0-9]{12})$/;
const MONTH_PATTERN = /^\d{4}-(0[1-9]|1[0-2])$/;
const RATE_LIMIT_WINDOW_MS = 60_000;
const RATE_LIMIT_MAX = 60;

let admin = null;

function getAdmin() {
  if (admin) {
    return admin;
  }
  const url = process.env.SUPABASE_URL || '';
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY || '';
  if (!url || !key) {
    return null;
  }
  admin = createClient(url, key, { auth: { persistSession: false } });
  return admin;
}

/** @type {Map<string, { count: number; resetAt: number }>} */
const rateBuckets = new Map();

function rateLimited(req, key) {
  const now = Date.now();
  const bucketKey = key || req.ip || req.socket?.remoteAddress || 'unknown';
  const bucket = rateBuckets.get(bucketKey);
  if (!bucket || bucket.resetAt <= now) {
    rateBuckets.set(bucketKey, { count: 1, resetAt: now + RATE_LIMIT_WINDOW_MS });
    return false;
  }
  bucket.count += 1;
  if (rateBuckets.size > 5_000) {
    for (const [entry, value] of rateBuckets) {
      if (value.resetAt <= now) {
        rateBuckets.delete(entry);
      }
    }
  }
  return bucket.count > RATE_LIMIT_MAX;
}

function noStore(res) {
  res.setHeader('Cache-Control', 'no-store, max-age=0');
  res.setHeader('Pragma', 'no-cache');
  res.setHeader('X-Robots-Tag', 'noindex, nofollow, noarchive');
}

export async function partnerReportHandler(req, res) {
  noStore(res);

  const token = String(req.params?.token ?? '');
  const validToken = TOKEN_PATTERN.test(token);

  // Valid tokens are metered per agent, so one agent's polling cannot throttle
  // another's. Malformed values fall back to the caller's address.
  if (rateLimited(req, validToken ? token : null)) {
    res.setHeader('Retry-After', '60');
    res.status(429).json({
      ok: false,
      error: { code: 'rate_limited', message: 'Too many requests. Try again in a minute.' },
    });
    return;
  }

  if (!validToken) {
    // Same response as an unknown token: a malformed token must not be
    // distinguishable from a revoked one.
    res.status(404).json({
      ok: false,
      error: { code: 'not_found', message: 'This partner link is invalid or has been rotated.' },
    });
    return;
  }

  const client = getAdmin();
  if (!client) {
    console.error('[paqt] partner portal unavailable: SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY missing');
    res.status(503).json({
      ok: false,
      error: { code: 'not_configured', message: 'Partner reports are temporarily unavailable.' },
    });
    return;
  }

  const requestedMonth = String(req.query?.month ?? '').trim();
  const month = MONTH_PATTERN.test(requestedMonth) ? requestedMonth : null;

  try {
    const { data, error } = await client.rpc('paqt_partner_report', {
      p_token: token,
      p_month: month,
    });
    if (error) {
      console.error('[paqt] paqt_partner_report failed:', error.message);
      res.status(503).json({
        ok: false,
        error: { code: 'unavailable', message: 'Partner reports are temporarily unavailable.' },
      });
      return;
    }
    if (!data || data.ok !== true) {
      res.status(404).json({
        ok: false,
        error: { code: 'not_found', message: 'This partner link is invalid or has been rotated.' },
      });
      return;
    }
    res.status(200).json(data);
  } catch (err) {
    console.error('[paqt] partner report failed:', err?.message ?? err);
    res.status(503).json({
      ok: false,
      error: { code: 'unavailable', message: 'Partner reports are temporarily unavailable.' },
    });
  }
}
