/**
 * First-touch referral capture.
 *
 * A marketing agent's link carries a short code (`?ref=smiti`, `?=smiti`, or
 * `/r/smiti`). The FIRST code a browser ever sees wins and is kept for 60 days;
 * later clicks never overwrite it. The stored code is forwarded to Supabase as
 * signup metadata and the database writes the immutable attribution row.
 *
 * Nothing here talks to the database: capture must keep working on the public
 * marketing pages, long before a user has a session.
 */

export const REFERRAL_STORAGE_KEY = 'paqt.referral.v1';
/** First-touch attribution lasts 60 days from the original click. */
export const REFERRAL_WINDOW_MS = 60 * 24 * 60 * 60 * 1000;

export type ReferralSource = 'query' | 'path' | 'short';

export interface StoredReferral {
  code: string;
  /** ms epoch of the first click that carried the code. */
  clickedAt: number;
  source: ReferralSource;
}

interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

function defaultStorage(): StorageLike | null {
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}

/**
 * Codes are deliberately conservative: lowercase letters, digits, `_` and `-`,
 * 2–40 characters. Matching the database constraint here means a malformed
 * tracking parameter is ignored instead of being sent to signup and dropped.
 */
export function normalizeReferralCode(value: string | null | undefined): string | null {
  if (typeof value !== 'string') {
    return null;
  }
  const code = value.trim().toLowerCase();
  return /^[a-z0-9][a-z0-9_-]{1,39}$/.test(code) ? code : null;
}

function isStoredReferral(value: unknown): value is StoredReferral {
  if (!value || typeof value !== 'object') {
    return false;
  }
  const candidate = value as Partial<StoredReferral>;
  return (
    typeof candidate.code === 'string' &&
    normalizeReferralCode(candidate.code) === candidate.code &&
    typeof candidate.clickedAt === 'number' &&
    Number.isFinite(candidate.clickedAt)
  );
}

function readStored(storage: StorageLike | null): StoredReferral | null {
  if (!storage) {
    return null;
  }
  try {
    const raw = storage.getItem(REFERRAL_STORAGE_KEY);
    if (!raw) {
      return null;
    }
    const parsed: unknown = JSON.parse(raw);
    return isStoredReferral(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

function writeStored(storage: StorageLike | null, referral: StoredReferral): void {
  if (!storage) {
    return;
  }
  try {
    storage.setItem(REFERRAL_STORAGE_KEY, JSON.stringify(referral));
  } catch {
    // Private mode / quota: attribution is best-effort, never a signup blocker.
  }
}

/**
 * Returns the stored referral while it is still inside the 60-day window, and
 * clears it once it has expired so a fresh click can start a new attribution.
 */
export function getStoredReferral(
  now = Date.now(),
  storage: StorageLike | null = defaultStorage(),
): StoredReferral | null {
  const referral = readStored(storage);
  if (!referral) {
    return null;
  }
  if (referral.clickedAt + REFERRAL_WINDOW_MS <= now) {
    try {
      storage?.removeItem(REFERRAL_STORAGE_KEY);
    } catch {
      // Best-effort.
    }
    return null;
  }
  return referral;
}

/**
 * Stores a referral only when there is no live first-touch record. An existing
 * record always wins, which is what makes attribution first-touch rather than
 * last-click.
 */
export function storeReferral(
  code: string,
  source: ReferralSource = 'query',
  now = Date.now(),
  storage: StorageLike | null = defaultStorage(),
): StoredReferral | null {
  const normalized = normalizeReferralCode(code);
  if (!normalized) {
    return null;
  }
  const existing = getStoredReferral(now, storage);
  if (existing) {
    return existing;
  }
  const referral: StoredReferral = { code: normalized, clickedAt: now, source };
  writeStored(storage, referral);
  return referral;
}

export function clearStoredReferral(storage: StorageLike | null = defaultStorage()): void {
  try {
    storage?.removeItem(REFERRAL_STORAGE_KEY);
  } catch {
    // Best-effort.
  }
}

interface LocationLike {
  pathname: string;
  search: string;
  hash?: string;
}

/**
 * Reads a tracking code out of a URL without touching storage.
 *
 * `?=smiti` parses to an empty parameter name with the value `smiti`, which is
 * why that form is accepted alongside the documented `?ref=` and `/r/`.
 */
export function parseReferralFromUrl(
  location: LocationLike,
): { code: string; source: ReferralSource } | null {
  const fromPath = /^\/r\/([^/]+)\/?$/.exec(location.pathname);
  if (fromPath) {
    const code = normalizeReferralCode(decodeURIComponent(fromPath[1]));
    if (code) {
      return { code, source: 'path' };
    }
  }

  const params = new URLSearchParams(location.search);
  for (const key of ['ref', 'r', '']) {
    const code = normalizeReferralCode(params.get(key));
    if (code) {
      return { code, source: key === '' ? 'short' : 'query' };
    }
  }
  return null;
}

/** Removes the tracking parameter (or `/r/` segment) so the URL can be shared cleanly. */
export function stripReferralFromUrl(location: LocationLike): string {
  const params = new URLSearchParams(location.search);
  params.delete('ref');
  params.delete('r');
  params.delete('');

  const pathname = /^\/r\/[^/]+\/?$/.test(location.pathname) ? '/' : location.pathname;
  const search = params.toString();
  return `${pathname}${search ? `?${search}` : ''}${location.hash ?? ''}`;
}

/**
 * Captures the code on app start. Called from `main.tsx` before React mounts, so
 * even a direct visit to `/r/<code>` is recorded without a loading flash.
 */
export function captureReferralFromLocation(
  now = Date.now(),
  storage: StorageLike | null = defaultStorage(),
): StoredReferral | null {
  let url: URL;
  try {
    url = new URL(window.location.href);
  } catch {
    return getStoredReferral(now, storage);
  }

  const found = parseReferralFromUrl(url);
  const stored = found ? storeReferral(found.code, found.source, now, storage) : null;

  if (found) {
    const clean = stripReferralFromUrl(url);
    const current = `${url.pathname}${url.search}${url.hash}`;
    if (clean !== current) {
      try {
        window.history.replaceState(window.history.state, '', clean);
      } catch {
        // History is unavailable in some embedded webviews; capture still worked.
      }
    }
  }

  return stored ?? getStoredReferral(now, storage);
}
