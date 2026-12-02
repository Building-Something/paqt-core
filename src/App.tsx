import { useEffect } from 'react';
import { BrowserRouter, Navigate, Route, Routes, useParams } from 'react-router-dom';
import { AnalysisProvider } from './contexts/AnalysisContext';
import { ThemeProvider } from './contexts/ThemeContext';
import { AuthProvider } from './contexts/AuthContext';
import { EntitlementProvider } from './contexts/EntitlementContext';
import { ToastProvider } from './contexts/ToastContext';
import { UpgradeProvider } from './components/UpgradeDialog';
import { AppShell } from './components/AppShell';
import { AppErrorBoundary } from './components/AppErrorBoundary';
import { RequireAuth } from './components/RequireAuth';
import { DashboardPage } from './pages/DashboardPage';
import { AnalyzeHubPage } from './pages/AnalyzeHubPage';
import { AnalysisPage } from './pages/AnalysisPage';
import { GeneratePage } from './pages/GeneratePage';
import { AboutPage } from './pages/AboutPage';
import { SettingsPage } from './pages/SettingsPage';
import { PrivacyPage } from './pages/PrivacyPage';
import { LandingPage } from './pages/LandingPage';
import { FeaturesPage } from './pages/FeaturesPage';
import { PricingPage } from './pages/PricingPage';
import { AuthPage } from './pages/AuthPage';
import { PartnerPage } from './pages/PartnerPage';
import { normalizeReferralCode, storeReferral } from './services/referralService';

/**
 * Client-side fallback for `/r/<code>`. The initial page load is captured in
 * `main.tsx` before React mounts; this only matters if the route is reached by
 * an in-app navigation.
 */
function ReferralRedirect() {
  const { code } = useParams<{ code: string }>();
  useEffect(() => {
    const normalized = normalizeReferralCode(code);
    if (normalized) {
      storeReferral(normalized, 'path');
    }
  }, [code]);
  return <Navigate to="/" replace />;
}

export default function App() {
  return (
    <ThemeProvider>
      <BrowserRouter>
        <AuthProvider>
          <ToastProvider>
            <EntitlementProvider>
              <UpgradeProvider>
                <AnalysisProvider>
                  <AppErrorBoundary>
                      <Routes>
                      <Route path="/" element={<LandingPage />} />
                      <Route path="/features" element={<FeaturesPage />} />
                      <Route path="/pricing" element={<PricingPage />} />
                      <Route path="/about" element={<AboutPage />} />
                      <Route path="/privacy" element={<PrivacyPage />} />
                      <Route path="/signin" element={<AuthPage key="signin" mode="signin" />} />
                      <Route path="/signup" element={<AuthPage key="signup" mode="signup" />} />
                      <Route path="/partner/:token" element={<PartnerPage />} />
                      <Route path="/r/:code" element={<ReferralRedirect />} />
                      <Route
                        element={
                          <RequireAuth>
                            <AppShell />
                          </RequireAuth>
                        }
                      >
                        <Route path="/dashboard" element={<DashboardPage />} />
                        <Route path="/analysis" element={<AnalysisPage />} />
                        <Route path="/generate" element={<GeneratePage />} />
                        <Route path="/analyze" element={<AnalyzeHubPage />} />
                        <Route path="/settings" element={<SettingsPage />} />
                      </Route>
                      <Route path="*" element={<Navigate to="/" replace />} />
                    </Routes>
                    </AppErrorBoundary>
                  </AnalysisProvider>
              </UpgradeProvider>
            </EntitlementProvider>
          </ToastProvider>
        </AuthProvider>
      </BrowserRouter>
    </ThemeProvider>
  );
}