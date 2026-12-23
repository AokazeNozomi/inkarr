export interface AuthStatus {
  initialized: boolean;
  authenticated: boolean;
  username?: string | null;
  authMode?: string | null;
  authKind?: string | null;
}

export interface CredentialsInput {
  username: string;
  password: string;
}

export type HydrationStatus =
  | 'hydrated'
  | 'pending'
  | 'missing'
  | 'error'
  | 'unmatched';

export interface LibraryWork {
  id: string;
  providerId: string;
  title: string;
  author?: string | null;
  canonicalIds: Record<string, string>;
  chapterCount: number;
  pageCount: number;
  format?: string | null;
  isAdult: boolean;
  hydrationStatus: HydrationStatus;
  hydrationError?: string | null;
  hasComicInfo: boolean;
  coverUrl?: string | null;
  tags: string[];
  updatedAt?: string | null;
}

export interface ActionResult {
  ok: boolean;
  message?: string | null;
  status?: string | null;
  scannedWorks?: number | null;
  data?: Record<string, unknown>;
}

export type JobStatus = 'queued' | 'running' | 'completed' | 'failed' | 'cancelled';

export interface QueueJob {
  id: string;
  title: string;
  kind: string;
  status: JobStatus | string;
  progress?: number | null;
  message?: string | null;
  createdAt?: string | null;
  updatedAt?: string | null;
}

export interface MediaRequest {
  id: string;
  title: string;
  source?: string | null;
  workCode?: string | null;
  status: string;
  progressPercent?: number | null;
  stage?: string | null;
  message?: string | null;
  error?: string | null;
  updatedAt?: string | null;
}

export interface ReleaseSearchResult {
  id: string;
  indexerId: number;
  title: string;
  indexer: string;
  protocol: string;
  sizeBytes: number;
  seeders?: number | null;
  downloadUrl?: string | null;
  infoUrl?: string | null;
}

export type ExtensionEcosystem = 'aidoku' | 'paperback' | 'mangayomi' | 'tachi';

export const EXTENSION_ECOSYSTEMS: readonly ExtensionEcosystem[] = [
  'aidoku',
  'paperback',
  'mangayomi',
  'tachi',
] as const;

export interface ExtensionRepo {
  id: string;
  name: string;
  indexUrl: string;
  ecosystem: ExtensionEcosystem | string;
  enabled: boolean;
  lastSyncedAt?: string | null;
  createdAt?: string | null;
}

export type ExtensionTrustStatus =
  | 'pending_approval'
  | 'digest_changed'
  | 'approved'
  | 'disabled';

export type JpProxyPolicy = 'never' | 'fallback_403_451' | 'always';

export interface ExtensionBundle {
  id: string;
  repoId: string;
  name: string;
  version: string;
  ecosystem: ExtensionEcosystem | string;
  description?: string | null;
  sha256: string;
  previousSha256?: string | null;
  allowedHosts: string[];
  jpProxyPolicy: JpProxyPolicy | string;
  trustStatus: ExtensionTrustStatus;
  bundleUrl: string;
  installed: boolean;
  enabled: boolean;
  contentRating?: string | null;
  capabilities: string[];
  updatedAt?: string | null;
}

export interface IntegrationSummary {
  id: string;
  name: string;
  envVar?: string | null;
  configured: boolean;
  enabled: boolean;
  endpoint?: string | null;
  status?: string | null;
  note?: string | null;
}

export interface InkarrSettings {
  mangaPath: string;
  doujinshiPath: string;
  downloadsPath: string;
  autoHydrateAniList: boolean;
  runnerHealthy?: boolean | null;
  integrations: IntegrationSummary[];
}

export interface UpdateSettingsInput {
  autoHydrateAniList?: boolean;
}
