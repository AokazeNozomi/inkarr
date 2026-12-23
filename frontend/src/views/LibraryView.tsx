import { useCallback, useEffect, useState } from 'react';
import {
  BookOpen,
  FileCode2,
  FolderSync,
  Layers,
  RefreshCw,
  Search,
  Sparkles,
} from 'lucide-react';
import { api, ApiError, isSafeHttpOrRelativeUrl } from '../api/client';
import type { HydrationStatus, LibraryWork } from '../api/types';
import { Badge, ErrorBanner, NoticeBanner, type BadgeTone } from '../components/ui';

function hydrationBadge(status: HydrationStatus): { label: string; tone: BadgeTone } {
  switch (status) {
    case 'hydrated':
      return { label: 'Hydrated', tone: 'emerald' };
    case 'pending':
      return { label: 'Hydration Pending', tone: 'amber' };
    case 'error':
      return { label: 'Hydration Error', tone: 'rose' };
    case 'unmatched':
      return { label: 'Unmatched', tone: 'sky' };
    case 'missing':
    default:
      return { label: 'Not Hydrated', tone: 'neutral' };
  }
}

export function LibraryView() {
  const [works, setWorks] = useState<LibraryWork[]>([]);
  const [query, setQuery] = useState('');
  const [loading, setLoading] = useState(true);
  const [scanning, setScanning] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [busyWorkId, setBusyWorkId] = useState<string | null>(null);

  const loadLibrary = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const items = await api.getLibrary();
      setWorks(items);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to load library.');
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void loadLibrary();
  }, [loadLibrary]);

  async function handleRescanLibrary() {
    setScanning(true);
    setError(null);
    setNotice(null);
    try {
      const result = await api.scanLibrary();
      const fallbackMessage =
        typeof result.scannedWorks === 'number'
          ? `Library scan completed (${result.scannedWorks} works).`
          : 'Library scan completed.';
      setNotice(result.message ?? fallbackMessage);
      await loadLibrary();
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to rescan library.');
    } finally {
      setScanning(false);
    }
  }

  async function handleHydrate(work: LibraryWork) {
    setBusyWorkId(work.id);
    setError(null);
    setNotice(null);
    try {
      const result = await api.hydrateLibraryWork(work.id);
      const nextStatus = (result.status as HydrationStatus | null) ?? 'hydrated';
      setWorks((current) =>
        current.map((item) =>
          item.id === work.id ? { ...item, hydrationStatus: nextStatus } : item,
        ),
      );
      setNotice(result.message ?? `Hydrated metadata for "${work.title}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to hydrate metadata.');
    } finally {
      setBusyWorkId(null);
    }
  }

  async function handleReinjectComicInfo(work: LibraryWork) {
    setBusyWorkId(work.id);
    setError(null);
    setNotice(null);
    try {
      const result = await api.reinjectComicInfo(work.id);
      setWorks((current) =>
        current.map((item) =>
          item.id === work.id ? { ...item, hasComicInfo: true } : item,
        ),
      );
      setNotice(result.message ?? `Re-injected ComicInfo.xml for "${work.title}".`);
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to re-inject ComicInfo.xml.');
    } finally {
      setBusyWorkId(null);
    }
  }

  const normalizedQuery = query.trim().toLowerCase();
  const filteredWorks = normalizedQuery
    ? works.filter((work) => {
        const canonicalValues = Object.entries(work.canonicalIds)
          .map(([key, value]) => `${key}:${value}`.toLowerCase())
          .join(' ');
        return (
          work.title.toLowerCase().includes(normalizedQuery) ||
          (work.author ?? '').toLowerCase().includes(normalizedQuery) ||
          canonicalValues.includes(normalizedQuery)
        );
      })
    : works;

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Library</h1>
          <p className="mt-1 text-sm text-slate-400">
            Manga, comics, and doujinshi collections with canonical IDs, AniList hydration, and ComicInfo.xml packaging.
          </p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <div className="relative">
            <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
            <input
              type="search"
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              placeholder="Filter works…"
              className="w-52 rounded-lg border border-[#232B40] bg-[#111520] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
            />
          </div>
          <button
            type="button"
            onClick={() => void handleRescanLibrary()}
            disabled={scanning}
            className="inline-flex items-center gap-2 rounded-lg bg-indigo-600 px-3 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
          >
            <FolderSync className={`h-4 w-4 ${scanning ? 'animate-spin' : ''}`} />
            Rescan Library
          </button>
          <button
            type="button"
            onClick={() => void loadLibrary()}
            disabled={loading}
            className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
            Refresh
          </button>
        </div>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {loading && works.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading library…
        </div>
      ) : filteredWorks.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center">
          <BookOpen className="mx-auto mb-3 h-8 w-8 text-slate-600" />
          <p className="text-sm font-medium text-slate-300">No library works found</p>
          <p className="mt-1 text-xs text-slate-500">
            {normalizedQuery
              ? 'Try clearing your search filter.'
              : 'Import manga, comics, or doujinshi via Prowlarr or a trusted extension, or rescan your library.'}
          </p>
        </div>
      ) : (
        <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
          {filteredWorks.map((work) => {
            const hBadge = hydrationBadge(work.hydrationStatus);
            const busy = busyWorkId === work.id;
            const safeCover = isSafeHttpOrRelativeUrl(work.coverUrl) ? work.coverUrl : null;
            const canonicalEntries = Object.entries(work.canonicalIds);

            return (
              <article
                key={work.id}
                className="flex flex-col justify-between gap-4 rounded-xl border border-[#1F2638] bg-[#111520] p-5 transition hover:border-[#2C3754]"
              >
                <div className="flex gap-4">
                  <div className="flex h-24 w-18 shrink-0 items-center justify-center overflow-hidden rounded-lg border border-[#232B40] bg-[#0B0D14]">
                    {safeCover ? (
                      <img src={safeCover} alt={work.title} className="h-full w-full object-cover" />
                    ) : (
                      <BookOpen className="h-7 w-7 text-indigo-400/70" />
                    )}
                  </div>

                  <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-2">
                      {work.format ? <Badge>{work.format.toUpperCase()}</Badge> : null}
                      {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
                      <Badge tone={hBadge.tone}>
                        <Sparkles className="h-3 w-3" />
                        {hBadge.label}
                      </Badge>
                      {work.hasComicInfo ? (
                        <Badge tone="indigo">ComicInfo.xml</Badge>
                      ) : null}
                    </div>

                    <h2 className="mt-2 truncate text-base font-semibold text-white">{work.title}</h2>
                    {work.author ? <p className="truncate text-xs text-slate-400">{work.author}</p> : null}

                    <div className="mt-3 flex flex-wrap gap-2 text-xs text-slate-300">
                      <span className="inline-flex items-center gap-1 rounded bg-[#181E2E] px-2 py-1 tabular-nums">
                        <BookOpen className="h-3 w-3 text-slate-400" />
                        {work.chapterCount} chapter{work.chapterCount === 1 ? '' : 's'}
                      </span>
                      <span className="inline-flex items-center gap-1 rounded bg-[#181E2E] px-2 py-1 tabular-nums">
                        <Layers className="h-3 w-3 text-slate-400" />
                        {work.pageCount} page{work.pageCount === 1 ? '' : 's'}
                      </span>
                    </div>

                    {canonicalEntries.length > 0 ? (
                      <div className="mt-2.5 flex flex-wrap gap-1.5">
                        {canonicalEntries.map(([key, value]) => (
                          <span
                            key={`${key}-${value}`}
                            className="inline-flex items-center rounded border border-[#263049] bg-[#0B0D14] px-2 py-0.5 font-mono text-[11px] text-indigo-200"
                          >
                            {key}: {value}
                          </span>
                        ))}
                      </div>
                    ) : null}

                    {work.hydrationError ? (
                      <p className="mt-2 text-xs text-rose-300">{work.hydrationError}</p>
                    ) : null}
                  </div>
                </div>

                <div className="flex flex-wrap gap-2 border-t border-[#1F2638] pt-3">
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => void handleHydrate(work)}
                    className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
                  >
                    <Sparkles className="h-3.5 w-3.5" />
                    Hydrate Metadata
                  </button>
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => void handleReinjectComicInfo(work)}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
                  >
                    <FileCode2 className="h-3.5 w-3.5" />
                    Re-inject ComicInfo
                  </button>
                </div>
              </article>
            );
          })}
        </div>
      )}
    </div>
  );
}
