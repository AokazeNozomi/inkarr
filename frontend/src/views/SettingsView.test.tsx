import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { SettingsView } from './SettingsView';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('SettingsView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('shows env-configured endpoints and paths as read-only and only persists autoHydrateAniList', async () => {
    const user = userEvent.setup();
    let savedBody: unknown = null;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
          runnerUrl: 'http://inkarr-runner:8093',
          runnerTokenConfigured: true,
          prowlarrUrl: 'http://prowlarr:9696',
          prowlarrApiKeyConfigured: true,
          sabnzbdUrl: 'http://sabnzbd:8080',
          sabnzbdApiKeyConfigured: true,
          qbittorrentUrl: 'http://qbittorrent:8080',
          qbittorrentUsernameConfigured: true,
          qbittorrentPasswordConfigured: true,
          komgaUrl: 'http://komga:25600',
          komgaApiKeyConfigured: true,
          komgaLibraryId: 'lib-123',
          webhookUrl: 'http://uniseerr:8080/api/webhooks/fulfillment/inkarr-1',
          webhookSecretConfigured: true,
        });
      }
      if (url === '/api/v1/settings' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          settings: {
            autoHydrateAniList: 'false',
          },
        });
      }
      if (url === '/api/v1/settings' && init?.method === 'PUT') {
        savedBody = JSON.parse(String(init.body));
        return jsonResponse({
          settings: {
            autoHydrateAniList: 'true',
          },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    expect(await screen.findByText('RUNNER_URL')).toBeInTheDocument();
    expect(screen.getByText('PROWLARR_URL')).toBeInTheDocument();
    expect(screen.getByText('SABNZBD_URL')).toBeInTheDocument();
    expect(screen.getByText('QBITTORRENT_URL')).toBeInTheDocument();
    expect(screen.getByText('KOMGA_URL')).toBeInTheDocument();
    expect(screen.getByText('WEBHOOK_URL')).toBeInTheDocument();
    expect(screen.getByText('MANGA_DIR')).toBeInTheDocument();
    expect(screen.getByText('DOUJINSHI_DIR')).toBeInTheDocument();
    expect(screen.getByText('/data/doujinshi')).toBeInTheDocument();

    // No editable text or URL inputs for env-configured endpoints/paths
    expect(screen.queryAllByRole('textbox')).toHaveLength(0);
    expect(screen.queryByLabelText('Prefer CBZ packaging')).not.toBeInTheDocument();

    await user.click(screen.getByLabelText('Auto-hydrate AniList metadata'));
    await user.click(screen.getByRole('button', { name: 'Save Settings' }));

    await waitFor(() => {
      expect(savedBody).toEqual({
        settings: {
          autoHydrateAniList: 'true',
        },
      });
    });
    expect(await screen.findByText('Settings saved.')).toBeInTheDocument();
  });

  it('defaults autoHydrateAniList to checked when settings are empty', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    expect(await screen.findByLabelText('Auto-hydrate AniList metadata')).toBeChecked();
  });

  it('mirrors KomgaNotifier.isConfigured for Komga library ID and basic auth credentials', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
          komgaUrl: 'http://komga:25600',
          komgaApiKeyConfigured: true,
          komgaLibraryId: null,
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { unmount } = render(<SettingsView />);

    expect(await screen.findByText('KOMGA_LIBRARY_ID missing')).toBeInTheDocument();
    expect(screen.getByText('Incomplete')).toBeInTheDocument();
    unmount();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/system/summary') {
        return jsonResponse({
          configDir: '/config',
          dataDir: '/data',
          mangaDir: '/data/media/manga',
          doujinshiDir: '/data/doujinshi',
          komgaUrl: 'http://komga:25600',
          komgaApiKeyConfigured: false,
          komgaUsernameConfigured: true,
          komgaPasswordConfigured: true,
          komgaLibraryId: 'lib-123',
        });
      }
      if (url === '/api/v1/settings') {
        return jsonResponse({ settings: {} });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<SettingsView />);

    expect(await screen.findByText('Connected')).toBeInTheDocument();
    expect(screen.queryByText(/KOMGA_LIBRARY_ID missing/)).not.toBeInTheDocument();
  });
});
