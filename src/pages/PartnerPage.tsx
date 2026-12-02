import { useCallback, useEffect, useState, type ReactNode } from 'react';
import { Link, useParams } from 'react-router-dom';
import { ArrowRight, BadgePercent, BarChart3, RefreshCw, ShieldCheck, Users } from 'lucide-react';
import { Button } from '../components/ui/button';
import { Spinner } from '../components/ui/feedback';
import { MarketingFooter } from '../components/MarketingNav';

interface PartnerSummary {
  signups: number;
  paid_customers: number;
  first_purchase_revenue: number;
  commission?: number;
  commission_rate?: number;
  currency: string | null;
  conversion_rate: number;
}

interface PartnerReferral {
  masked_email: string | null;
  signed_up_at: number | null;
  plan_name: string | null;
  amount: number | null;
  currency: string | null;
  commission?: number | null;
  purchased_at: number | null;
  status: 'paid' | 'signed_up';
}

interface PartnerReport {
  ok: boolean;
  agent?: { code: string; name: string };
  summary?: PartnerSummary;
  referrals?: PartnerReferral[];
  generated_at?: number;
  reason?: string;
}

function formatMoney(amount: number | null, currency: string | null): string {
  if (amount == null) {
    return '—';
  }
  const code = (currency ?? 'usd').toUpperCase();
  try {
    return new Intl.NumberFormat(undefined, {
      style: 'currency',
      currency: code,
      maximumFractionDigits: 2,
    }).format(amount / 100);
  } catch {
    return `${(amount / 100).toFixed(2)} ${code}`;
  }
}

function formatPercent(rate: number): string {
  return new Intl.NumberFormat(undefined, {
    style: 'percent',
    maximumFractionDigits: 2,
  }).format(rate);
}

function formatDate(value: number | null): string {
  if (value == null) {
    return '—';
  }
  return new Date(value).toLocaleDateString(undefined, {
    year: 'numeric',
    month: 'short',
    day: 'numeric',
  });
}

function setNoIndex() {
  const tag = document.createElement('meta');
  tag.name = 'robots';
  tag.content = 'noindex,nofollow';
  tag.dataset.paqtPartner = 'true';
  document.head.appendChild(tag);
  return () => {
    tag.remove();
  };
}

/**
 * Public, read-only partner dashboard.
 *
 * The token in the path is the only credential. The server validates its hash
 * and returns one agent's masked aggregate, so this page never talks to Supabase
 * directly and cannot read another agent's referrals.
 */
export function PartnerPage() {
  const { token } = useParams<{ token: string }>();
  const [report, setReport] = useState<PartnerReport | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);

  useEffect(() => setNoIndex(), []);

  const load = useCallback(async () => {
    if (!token) {
      setError('This partner link is missing its access token.');
      setLoading(false);
      return;
    }
    setLoading(true);
    setError(null);
    try {
      const response = await fetch(`/api/partner/report/${encodeURIComponent(token)}`, {
        headers: { accept: 'application/json' },
      });
      const body = (await response.json().catch(() => null)) as PartnerReport | null;
      if (!response.ok || !body?.ok) {
        setError(
          response.status === 404
            ? 'This partner link is invalid or has been rotated. Ask Paqt for a new link.'
            : 'Could not load your referral report right now. Try again in a moment.',
        );
        setReport(null);
        return;
      }
      setReport(body);
    } catch {
      setError('Could not reach Paqt. Check your connection and try again.');
      setReport(null);
    } finally {
      setLoading(false);
    }
  }, [token]);

  useEffect(() => {
    void load();
  }, [load]);

  const commissionRate = report?.summary?.commission_rate ?? 0.25;

  return (
    <div className="flex min-h-[100dvh] flex-col bg-background">
      <div className="relative flex-1 overflow-hidden">
        <div
          className="pointer-events-none absolute inset-0 bg-[radial-gradient(110%_60%_at_50%_-10%,hsl(var(--primary)/0.09),transparent)]"
          aria-hidden="true"
        />
        <div className="relative mx-auto w-full max-w-4xl px-4 py-12 sm:py-16">
          <div className="flex flex-wrap items-center justify-between gap-4">
            <Link to="/" className="flex items-center gap-2.5" aria-label="Paqt home">
              <img
                src="/assets/Logo-Variant-Transparent.png"
                alt="Paqt logo"
                className="size-8 object-contain"
              />
              <span className="text-xl font-semibold tracking-tight text-foreground">Paqt</span>
            </Link>
            <span className="flex items-center gap-1.5 text-xs font-medium text-muted-foreground">
              <ShieldCheck className="size-3.5" aria-hidden="true" />
              Read-only partner view
            </span>
          </div>

          {loading ? (
            <div className="mt-16 flex flex-col items-center gap-3 text-sm text-muted-foreground">
              <Spinner className="size-5 text-primary" />
              Loading your referrals…
            </div>
          ) : error ? (
            <div className="card mx-auto mt-12 max-w-lg p-8 text-center">
              <h1 className="text-lg font-semibold text-foreground">Link unavailable</h1>
              <p className="mt-2 text-sm leading-relaxed text-muted-foreground">{error}</p>
              <Button variant="outline" className="mt-6" onClick={() => void load()}>
                <RefreshCw className="size-4" aria-hidden="true" />
                Try again
              </Button>
            </div>
          ) : report?.ok && report.agent && report.summary ? (
            <div className="mt-10 animate-fade-in-up">
              <div className="flex flex-wrap items-end justify-between gap-3">
                <div>
                  <p className="text-xs font-semibold uppercase tracking-wider text-primary">
                    Partner report
                  </p>
                  <h1 className="mt-1 text-2xl font-semibold tracking-tight text-foreground">
                    {report.agent.name}
                  </h1>
                  <p className="mt-1 text-sm text-muted-foreground">
                    Referral code{' '}
                    <code className="rounded bg-muted px-1.5 py-0.5 text-xs">{report.agent.code}</code>
                  </p>
                </div>
                <Button variant="outline" size="sm" onClick={() => void load()}>
                  <RefreshCw className="size-4" aria-hidden="true" />
                  Refresh
                </Button>
              </div>

              <div className="mt-6 grid gap-3 sm:grid-cols-2 lg:grid-cols-5">
                <Stat icon={<Users className="size-4" />} label="Signups" value={String(report.summary.signups)} />
                <Stat
                  icon={<ShieldCheck className="size-4" />}
                  label="Paid customers"
                  value={String(report.summary.paid_customers)}
                />
                <Stat
                  icon={<BarChart3 className="size-4" />}
                  label="First-purchase revenue"
                  value={formatMoney(report.summary.first_purchase_revenue, report.summary.currency)}
                />
                <Stat
                  icon={<BadgePercent className="size-4" />}
                  label={`Commission (${formatPercent(commissionRate)})`}
                  value={formatMoney(report.summary.commission ?? 0, report.summary.currency)}
                />
                <Stat
                  icon={<ArrowRight className="size-4" />}
                  label="Conversion"
                  value={`${report.summary.conversion_rate.toFixed(1)}%`}
                />
              </div>

              <div className="card mt-6 overflow-hidden">
                <div className="flex flex-wrap items-center justify-between gap-2 border-b border-border px-4 py-3">
                  <h2 className="text-sm font-semibold text-foreground">Referred customers</h2>
                  <span className="text-xs text-muted-foreground">
                    Emails are masked. First subscription purchase only. Commission:{' '}
                    {formatPercent(commissionRate)} of the first payment.
                  </span>
                </div>

                {report.referrals && report.referrals.length > 0 ? (
                  <div className="overflow-x-auto">
                    <table className="w-full min-w-[760px] text-left text-sm">
                      <thead className="bg-muted/40 text-xs uppercase tracking-wide text-muted-foreground">
                        <tr>
                          <th className="px-4 py-2.5 font-medium">Customer</th>
                          <th className="px-4 py-2.5 font-medium">Signed up</th>
                          <th className="px-4 py-2.5 font-medium">Plan</th>
                          <th className="px-4 py-2.5 font-medium">First purchase</th>
                          <th className="px-4 py-2.5 font-medium">Commission</th>
                          <th className="px-4 py-2.5 font-medium">Status</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-border">
                        {report.referrals.map((row, index) => (
                          <tr key={`${row.masked_email ?? 'referral'}-${index}`}>
                            <td className="px-4 py-3 font-medium text-foreground">
                              {row.masked_email ?? 'Hidden'}
                            </td>
                            <td className="px-4 py-3 text-muted-foreground">
                              {formatDate(row.signed_up_at)}
                            </td>
                            <td className="px-4 py-3 text-muted-foreground">
                              {row.plan_name ?? '—'}
                            </td>
                            <td className="px-4 py-3 text-muted-foreground">
                              {row.status === 'paid'
                                ? `${formatMoney(row.amount, row.currency)} · ${formatDate(row.purchased_at)}`
                                : '—'}
                            </td>
                            <td className="px-4 py-3 font-medium text-foreground">
                              {row.status === 'paid'
                                ? formatMoney(row.commission ?? 0, row.currency)
                                : '—'}
                            </td>
                            <td className="px-4 py-3">
                              {row.status === 'paid' ? (
                                <span className="rounded-full bg-low-500/10 px-2 py-0.5 text-xs font-medium text-low-700 dark:text-low-500">
                                  Paid
                                </span>
                              ) : (
                                <span className="rounded-full bg-muted px-2 py-0.5 text-xs font-medium text-muted-foreground">
                                  Signed up
                                </span>
                              )}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                ) : (
                  <p className="px-4 py-10 text-center text-sm text-muted-foreground">
                    No referrals yet. Share your link and new signups will appear here.
                  </p>
                )}
              </div>

              {report.generated_at ? (
                <p className="mt-4 text-center text-xs text-muted-foreground">
                  Updated {new Date(report.generated_at).toLocaleString()}
                </p>
              ) : null}
            </div>
          ) : null}
        </div>
      </div>
      <MarketingFooter />
    </div>
  );
}

function Stat({ icon, label, value }: { icon: ReactNode; label: string; value: string }) {
  return (
    <div className="card p-4">
      <div className="flex items-center gap-2 text-xs font-medium text-muted-foreground">
        <span className="text-primary">{icon}</span>
        {label}
      </div>
      <p className="mt-2 text-2xl font-semibold tracking-tight text-foreground">{value}</p>
    </div>
  );
}
