import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { BookText, ExternalLink, FolderOpen, RefreshCw, Save } from 'lucide-react';
import { api, ApiError } from '../api/client';
import type { InkarrSettings } from '../api/types';
import { Badge, ErrorBanner, NoticeBanner } from '../components/ui';

const DOCS_URL = 'https://aokazenozomi.github.io/inkarr/';

export function SettingsView() {
  const [settings, setSettings] = useState<InkarrSettings | null>(null);
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const loadSettings = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const data = await api.getSettings();
      setSettings(data);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to load settings.');
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void loadSettings();
  }, [loadSettings]);

  async function handleSave(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!settings) return;
    setSaving(true);
    setError(null);
    setNotice(null);
    try {
      const updated = await api.updateSettings({
        autoHydrateAniList: settings.autoHydrateAniList,
      });
      setSettings(updated);
      setNotice('Settings saved.');
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to save settings.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Settings</h1>
          <p className="mt-1 text-sm text-slate-400">
            Packaging and hydration defaults plus read-only integration status. Endpoints, paths, and secrets are managed via environment variables.
          </p>
        </div>
        <div className="flex flex-wrap gap-2">
          <a
            href="/api-docs"
            target="_blank"
            rel="noreferrer"
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-indigo-300 transition hover:bg-[#192033]"
          >
            API Docs (/api-docs)
            <ExternalLink className="h-3.5 w-3.5" />
          </a>
          <a
            href={DOCS_URL}
            target="_blank"
            rel="noreferrer"
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033]"
          >
            <BookText className="h-3.5 w-3.5" />
            Documentation
          </a>
          <button
            type="button"
            onClick={() => void loadSettings()}
            disabled={loading}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
            Refresh
          </button>
        </div>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {loading && !settings ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading settings…
        </div>
      ) : settings ? (
        <>
          <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
            <div className="mb-4 flex items-center justify-between gap-2">
              <div>
                <h2 className="text-base font-semibold text-white">Integration Status</h2>
                <p className="mt-0.5 text-xs text-slate-400">
                  Read-only view of environment-configured service endpoints.
                </p>
              </div>
              {typeof settings.runnerHealthy === 'boolean' ? (
                <Badge tone={settings.runnerHealthy ? 'emerald' : 'rose'}>
                  Runner: {settings.runnerHealthy ? 'Healthy' : 'Unreachable'}
                </Badge>
              ) : null}
            </div>

            {settings.integrations.length === 0 ? (
              <p className="text-xs text-slate-500">No integration status entries reported.</p>
            ) : (
              <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
                {settings.integrations.map((integration) => (
                  <div
                    key={integration.id}
                    className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-sm font-medium text-white">{integration.name}</span>
                      <Badge
                        tone={
                          integration.configured && integration.enabled
                            ? 'emerald'
                            : integration.configured
                              ? 'amber'
                              : 'neutral'
                        }
                      >
                        {integration.status ??
                          (integration.configured
                            ? integration.enabled
                              ? 'Connected'
                              : 'Missing Secret'
                            : 'Not Configured')}
                      </Badge>
                    </div>
                    {integration.envVar ? (
                      <p className="mt-1.5 font-mono text-[10px] uppercase tracking-wide text-indigo-300/80">
                        {integration.envVar}
                      </p>
                    ) : null}
                    {integration.endpoint ? (
                      <p className="mt-1 truncate font-mono text-[11px] text-slate-400">
                        {integration.endpoint}
                      </p>
                    ) : null}
                    {integration.note ? (
                      <p className="mt-1 text-[11px] text-slate-500">{integration.note}</p>
                    ) : null}
                  </div>
                ))}
              </div>
            )}

            <div className="mt-4 grid grid-cols-1 gap-3 border-t border-[#1F2638] pt-4 sm:grid-cols-2">
              <div className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5">
                <div className="flex items-center justify-between gap-2">
                  <span className="inline-flex items-center gap-1.5 text-sm font-medium text-white">
                    <FolderOpen className="h-4 w-4 text-slate-400" />
                    Manga Library Directory
                  </span>
                  <Badge>Read-only</Badge>
                </div>
                <p className="mt-1.5 font-mono text-[10px] uppercase tracking-wide text-indigo-300/80">
                  MANGA_DIR
                </p>
                <p className="mt-1 truncate font-mono text-[11px] text-slate-400">
                  {settings.mangaPath}
                </p>
              </div>

              <div className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5">
                <div className="flex items-center justify-between gap-2">
                  <span className="inline-flex items-center gap-1.5 text-sm font-medium text-white">
                    <FolderOpen className="h-4 w-4 text-slate-400" />
                    Doujinshi Library Directory
                  </span>
                  <Badge>Read-only</Badge>
                </div>
                <p className="mt-1.5 font-mono text-[10px] uppercase tracking-wide text-indigo-300/80">
                  DOUJINSHI_DIR
                </p>
                <p className="mt-1 truncate font-mono text-[11px] text-slate-400">
                  {settings.doujinshiPath}
                </p>
              </div>
            </div>
          </section>

          <form onSubmit={handleSave} className="space-y-6 rounded-xl border border-[#1F2638] bg-[#111520] p-5">
            <div>
              <h2 className="text-base font-semibold text-white">Library Pipeline Preferences</h2>
              <p className="mt-0.5 text-xs text-slate-400">
                Runtime defaults persisted in Inkarr&apos;s settings database.
              </p>
            </div>

            <div className="grid grid-cols-1 gap-4">
              <label className="flex items-center justify-between rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3 text-sm">
                <span className="text-slate-200">Auto-hydrate AniList metadata</span>
                <input
                  type="checkbox"
                  checked={settings.autoHydrateAniList}
                  onChange={(event) =>
                    setSettings({ ...settings, autoHydrateAniList: event.target.checked })
                  }
                  className="h-4 w-4 accent-indigo-500"
                />
              </label>
            </div>

            <div className="flex justify-end border-t border-[#1F2638] pt-4">
              <button
                type="submit"
                disabled={saving}
                className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
              >
                <Save className="h-4 w-4" />
                {saving ? 'Saving…' : 'Save Settings'}
              </button>
            </div>
          </form>
        </>
      ) : null}
    </div>
  );
}
