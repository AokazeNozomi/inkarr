import { useCallback, useEffect, useState } from 'react';
import { ShieldAlert } from 'lucide-react';
import { api, ApiError } from './api/client';
import type { AuthStatus } from './api/types';
import { Layout, type NavTab } from './components/Layout';
import { ErrorBanner } from './components/ui';
import { AuthView } from './views/AuthView';
import { ExtensionsView } from './views/ExtensionsView';
import { LibraryView } from './views/LibraryView';
import { QueueView } from './views/QueueView';
import { SettingsView } from './views/SettingsView';

export function App() {
  const [authStatus, setAuthStatus] = useState<AuthStatus | null>(null);
  const [loadingAuth, setLoadingAuth] = useState(true);
  const [authError, setAuthError] = useState<string | null>(null);
  const [activeTab, setActiveTab] = useState<NavTab>('library');

  const checkAuth = useCallback(async () => {
    setLoadingAuth(true);
    setAuthError(null);
    try {
      const status = await api.getAuthStatus();
      setAuthStatus(status);
    } catch (caught) {
      setAuthError(caught instanceof ApiError ? caught.message : 'Unable to reach Inkarr API.');
    } finally {
      setLoadingAuth(false);
    }
  }, []);

  useEffect(() => {
    void checkAuth();
  }, [checkAuth]);

  async function handleLogout() {
    try {
      await api.logout();
    } finally {
      setAuthStatus((current) =>
        current
          ? { ...current, authenticated: false, username: null }
          : { initialized: true, authenticated: false },
      );
    }
  }

  if (loadingAuth) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0B0D14] text-sm text-slate-400">
        Connecting to Inkarr…
      </div>
    );
  }

  if (authError && !authStatus) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4">
        <div className="w-full max-w-md space-y-4">
          <ErrorBanner message={authError} />
          <button
            type="button"
            onClick={() => void checkAuth()}
            className="w-full rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white hover:bg-indigo-500"
          >
            Retry
          </button>
        </div>
      </div>
    );
  }

  if (authStatus?.authMode === 'external' && !authStatus.authenticated) {
    return (
      <div className="flex min-h-screen items-center justify-center bg-[#0B0D14] px-4 py-12">
        <div className="w-full max-w-md rounded-2xl border border-[#1F2638] bg-[#111520] p-7 shadow-2xl">
          <div className="mb-5 flex items-center gap-3">
            <div className="flex h-11 w-11 items-center justify-center rounded-xl bg-amber-500/15 text-amber-300 ring-1 ring-amber-500/35">
              <ShieldAlert className="h-6 w-6" />
            </div>
            <div>
              <h1 className="text-xl font-semibold text-white">External Authentication Required</h1>
              <p className="text-xs text-slate-400">Managed by your reverse proxy</p>
            </div>
          </div>
          <p className="mb-6 text-sm leading-relaxed text-slate-300">
            Inkarr is configured for external authentication. Sign in through your reverse proxy
            and ensure it forwards the{' '}
            <code className="rounded bg-[#0B0D14] px-1.5 py-0.5 text-xs text-indigo-300">
              Remote-User
            </code>{' '}
            header from an address listed in{' '}
            <code className="rounded bg-[#0B0D14] px-1.5 py-0.5 text-xs text-indigo-300">
              TRUSTED_PROXIES
            </code>
            .
          </p>
          <button
            type="button"
            onClick={() => void checkAuth()}
            className="w-full rounded-lg bg-indigo-600 px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-indigo-500"
          >
            Retry
          </button>
        </div>
      </div>
    );
  }

  if (!authStatus?.initialized) {
    return (
      <AuthView
        mode="setup"
        onAuthenticated={(next) => {
          setAuthStatus(next);
          setActiveTab('library');
        }}
      />
    );
  }

  if (!authStatus.authenticated) {
    return (
      <AuthView
        mode="login"
        onAuthenticated={(next) => {
          setAuthStatus(next);
          setActiveTab('library');
        }}
      />
    );
  }

  return (
    <Layout
      activeTab={activeTab}
      onSelectTab={setActiveTab}
      username={authStatus.username}
      authMode={authStatus.authMode}
      onLogout={() => void handleLogout()}
    >
      {activeTab === 'library' ? <LibraryView /> : null}
      {activeTab === 'queue' ? <QueueView username={authStatus.username} /> : null}
      {activeTab === 'extensions' ? <ExtensionsView /> : null}
      {activeTab === 'settings' ? <SettingsView /> : null}
    </Layout>
  );
}
