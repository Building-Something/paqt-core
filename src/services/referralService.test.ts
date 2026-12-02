import { beforeEach, describe, expect, it } from 'vitest';
import {
  REFERRAL_STORAGE_KEY,
  REFERRAL_WINDOW_MS,
  captureReferralFromLocation,
  clearStoredReferral,
  getStoredReferral,
  normalizeReferralCode,
  parseReferralFromUrl,
  storeReferral,
  stripReferralFromUrl,
} from './referralService';

const NOW = 1_800_000_000_000;

function memoryStorage() {
  const map = new Map<string, string>();
  return {
    getItem: (key: string) => map.get(key) ?? null,
    setItem: (key: string, value: string) => {
      map.set(key, value);
    },
    removeItem: (key: string) => {
      map.delete(key);
    },
  };
}

describe('normalizeReferralCode', () => {
  it('lowercases and trims a valid code', () => {
    expect(normalizeReferralCode('  Smiti  ')).toBe('smiti');
  });

  it('accepts digits, underscores and hyphens', () => {
    expect(normalizeReferralCode('agent_7-test')).toBe('agent_7-test');
  });

  it('rejects empty, too short, and unsafe values', () => {
    expect(normalizeReferralCode('')).toBeNull();
    expect(normalizeReferralCode('a')).toBeNull();
    expect(normalizeReferralCode('has space')).toBeNull();
    expect(normalizeReferralCode('<script>')).toBeNull();
    expect(normalizeReferralCode(null)).toBeNull();
  });
});

describe('parseReferralFromUrl', () => {
  it('reads the documented ?ref= form', () => {
    expect(parseReferralFromUrl({ pathname: '/', search: '?ref=smiti' })).toEqual({
      code: 'smiti',
      source: 'query',
    });
  });

  it('accepts the shorthand ?=smiti form', () => {
    expect(parseReferralFromUrl({ pathname: '/', search: '?=smiti' })).toEqual({
      code: 'smiti',
      source: 'short',
    });
  });

  it('reads a /r/<code> link', () => {
    expect(parseReferralFromUrl({ pathname: '/r/Smiti/', search: '' })).toEqual({
      code: 'smiti',
      source: 'path',
    });
  });

  it('ignores a malformed code rather than forwarding it', () => {
    expect(parseReferralFromUrl({ pathname: '/', search: '?ref=not%20a%20code' })).toBeNull();
  });
});

describe('first-touch storage', () => {
  it('keeps the first code and never overwrites it with a later click', () => {
    const storage = memoryStorage();
    const first = storeReferral('smiti', 'query', NOW, storage);
    const second = storeReferral('other', 'query', NOW + 1_000, storage);

    expect(first?.code).toBe('smiti');
    expect(second?.code).toBe('smiti');
    expect(getStoredReferral(NOW + 2_000, storage)?.code).toBe('smiti');
  });

  it('expires the attribution after 60 days and clears it', () => {
    const storage = memoryStorage();
    storeReferral('smiti', 'query', NOW, storage);

    expect(getStoredReferral(NOW + REFERRAL_WINDOW_MS - 1, storage)?.code).toBe('smiti');
    expect(getStoredReferral(NOW + REFERRAL_WINDOW_MS, storage)).toBeNull();
    expect(storage.getItem(REFERRAL_STORAGE_KEY)).toBeNull();
  });

  it('lets a fresh click start a new attribution after expiry', () => {
    const storage = memoryStorage();
    storeReferral('smiti', 'query', NOW, storage);
    expect(getStoredReferral(NOW + REFERRAL_WINDOW_MS, storage)).toBeNull();

    const fresh = storeReferral('other', 'query', NOW + REFERRAL_WINDOW_MS, storage);
    expect(fresh?.code).toBe('other');
  });

  it('clears on demand after signup', () => {
    const storage = memoryStorage();
    storeReferral('smiti', 'query', NOW, storage);
    clearStoredReferral(storage);
    expect(getStoredReferral(NOW, storage)).toBeNull();
  });
});

describe('stripReferralFromUrl', () => {
  it('removes the tracking parameter but keeps unrelated ones', () => {
    expect(stripReferralFromUrl({ pathname: '/', search: '?ref=smiti&utm=email' })).toBe(
      '/?utm=email',
    );
  });

  it('removes the shorthand empty-key parameter', () => {
    expect(stripReferralFromUrl({ pathname: '/pricing', search: '?=smiti' })).toBe('/pricing');
  });

  it('collapses a /r/ link to the home page', () => {
    expect(stripReferralFromUrl({ pathname: '/r/smiti', search: '', hash: '' })).toBe('/');
  });
});

describe('captureReferralFromLocation', () => {
  beforeEach(() => {
    window.localStorage.clear();
    window.history.replaceState({}, '', '/');
  });

  it('captures a query code and cleans the address bar', () => {
    window.history.replaceState({}, '', '/?ref=smiti&utm=email');

    const captured = captureReferralFromLocation(NOW);

    expect(captured?.code).toBe('smiti');
    expect(getStoredReferral(NOW)?.code).toBe('smiti');
    expect(window.location.search).toBe('?utm=email');
  });

  it('captures a direct /r/ visit and navigates to the home path', () => {
    window.history.replaceState({}, '', '/r/smiti');

    const captured = captureReferralFromLocation(NOW);

    expect(captured?.code).toBe('smiti');
    expect(window.location.pathname).toBe('/');
  });
});
