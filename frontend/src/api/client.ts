import type {
  ActionResult,
  AuthStatus,
  CredentialsInput,
  ExtensionBundle,
  ExtensionEcosystem,
  ExtensionRepo,
  ExtensionTrustStatus,
  HydrationStatus,
  InkarrSettings,
  IntegrationSummary,
  LibraryWork,
  MediaRequest,
  QueueJob,
  ReleaseSearchResult,
  UpdateSettingsInput,
} from './types';

export class ApiError extends Error {
  readonly status: number;
  readonly code?: string;

  constructor(status: number, message: string, code?: string) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
    this.code = code;
  }
}

export function isSafeHttpOrRelativeUrl(raw: string | null | undefined): raw is string {
  if (!raw) return false;
  const trimmed = raw.trim();
  if (trimmed.startsWith('/') && !trimmed.startsWith('//')) {
    return true;
  }
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'https:' || parsed.protocol === 'http:';
  } catch {
    return false;
  }
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const exponent = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  const value = bytes / 1024 ** exponent;
  return `${value >= 10 || exponent === 0 ? value.toFixed(0) : value.toFixed(1)} ${units[exponent]}`;
}

export function formatShortSha(sha256: string): string {
  if (sha256.length <= 16) return sha256;
  return `${sha256.slice(0, 10)}…${sha256.slice(-6)}`;
}

interface RawAuthStatus {
  authMode?: string;
  setupRequired: boolean;
  authenticated: boolean;
  username?: string;
  authKind?: string;
}

interface RawAuthSession {
  authenticated: boolean;
  username?: string;
  expiresAt?: string;
}

interface RawLibraryItem {
  externalId: string;
  providerId?: string;
  canonicalIds?: Record<string, string>;
  title: string;
  subtitle?: string;
  isAdult?: boolean;
  mediaServerHint?: string;
  coverUrl?: string;
  capabilitiesState?: Record<string, unknown>;
  updatedAt?: string;
}

interface RawActionResult {
  ok: boolean;
  message?: string;
  scannedWorks?: number;
  data?: Record<string, unknown>;
}

interface RawJobRecord {
  id: number | string;
  jobType: string;
  payload?: Record<string, unknown>;
  status: string;
  attempts?: number;
  maxAttempts?: number;
  nextRunAt?: string;
  lastError?: string;
  createdAt?: string;
  updatedAt?: string;
}

interface RawRequestStatus {
  remoteRequestId: string;
  status: string;
  progressPercent?: number;
  stage?: string;
  message?: string;
  error?: string;
  libraryExternalId?: string;
  updatedAt?: string;
}

interface RawReleaseCandidate {
  guid: string;
  indexerId: number;
  indexerName?: string;
  title: string;
  sizeBytes: number;
  protocol: string;
  seeders?: number;
  ageDays?: number;
  downloadUrl?: string;
  infoUrl?: string;
}

interface RawExtensionRepository {
  id: string;
  name: string;
  indexUrl: string;
  ecosystem?: string;
  enabled: boolean;
  lastSyncedAt?: string;
  createdAt?: string;
}

interface RawInstalledExtension {
  id: string;
  repoId: string;
  name: string;
  version: string;
  ecosystem?: string;
  downloadUrl: string;
  sha256: string;
  approvedSha256?: string;
  status: ExtensionTrustStatus;
  allowedHosts?: string[];
  jpProxyPolicy?: string;
  contentRating?: string;
  languages?: string[];
  capabilities?: string[];
  settings?: Record<string, unknown>;
  installed?: boolean;
  updatedAt?: string;
}

interface RawSystemSummary {
  configDir?: string;
  dataDir?: string;
  mangaDir?: string;
  doujinshiDir?: string;
  authMode?: string;
  runnerUrl?: string | null;
  runnerTokenConfigured?: boolean;
  komgaUrl?: string | null;
  komgaApiKeyConfigured?: boolean;
  komgaUsernameConfigured?: boolean;
  komgaPasswordConfigured?: boolean;
  komgaLibraryId?: string | null;
  anilistEnabled?: boolean;
  prowlarrUrl?: string | null;
  prowlarrApiKeyConfigured?: boolean;
  sabnzbdUrl?: string | null;
  sabnzbdApiKeyConfigured?: boolean;
  qbittorrentUrl?: string | null;
  qbittorrentUsernameConfigured?: boolean;
  qbittorrentPasswordConfigured?: boolean;
  webhookUrl?: string | null;
  webhookSecretConfigured?: boolean;
}

interface RawSettingsResponse {
  settings?: Record<string, string>;
}

function hasNonEmptyString(value: unknown): value is string {
  return typeof value === 'string' && value.trim().length > 0;
}

function normalizeHydrationStatus(cap: Record<string, unknown>): HydrationStatus {
  if (hasNonEmptyString(cap.hydratedSource) || hasNonEmptyString(cap.hydratedExternalId)) {
    return 'hydrated';
  }
  const rawStatus = cap.hydrationStatus;
  if (typeof rawStatus === 'string') {
    const normalized = rawStatus.trim().toLowerCase();
    switch (normalized) {
      case 'hydrated':
      case 'ready':
      case 'complete':
      case 'completed':
        return 'hydrated';
      case 'pending':
      case 'queued':
      case 'processing':
        return 'pending';
      case 'error':
      case 'failed':
        return 'error';
      case 'unmatched':
        return 'unmatched';
      case 'missing':
      case 'none':
      default:
        return 'missing';
    }
  }
  if (cap.hydrated === true || cap.anilistHydrated === true) {
    return 'hydrated';
  }
  return 'missing';
}

function mapLibraryItem(raw: RawLibraryItem): LibraryWork {
  const cap = raw.capabilitiesState ?? {};
  const tags = Array.isArray(cap.tags)
    ? cap.tags.filter((tag): tag is string => typeof tag === 'string')
    : [];
  const authors = Array.isArray(cap.authors)
    ? cap.authors.filter((author): author is string => hasNonEmptyString(author))
    : [];
  const author =
    authors.length > 0
      ? authors.join(', ')
      : hasNonEmptyString(cap.author)
        ? cap.author
        : (raw.subtitle ?? null);
  const canonicalIds =
    raw.canonicalIds && typeof raw.canonicalIds === 'object' ? raw.canonicalIds : {};

  return {
    id: raw.externalId,
    providerId: raw.providerId ?? 'local',
    title: raw.title,
    author,
    canonicalIds,
    chapterCount: typeof cap.chapterCount === 'number' ? cap.chapterCount : 0,
    pageCount: typeof cap.pageCount === 'number' ? cap.pageCount : 0,
    format: typeof cap.format === 'string' ? cap.format : null,
    isAdult: Boolean(raw.isAdult),
    hydrationStatus: normalizeHydrationStatus(cap),
    hydrationError: typeof cap.hydrationError === 'string' ? cap.hydrationError : null,
    hasComicInfo: Boolean(cap.hasComicInfo),
    coverUrl: raw.coverUrl ?? null,
    tags,
    updatedAt: raw.updatedAt ?? null,
  };
}

function mapJobRecord(raw: RawJobRecord): QueueJob {
  const payload = raw.payload ?? {};
  const nestedRequest =
    payload.request && typeof payload.request === 'object'
      ? (payload.request as Record<string, unknown>)
      : null;
  const title =
    (typeof nestedRequest?.title === 'string' && nestedRequest.title.trim()) ||
    (typeof payload.remoteRequestId === 'string' && payload.remoteRequestId.trim()) ||
    raw.jobType;
  const attemptsMessage =
    typeof raw.attempts === 'number' && raw.attempts > 0 && typeof raw.maxAttempts === 'number'
      ? `Attempt ${raw.attempts}/${raw.maxAttempts}`
      : null;

  return {
    id: String(raw.id),
    title,
    kind: raw.jobType,
    status: raw.status,
    progress: typeof payload.progressPercent === 'number' ? payload.progressPercent : null,
    message: raw.lastError ?? attemptsMessage,
    createdAt: raw.createdAt ?? null,
    updatedAt: raw.updatedAt ?? null,
  };
}

function mapRequestStatus(raw: RawRequestStatus): MediaRequest {
  return {
    id: raw.remoteRequestId,
    title: raw.libraryExternalId ?? raw.remoteRequestId,
    source: raw.stage ?? null,
    workCode: raw.libraryExternalId ?? null,
    status: raw.status,
    progressPercent: typeof raw.progressPercent === 'number' ? raw.progressPercent : null,
    stage: raw.stage ?? null,
    message: raw.message ?? null,
    error: raw.error ?? null,
    updatedAt: raw.updatedAt ?? null,
  };
}

function mapReleaseCandidate(raw: RawReleaseCandidate): ReleaseSearchResult {
  return {
    id: raw.guid,
    indexerId: raw.indexerId,
    title: raw.title,
    indexer: raw.indexerName ?? `Indexer #${raw.indexerId}`,
    protocol: raw.protocol,
    sizeBytes: raw.sizeBytes,
    seeders: raw.seeders ?? null,
    downloadUrl: raw.downloadUrl ?? null,
    infoUrl: raw.infoUrl ?? null,
  };
}

function mapExtensionRepo(raw: RawExtensionRepository): ExtensionRepo {
  return {
    id: raw.id,
    name: raw.name,
    indexUrl: raw.indexUrl,
    ecosystem: raw.ecosystem ?? 'aidoku',
    enabled: raw.enabled,
    lastSyncedAt: raw.lastSyncedAt ?? null,
    createdAt: raw.createdAt ?? null,
  };
}

function mapExtension(raw: RawInstalledExtension): ExtensionBundle {
  return {
    id: raw.id,
    repoId: raw.repoId,
    name: raw.name,
    version: raw.version,
    ecosystem: raw.ecosystem ?? 'aidoku',
    description: null,
    sha256: raw.sha256,
    previousSha256: raw.approvedSha256 ?? null,
    allowedHosts: raw.allowedHosts ?? [],
    jpProxyPolicy: raw.jpProxyPolicy ?? 'never',
    trustStatus: raw.status,
    bundleUrl: raw.downloadUrl,
    installed: Boolean(raw.installed),
    enabled: raw.status === 'approved',
    contentRating: raw.contentRating ?? null,
    capabilities: raw.capabilities ?? [],
    updatedAt: raw.updatedAt ?? null,
  };
}

function buildIntegrations(summary: RawSystemSummary): IntegrationSummary[] {
  const hasKomgaUrl = Boolean(summary.komgaUrl);
  const hasKomgaLibraryId = hasNonEmptyString(summary.komgaLibraryId);
  const hasKomgaAuth = Boolean(
    summary.komgaApiKeyConfigured ||
      (summary.komgaUsernameConfigured && summary.komgaPasswordConfigured),
  );
  const komgaEnabled = hasKomgaUrl && hasKomgaLibraryId && hasKomgaAuth;
  const komgaMissing: string[] = [];
  if (hasKomgaUrl) {
    if (!hasKomgaLibraryId) komgaMissing.push('KOMGA_LIBRARY_ID');
    if (!hasKomgaAuth) komgaMissing.push('KOMGA_API_KEY or KOMGA_USERNAME/KOMGA_PASSWORD');
  }
  const komgaNote = komgaMissing.length > 0 ? `${komgaMissing.join(' and ')} missing` : null;
  const komgaStatus =
    hasKomgaUrl && !komgaEnabled
      ? !hasKomgaLibraryId
        ? 'Incomplete'
        : 'Missing Secret'
      : undefined;

  return [
    {
      id: 'runner',
      name: 'Extension Runner',
      envVar: 'RUNNER_URL',
      configured: Boolean(summary.runnerUrl),
      enabled: Boolean(summary.runnerUrl && summary.runnerTokenConfigured),
      endpoint: summary.runnerUrl ?? null,
      note: summary.runnerUrl && !summary.runnerTokenConfigured ? 'RUNNER_TOKEN missing' : null,
    },
    {
      id: 'prowlarr',
      name: 'Prowlarr',
      envVar: 'PROWLARR_URL',
      configured: Boolean(summary.prowlarrUrl),
      enabled: Boolean(summary.prowlarrUrl && summary.prowlarrApiKeyConfigured),
      endpoint: summary.prowlarrUrl ?? null,
      note: summary.prowlarrUrl && !summary.prowlarrApiKeyConfigured ? 'PROWLARR_API_KEY missing' : null,
    },
    {
      id: 'sabnzbd',
      name: 'SABnzbd',
      envVar: 'SABNZBD_URL',
      configured: Boolean(summary.sabnzbdUrl),
      enabled: Boolean(summary.sabnzbdUrl && summary.sabnzbdApiKeyConfigured),
      endpoint: summary.sabnzbdUrl ?? null,
      note: summary.sabnzbdUrl && !summary.sabnzbdApiKeyConfigured ? 'SABNZBD_API_KEY missing' : null,
    },
    {
      id: 'qbittorrent',
      name: 'qBittorrent',
      envVar: 'QBITTORRENT_URL',
      configured: Boolean(summary.qbittorrentUrl),
      enabled: Boolean(
        summary.qbittorrentUrl &&
          summary.qbittorrentUsernameConfigured &&
          summary.qbittorrentPasswordConfigured,
      ),
      endpoint: summary.qbittorrentUrl ?? null,
      note:
        summary.qbittorrentUrl &&
        !(summary.qbittorrentUsernameConfigured && summary.qbittorrentPasswordConfigured)
          ? 'QBITTORRENT credentials missing'
          : null,
    },
    {
      id: 'komga',
      name: 'Komga',
      envVar: 'KOMGA_URL',
      configured: hasKomgaUrl,
      enabled: komgaEnabled,
      endpoint: summary.komgaUrl ?? null,
      status: komgaStatus,
      note: komgaNote,
    },
    {
      id: 'uniseerr-webhook',
      name: 'UniSeerr Webhook',
      envVar: 'WEBHOOK_URL',
      configured: Boolean(summary.webhookUrl),
      enabled: Boolean(summary.webhookUrl && summary.webhookSecretConfigured),
      endpoint: summary.webhookUrl ?? null,
      note: summary.webhookUrl && !summary.webhookSecretConfigured ? 'WEBHOOK_SECRET missing' : null,
    },
  ];
}

function parseBooleanSetting(raw: string | undefined, fallback: boolean): boolean {
  if (raw === undefined) return fallback;
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'true' || normalized === '1') return true;
  if (normalized === 'false' || normalized === '0') return false;
  return fallback;
}

function mapSettings(summary: RawSystemSummary, settings: Record<string, string>): InkarrSettings {
  return {
    mangaPath: summary.mangaDir ?? '/data/media/manga',
    doujinshiPath: summary.doujinshiDir ?? '/data/doujinshi',
    downloadsPath: summary.dataDir ?? '/data',
    autoHydrateAniList: parseBooleanSetting(settings.autoHydrateAniList, true),
    runnerHealthy: null,
    integrations: buildIntegrations(summary),
  };
}

function serializeSettingsInput(input: UpdateSettingsInput): Record<string, string> {
  const serialized: Record<string, string> = {};
  if (input.autoHydrateAniList !== undefined) {
    serialized.autoHydrateAniList = String(input.autoHydrateAniList);
  }
  return serialized;
}

async function requestJson<T>(path: string, init: RequestInit = {}): Promise<T> {
  const method = (init.method ?? 'GET').toUpperCase();
  const isMutatingJson = method === 'POST' || method === 'PUT' || method === 'PATCH';
  const headers = new Headers(init.headers);
  headers.set('Accept', 'application/json');
  if (isMutatingJson || (init.body !== undefined && !headers.has('Content-Type'))) {
    headers.set('Content-Type', 'application/json');
  }

  const response = await fetch(path, {
    credentials: 'same-origin',
    ...init,
    ...(isMutatingJson ? { body: init.body ?? '{}' } : {}),
    headers,
  });

  if (!response.ok) {
    let message = `Request failed (${response.status})`;
    let code: string | undefined;
    try {
      const data = (await response.json()) as {
        error?: string | { code?: string; message?: string };
        message?: string;
        detail?: string;
      };
      if (typeof data.error === 'string') {
        message = data.error;
      } else if (data.error && typeof data.error === 'object') {
        if (typeof data.error.code === 'string') {
          code = data.error.code;
        }
        if (typeof data.error.message === 'string') {
          message = data.error.message;
        }
      } else {
        message = data.message ?? data.detail ?? message;
      }
    } catch {
      const text = await response.text().catch(() => '');
      if (text.trim()) message = text.trim();
    }
    throw new ApiError(response.status, message, code);
  }

  if (response.status === 204) {
    return undefined as T;
  }
  return (await response.json()) as T;
}

let cachedSystemSummary: RawSystemSummary = {};

export const api = {
  async getAuthStatus(): Promise<AuthStatus> {
    const raw = await requestJson<RawAuthStatus>('/api/v1/auth/status');
    return {
      initialized: !raw.setupRequired,
      authenticated: Boolean(raw.authenticated),
      username: raw.username ?? null,
      authMode: raw.authMode ?? null,
      authKind: raw.authKind ?? null,
    };
  },

  async setup(credentials: CredentialsInput): Promise<AuthStatus> {
    const raw = await requestJson<RawAuthSession>('/api/v1/auth/setup', {
      method: 'POST',
      body: JSON.stringify(credentials),
    });
    return {
      initialized: true,
      authenticated: Boolean(raw.authenticated),
      username: raw.username ?? credentials.username,
    };
  },

  async login(credentials: CredentialsInput): Promise<AuthStatus> {
    const raw = await requestJson<RawAuthSession>('/api/v1/auth/login', {
      method: 'POST',
      body: JSON.stringify(credentials),
    });
    return {
      initialized: true,
      authenticated: Boolean(raw.authenticated),
      username: raw.username ?? credentials.username,
    };
  },

  async logout(): Promise<void> {
    await requestJson<{ authenticated: boolean }>('/api/v1/auth/logout', { method: 'POST' });
  },

  async getLibrary(): Promise<LibraryWork[]> {
    const payload = await requestJson<{ items?: RawLibraryItem[] }>('/api/v1/library');
    return (payload.items ?? []).map(mapLibraryItem);
  },

  async scanLibrary(): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>('/api/v1/library/scan', {
      method: 'POST',
    });
    const scannedWorks =
      typeof raw.scannedWorks === 'number'
        ? raw.scannedWorks
        : typeof raw.data?.scannedWorks === 'number'
          ? raw.data.scannedWorks
          : null;
    return {
      ok: raw.ok,
      message:
        raw.message ??
        (scannedWorks !== null ? `Library scan completed (${scannedWorks} works).` : null),
      status: typeof raw.data?.status === 'string' ? raw.data.status : null,
      scannedWorks,
      data: raw.data,
    };
  },

  async hydrateLibraryWork(workId: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/hydrate`,
      { method: 'POST' },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: typeof raw.data?.hydrationStatus === 'string' ? raw.data.hydrationStatus : null,
      data: raw.data,
    };
  },

  async reinjectComicInfo(workId: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/reinject_comicinfo`,
      { method: 'POST' },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: typeof raw.data?.status === 'string' ? raw.data.status : null,
      data: raw.data,
    };
  },

  async getQueue(): Promise<QueueJob[]> {
    const payload = await requestJson<{ items?: RawJobRecord[] }>('/api/v1/queue');
    return (payload.items ?? []).map(mapJobRecord);
  },

  async getRequests(): Promise<MediaRequest[]> {
    const payload = await requestJson<{ items?: RawRequestStatus[] }>('/api/v1/requests');
    return (payload.items ?? []).map(mapRequestStatus);
  },

  async cancelRequest(requestId: string): Promise<MediaRequest> {
    const raw = await requestJson<RawRequestStatus>(
      `/api/v1/requests/${encodeURIComponent(requestId)}`,
      { method: 'DELETE' },
    );
    return mapRequestStatus(raw);
  },

  async createRequest(input: {
    externalId: string;
    title: string;
    requestedBy: string;
    providerId?: string;
    sourceUrl?: string | null;
    releaseOverride?: { guid: string; indexerId: number };
    options?: Record<string, unknown>;
  }): Promise<MediaRequest> {
    const body: Record<string, unknown> = {
      externalId: input.externalId,
      title: input.title,
      requestedBy: input.requestedBy,
    };
    if (input.providerId) body.providerId = input.providerId;
    if (input.sourceUrl) body.sourceUrl = input.sourceUrl;
    if (input.releaseOverride) body.releaseOverride = input.releaseOverride;
    if (input.options) body.options = input.options;

    const raw = await requestJson<RawRequestStatus>('/api/v1/requests', {
      method: 'POST',
      body: JSON.stringify(body),
    });
    return mapRequestStatus(raw);
  },

  async searchReleases(query: string): Promise<ReleaseSearchResult[]> {
    const params = new URLSearchParams({ query });
    const payload = await requestJson<{ items?: RawReleaseCandidate[] }>(
      `/api/v1/releases/search?${params.toString()}`,
    );
    return (payload.items ?? []).map(mapReleaseCandidate);
  },

  async getExtensionRepos(): Promise<ExtensionRepo[]> {
    const payload = await requestJson<{ items?: RawExtensionRepository[] }>(
      '/api/v1/extensions/repos',
    );
    return (payload.items ?? []).map(mapExtensionRepo);
  },

  async addExtensionRepo(input: {
    name: string;
    indexUrl: string;
    ecosystem: ExtensionEcosystem;
  }): Promise<ExtensionRepo> {
    const raw = await requestJson<RawExtensionRepository>('/api/v1/extensions/repos', {
      method: 'POST',
      body: JSON.stringify(input),
    });
    return mapExtensionRepo(raw);
  },

  async deleteExtensionRepo(repoId: string): Promise<void> {
    await requestJson<{ ok: boolean }>(
      `/api/v1/extensions/repos/${encodeURIComponent(repoId)}`,
      { method: 'DELETE' },
    );
  },

  async syncExtensionRepo(repoId: string): Promise<ExtensionBundle[]> {
    const payload = await requestJson<{ items?: RawInstalledExtension[] }>(
      `/api/v1/extensions/repos/${encodeURIComponent(repoId)}/sync`,
      { method: 'POST' },
    );
    return (payload.items ?? []).map(mapExtension);
  },

  async getExtensions(): Promise<ExtensionBundle[]> {
    const payload = await requestJson<{ items?: RawInstalledExtension[] }>('/api/v1/extensions');
    return (payload.items ?? []).map(mapExtension);
  },

  async installExtension(extensionId: string): Promise<ExtensionBundle> {
    const raw = await requestJson<RawInstalledExtension>(
      `/api/v1/extensions/${encodeURIComponent(extensionId)}/install`,
      { method: 'POST' },
    );
    return mapExtension(raw);
  },

  async approveExtension(extensionId: string, expectedSha256: string): Promise<ExtensionBundle> {
    const raw = await requestJson<RawInstalledExtension>(
      `/api/v1/extensions/${encodeURIComponent(extensionId)}/approve`,
      {
        method: 'POST',
        body: JSON.stringify({ expectedSha256 }),
      },
    );
    return mapExtension(raw);
  },

  async disableExtension(extensionId: string): Promise<ExtensionBundle> {
    const raw = await requestJson<RawInstalledExtension>(
      `/api/v1/extensions/${encodeURIComponent(extensionId)}/disable`,
      { method: 'POST' },
    );
    return mapExtension(raw);
  },

  async getSettings(): Promise<InkarrSettings> {
    const [summary, settingsResponse] = await Promise.all([
      requestJson<RawSystemSummary>('/api/v1/system/summary'),
      requestJson<RawSettingsResponse>('/api/v1/settings'),
    ]);
    cachedSystemSummary = summary;
    return mapSettings(summary, settingsResponse.settings ?? {});
  },

  async updateSettings(input: UpdateSettingsInput): Promise<InkarrSettings> {
    const payload = await requestJson<RawSettingsResponse>('/api/v1/settings', {
      method: 'PUT',
      body: JSON.stringify({ settings: serializeSettingsInput(input) }),
    });
    return mapSettings(cachedSystemSummary, payload.settings ?? {});
  },
};
