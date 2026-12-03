import { describe, expect, it, vi, beforeEach } from 'vitest';
import { render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { PricingPage } from './PricingPage';
import { ToastProvider } from '../contexts/ToastContext';

let session: unknown;
let usage: Record<string, unknown>;

vi.mock('../contexts/AuthContext', () => ({
  useAuth: () => ({ session }),
}));

vi.mock('../contexts/EntitlementContext', () => ({
  useEntitlement: () => ({ usage, loading: false, refresh: async () => undefined }),
}));

function baseUsage(overrides: Record<string, unknown> = {}) {
  return {
    signedIn: true,
    status: 'none',
    billingStatus: 'none',
    planId: null,
    planName: null,
    periodStart: null,
    periodEnd: null,
    cancelAtPeriodEnd: false,
    pendingPlanId: null,
    pendingPlanName: null,
    pendingChangeAt: null,
    pendingChangeKind: null,
    analysis: { used: 0, quota: 0, remaining: 0 },
    draft: { used: 0, quota: 0, remaining: 0 },
    credits: null,
    isTrial: false,
    trialEndsAt: null,
    ...overrides,
  };
}

function renderPage() {
  return render(
    <MemoryRouter>
      <ToastProvider>
        <PricingPage />
      </ToastProvider>
    </MemoryRouter>,
  );
}

describe('PricingPage free trial', () => {
  beforeEach(() => {
    session = { user: { id: 'user-1' } };
    usage = baseUsage();
  });

  it('offers the trial to signed-out visitors', () => {
    session = null;
    usage = baseUsage({ signedIn: false });
    renderPage();

    expect(screen.getByTestId('pricing-trial')).toBeTruthy();
    expect(screen.getByText('Try Paqt before you pay')).toBeTruthy();
    expect(screen.getByText('2 contract reviews')).toBeTruthy();
    expect(screen.getByText('1 contract compose')).toBeTruthy();
    expect(screen.getByRole('link', { name: /Start free trial/ }).getAttribute('href')).toBe(
      '/signup',
    );
    expect(screen.getByText('Is there a free trial?')).toBeTruthy();
  });

  it('shows the remaining days for an active trial', () => {
    const endsAt = Date.now() + 5.5 * 24 * 60 * 60 * 1000;
    usage = baseUsage({
      status: 'trialing',
      planId: 'trial',
      planName: 'Free Trial',
      periodEnd: endsAt,
      trialEndsAt: endsAt,
      analysis: { used: 0, quota: 2, remaining: 2 },
      draft: { used: 0, quota: 1, remaining: 1 },
      isTrial: true,
    });
    renderPage();

    expect(screen.getByText(/You're on the free trial/)).toBeTruthy();
    expect(screen.getByText(/6 days left/)).toBeTruthy();
    expect(screen.getByRole('link', { name: /View your trial/ }).getAttribute('href')).toBe(
      '/dashboard',
    );
  });

  it('points an ended trial back to the plans', () => {
    const endedAt = Date.now() - 24 * 60 * 60 * 1000;
    usage = baseUsage({
      status: 'expired',
      planId: 'trial',
      planName: 'Free Trial',
      periodEnd: endedAt,
      trialEndsAt: endedAt,
      isTrial: true,
    });
    renderPage();

    expect(screen.getByText('Your free trial has ended')).toBeTruthy();
    expect(screen.getByRole('link', { name: /Choose a plan/ }).getAttribute('href')).toBe('#plans');
  });

  it('hides the trial banner once a paid plan is active', () => {
    usage = baseUsage({
      status: 'active',
      billingStatus: 'active',
      planId: 'individual',
      planName: 'Individual',
      periodEnd: Date.now() + 20 * 24 * 60 * 60 * 1000,
      analysis: { used: 0, quota: 5, remaining: 5 },
      draft: { used: 0, quota: 5, remaining: 5 },
    });
    renderPage();

    expect(screen.queryByTestId('pricing-trial')).toBeNull();
  });
});
