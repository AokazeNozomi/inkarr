import { useCallback, useEffect, useState, type FormEvent } from 'react';
import {
  AlertTriangle,
  CheckCircle2,
  Globe,
  Plus,
  RefreshCw,
  ShieldAlert,
  ShieldCheck,
  Trash2,
} from 'lucide-react';
import { api, ApiError, formatShortSha } from '../api/client';
import {
  EXTENSION_ECOSYSTEMS,
  type ExtensionBundle,
  type ExtensionEcosystem,
  type ExtensionRepo,
  type ExtensionTrustStatus,
} from '../api/types';
import { Badge, ErrorBanner, Modal, NoticeBanner, type BadgeTone } from '../components/ui';

function trustBadge(status: ExtensionTrustStatus): { label: string; tone: BadgeTone } {
  switch (status) {
    case 'approved':
      return { label: 'Approved', tone: 'emerald' };
    case 'pending_approval':
      return { label: 'Pending Approval', tone: 'amber' };
    case 'digest_changed':
      return { label: 'Digest Changed', tone: 'rose' };
    case 'disabled':
      return { label: 'Disabled', tone: 'neutral' };
    default:
      return { label: 'Pending Approval', tone: 'amber' };
  }
}

export function ExtensionsView() {
  const [repos, setRepos] = useState<ExtensionRepo[]>([]);
  const [extensions, setExtensions] = useState<ExtensionBundle[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const [repoName, setRepoName] = useState('');
  const [repoUrl, setRepoUrl] = useState('');
  const [repoEcosystem, setRepoEcosystem] = useState<ExtensionEcosystem>('aidoku');
  const [addingRepo, setAddingRepo] = useState(false);

  const [reviewBundle, setReviewBundle] = useState<ExtensionBundle | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);

  const loadExtensions = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const [repoItems, bundleItems] = await Promise.all([
        api.getExtensionRepos(),
        api.getExtensions(),
      ]);
      setRepos(repoItems);
      setExtensions(bundleItems);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to load extensions.');
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void loadExtensions();
  }, [loadExtensions]);

  async function handleAddRepo(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!repoName.trim() || !repoUrl.trim()) return;
    setAddingRepo(true);
    setError(null);
    setNotice(null);
    try {
      const created = await api.addExtensionRepo({
        name: repoName.trim(),
        indexUrl: repoUrl.trim(),
        ecosystem: repoEcosystem,
      });
      setRepos((current) => [...current, created]);
      setRepoName('');
      setRepoUrl('');
      setNotice(`Added ${created.ecosystem} repository "${created.name}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to add repository.');
    } finally {
      setAddingRepo(false);
    }
  }

  async function handleSyncRepo(repo: ExtensionRepo) {
    setBusyId(repo.id);
    setError(null);
    setNotice(null);
    try {
      const synced = await api.syncExtensionRepo(repo.id);
      setExtensions((current) => {
        const byId = new Map(current.map((item) => [item.id, item]));
        for (const item of synced) {
          byId.set(item.id, item);
        }
        return Array.from(byId.values());
      });
      setNotice(`Synced repository "${repo.name}" (${synced.length} bundle${synced.length === 1 ? '' : 's'}).`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to sync repository.');
    } finally {
      setBusyId(null);
    }
  }

  async function handleDeleteRepo(repo: ExtensionRepo) {
    setBusyId(repo.id);
    setError(null);
    setNotice(null);
    try {
      await api.deleteExtensionRepo(repo.id);
      setRepos((current) => current.filter((item) => item.id !== repo.id));
      setExtensions((current) => current.filter((item) => item.repoId !== repo.id));
      setReviewBundle((current) => (current?.repoId === repo.id ? null : current));
      setNotice(`Removed repository "${repo.name}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to remove repository.');
    } finally {
      setBusyId(null);
    }
  }

  async function handleInstall(bundle: ExtensionBundle) {
    setBusyId(bundle.id);
    setError(null);
    setNotice(null);
    try {
      const installed = await api.installExtension(bundle.id);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? installed : item)),
      );
      if (installed.trustStatus === 'pending_approval' || installed.trustStatus === 'digest_changed') {
        setReviewBundle(installed);
      } else {
        setNotice(`Installed "${installed.name}".`);
      }
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to install extension bundle.');
    } finally {
      setBusyId(null);
    }
  }

  async function handleApprove(bundle: ExtensionBundle) {
    setBusyId(bundle.id);
    setError(null);
    setNotice(null);
    try {
      const updated = await api.approveExtension(bundle.id, bundle.sha256);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      setReviewBundle(null);
      setNotice(`Approved "${bundle.name}" (${formatShortSha(bundle.sha256)}).`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to approve extension.');
    } finally {
      setBusyId(null);
    }
  }

  async function handleDisable(bundle: ExtensionBundle) {
    setBusyId(bundle.id);
    setError(null);
    setNotice(null);
    try {
      const updated = await api.disableExtension(bundle.id);
      setExtensions((current) =>
        current.map((item) => (item.id === bundle.id ? updated : item)),
      );
      setReviewBundle(null);
      setNotice(`Disabled "${bundle.name}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to disable extension.');
    } finally {
      setBusyId(null);
    }
  }

  const awaitingReview = extensions.filter(
    (item) => item.trustStatus === 'pending_approval' || item.trustStatus === 'digest_changed',
  );

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Extensions</h1>
          <p className="mt-1 text-sm text-slate-400">
            Manage multi-ecosystem repositories (Aidoku, Paperback, Mangayomi, Tachi) gated by{' '}
            <span className="font-medium text-slate-200">UnisourceTrustGate</span> SHA-256 verification.
          </p>
        </div>
        <button
          type="button"
          onClick={() => void loadExtensions()}
          disabled={loading}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
          Refresh
        </button>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {awaitingReview.length > 0 ? (
        <div className="flex items-start gap-3 rounded-xl border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-amber-200">
          <AlertTriangle className="mt-0.5 h-5 w-5 shrink-0" />
          <div>
            <p className="font-medium">
              {awaitingReview.length} extension bundle{awaitingReview.length === 1 ? '' : 's'} require Trust Gate approval
            </p>
            <p className="mt-0.5 text-xs text-amber-200/80">
              Bundles cannot execute inside inkarr-runner until you verify their SHA-256 digest, ecosystem, and content rating.
            </p>
          </div>
        </div>
      ) : null}

      <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
        <h2 className="text-base font-semibold text-white">Extension Repositories</h2>
        <form onSubmit={handleAddRepo} className="mt-4 grid grid-cols-1 gap-3 sm:grid-cols-[1fr_2fr_auto_auto]">
          <input
            type="text"
            required
            value={repoName}
            onChange={(event) => setRepoName(event.target.value)}
            placeholder="Repository name"
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
          />
          <input
            type="url"
            required
            value={repoUrl}
            onChange={(event) => setRepoUrl(event.target.value)}
            placeholder="https://example.org/extensions/index.json"
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
          />
          <select
            aria-label="Repository ecosystem"
            value={repoEcosystem}
            onChange={(event) => setRepoEcosystem(event.target.value as ExtensionEcosystem)}
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
          >
            {EXTENSION_ECOSYSTEMS.map((eco) => (
              <option key={eco} value={eco}>
                {eco}
              </option>
            ))}
          </select>
          <button
            type="submit"
            disabled={addingRepo}
            className="inline-flex items-center justify-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
          >
            <Plus className="h-4 w-4" />
            Add Repo
          </button>
        </form>

        {repos.length === 0 ? (
          <p className="mt-5 text-center text-xs text-slate-500">No extension repositories configured.</p>
        ) : (
          <ul className="mt-4 divide-y divide-[#1F2638]">
            {repos.map((repo) => (
              <li key={repo.id} className="flex items-center justify-between gap-4 py-3">
                <div className="min-w-0">
                  <div className="flex flex-wrap items-center gap-2">
                    <p className="truncate text-sm font-medium text-white">{repo.name}</p>
                    <Badge tone="indigo">{repo.ecosystem}</Badge>
                  </div>
                  <p className="truncate text-xs text-slate-400">{repo.indexUrl}</p>
                </div>
                <div className="flex shrink-0 items-center gap-2">
                  <button
                    type="button"
                    disabled={busyId === repo.id}
                    onClick={() => void handleSyncRepo(repo)}
                    aria-label={`Sync repository ${repo.name}`}
                    className="inline-flex items-center gap-1 rounded-lg border border-[#263049] px-2.5 py-1.5 text-xs text-slate-300 transition hover:border-indigo-500/40 hover:bg-indigo-500/10 hover:text-indigo-200 disabled:opacity-50"
                  >
                    <RefreshCw className="h-3.5 w-3.5" />
                    Sync
                  </button>
                  <button
                    type="button"
                    disabled={busyId === repo.id}
                    onClick={() => void handleDeleteRepo(repo)}
                    aria-label={`Remove repository ${repo.name}`}
                    className="inline-flex items-center gap-1 rounded-lg border border-[#263049] px-2.5 py-1.5 text-xs text-slate-300 transition hover:border-rose-500/40 hover:bg-rose-500/10 hover:text-rose-200 disabled:opacity-50"
                  >
                    <Trash2 className="h-3.5 w-3.5" />
                    Remove
                  </button>
                </div>
              </li>
            ))}
          </ul>
        )}
      </section>

      <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
        <h2 className="mb-4 text-base font-semibold text-white">Installed & Available Bundles</h2>
        {extensions.length === 0 ? (
          <p className="py-6 text-center text-xs text-slate-500">
            No extension bundles found. Add a repository above to browse available bundles.
          </p>
        ) : (
          <div className="space-y-3">
            {extensions.map((bundle) => {
              const badge = trustBadge(bundle.trustStatus);
              const needsReview =
                bundle.trustStatus === 'pending_approval' || bundle.trustStatus === 'digest_changed';
              const busy = busyId === bundle.id;

              return (
                <div
                  key={bundle.id}
                  className="flex flex-col justify-between gap-4 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-4 sm:flex-row sm:items-center"
                >
                  <div className="min-w-0 space-y-1.5">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="text-sm font-semibold text-white">{bundle.name}</span>
                      <Badge>v{bundle.version}</Badge>
                      <Badge tone="indigo">{bundle.ecosystem}</Badge>
                      {bundle.contentRating ? (
                        <Badge tone={bundle.contentRating.toLowerCase() === 'safe' ? 'sky' : 'amber'}>
                          {bundle.contentRating}
                        </Badge>
                      ) : null}
                      <Badge tone={badge.tone}>
                        {needsReview ? (
                          <ShieldAlert className="h-3 w-3" />
                        ) : bundle.trustStatus === 'approved' ? (
                          <ShieldCheck className="h-3 w-3" />
                        ) : null}
                        {badge.label}
                      </Badge>
                    </div>
                    {bundle.description ? (
                      <p className="text-xs text-slate-400">{bundle.description}</p>
                    ) : null}
                    <div className="flex flex-wrap items-center gap-3 text-[11px] text-slate-400">
                      <span className="font-mono">SHA-256: {formatShortSha(bundle.sha256)}</span>
                      {bundle.allowedHosts.length > 0 ? (
                        <span className="inline-flex items-center gap-1">
                          <Globe className="h-3 w-3" />
                          {bundle.allowedHosts.length} allowed host{bundle.allowedHosts.length === 1 ? '' : 's'}
                        </span>
                      ) : null}
                      <span>JP Proxy: {bundle.jpProxyPolicy}</span>
                    </div>
                  </div>

                  <div className="flex shrink-0 flex-wrap gap-2">
                    {!bundle.installed && bundle.trustStatus !== 'disabled' ? (
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => void handleInstall(bundle)}
                        className="rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
                      >
                        Install
                      </button>
                    ) : null}

                    {needsReview ? (
                      <button
                        type="button"
                        onClick={() => setReviewBundle(bundle)}
                        className="rounded-lg bg-amber-500 px-3 py-1.5 text-xs font-semibold text-slate-950 transition hover:bg-amber-400"
                      >
                        Review Trust Gate
                      </button>
                    ) : null}

                    {bundle.trustStatus === 'approved' || bundle.trustStatus === 'disabled' ? (
                      <button
                        type="button"
                        onClick={() => setReviewBundle(bundle)}
                        className="rounded-lg border border-[#263049] bg-[#141926] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336]"
                      >
                        Inspect
                      </button>
                    ) : null}

                    {bundle.enabled && bundle.trustStatus !== 'disabled' ? (
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => void handleDisable(bundle)}
                        className="rounded-lg border border-rose-500/35 bg-rose-500/10 px-3 py-1.5 text-xs font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                      >
                        Disable
                      </button>
                    ) : null}
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </section>

      {reviewBundle ? (
        <Modal
          title={`UnisourceTrustGate — ${reviewBundle.name}`}
          subtitle={`Version ${reviewBundle.version} · Status: ${trustBadge(reviewBundle.trustStatus).label}`}
          onClose={() => setReviewBundle(null)}
          maxWidthClass="max-w-xl"
        >
          <div className="space-y-4">
            {reviewBundle.trustStatus === 'digest_changed' ? (
              <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 p-3 text-xs text-rose-200">
                <p className="font-semibold">Warning: Bundle SHA-256 digest changed</p>
                <p className="mt-1">
                  The upstream bundle differs from your previously approved digest. Verify the new checksum, ecosystem, and host permissions before approving.
                </p>
              </div>
            ) : null}

            {!reviewBundle.installed || !reviewBundle.sha256.trim() ? (
              <div className="rounded-lg border border-amber-500/40 bg-amber-500/10 p-3 text-xs text-amber-200">
                Install the bundle first so its SHA-256 digest can be verified.
              </div>
            ) : null}

            <div className="space-y-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-4 text-xs">
              <div className="grid grid-cols-2 gap-3">
                <div>
                  <div className="font-medium text-slate-400">Ecosystem</div>
                  <p className="mt-1 font-mono text-indigo-200">{reviewBundle.ecosystem}</p>
                </div>
                <div>
                  <div className="font-medium text-slate-400">Content Rating</div>
                  <p className="mt-1 font-mono text-slate-200">
                    {reviewBundle.contentRating ?? 'unrated'}
                  </p>
                </div>
              </div>

              <div>
                <div className="font-medium text-slate-400">SHA-256 Digest</div>
                <code className="mt-1 block break-all rounded bg-[#141926] p-2 font-mono text-[11px] text-indigo-200">
                  {reviewBundle.sha256}
                </code>
              </div>

              {reviewBundle.previousSha256 ? (
                <div>
                  <div className="font-medium text-slate-400">Previously Approved Digest</div>
                  <code className="mt-1 block break-all rounded bg-[#141926] p-2 font-mono text-[11px] text-slate-400">
                    {reviewBundle.previousSha256}
                  </code>
                </div>
              ) : null}

              <div>
                <div className="font-medium text-slate-400">Allowed Hosts (egress allowlist)</div>
                {reviewBundle.allowedHosts.length === 0 ? (
                  <p className="mt-1 text-slate-500">No external hosts declared.</p>
                ) : (
                  <ul className="mt-1 flex flex-wrap gap-1.5">
                    {reviewBundle.allowedHosts.map((host) => (
                      <li
                        key={host}
                        className="rounded border border-[#263049] bg-[#141926] px-2 py-0.5 font-mono text-[11px] text-slate-200"
                      >
                        {host}
                      </li>
                    ))}
                  </ul>
                )}
              </div>

              <div>
                <div className="font-medium text-slate-400">JP Proxy Policy</div>
                <p className="mt-1 font-mono text-slate-200">{reviewBundle.jpProxyPolicy}</p>
              </div>
            </div>

            <div className="flex justify-end gap-2 border-t border-[#1F2638] pt-4">
              <button
                type="button"
                disabled={busyId === reviewBundle.id}
                onClick={() => void handleDisable(reviewBundle)}
                className="rounded-lg border border-rose-500/40 bg-rose-500/10 px-4 py-2 text-sm font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
              >
                Disable
              </button>
              <button
                type="button"
                disabled={
                  busyId === reviewBundle.id ||
                  !reviewBundle.installed ||
                  !reviewBundle.sha256.trim()
                }
                onClick={() => void handleApprove(reviewBundle)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-emerald-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
              >
                <CheckCircle2 className="h-4 w-4" />
                Approve
              </button>
            </div>
          </div>
        </Modal>
      ) : null}
    </div>
  );
}
