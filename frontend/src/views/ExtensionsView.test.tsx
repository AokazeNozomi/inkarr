import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { ExtensionsView } from './ExtensionsView';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('ExtensionsView UnisourceTrustGate', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('adds multi-ecosystem repositories and supports TrustGate review with SHA-256, previous digest, ecosystem, content rating, and expectedSha256 approve', async () => {
    const user = userEvent.setup();
    const sha = 'a1b2c3d4e5f60718293a4b5c6d7e8f90123456789abcdef0123456789abcdef0';
    const prevSha = '0000000000000000000000000000000000000000000000000000000000001111';

    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Community Manga Index',
              indexUrl: 'https://example.org/extensions/index.json',
              ecosystem: 'mangayomi',
              enabled: true,
              createdAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/repos' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as {
          name: string;
          indexUrl: string;
          ecosystem: string;
        };
        return jsonResponse(
          {
            id: 'repo-new',
            name: body.name,
            indexUrl: body.indexUrl,
            ecosystem: body.ecosystem,
            enabled: true,
          },
          201,
        );
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'sample-manga',
              repoId: 'repo-1',
              name: 'Sample Manga Source',
              version: '1.2.0',
              ecosystem: 'mangayomi',
              downloadUrl: 'https://example.org/extensions/sample-manga.js',
              sha256: sha,
              approvedSha256: prevSha,
              allowedHosts: ['manga.example.org', 'cdn.example.org'],
              jpProxyPolicy: 'fallback_403_451',
              contentRating: 'suggestive',
              capabilities: ['browse', 'search'],
              settings: {},
              status: 'digest_changed',
              installed: true,
              updatedAt: '2026-12-02T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/sample-manga/approve' && init?.method === 'POST') {
        return jsonResponse({
          id: 'sample-manga',
          repoId: 'repo-1',
          name: 'Sample Manga Source',
          version: '1.2.0',
          ecosystem: 'mangayomi',
          downloadUrl: 'https://example.org/extensions/sample-manga.js',
          sha256: sha,
          approvedSha256: sha,
          allowedHosts: ['manga.example.org', 'cdn.example.org'],
          jpProxyPolicy: 'fallback_403_451',
          contentRating: 'suggestive',
          capabilities: ['browse', 'search'],
          settings: {},
          status: 'approved',
          installed: true,
          updatedAt: '2026-12-03T00:00:00Z',
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('Sample Manga Source')).toBeInTheDocument();
    expect(screen.getByText('Digest Changed')).toBeInTheDocument();

    // Add a paperback repository
    await user.type(screen.getByPlaceholderText('Repository name'), 'Paperback Index');
    await user.type(
      screen.getByPlaceholderText('https://example.org/extensions/index.json'),
      'https://example.org/paperback/index.json',
    );
    await user.selectOptions(screen.getByLabelText('Repository ecosystem'), 'paperback');
    await user.click(screen.getByRole('button', { name: 'Add Repo' }));

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/extensions/repos',
        expect.objectContaining({
          method: 'POST',
          body: JSON.stringify({
            name: 'Paperback Index',
            indexUrl: 'https://example.org/paperback/index.json',
            ecosystem: 'paperback',
          }),
        }),
      );
    });
    expect(await screen.findByText('Paperback Index')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    const dialog = screen.getByRole('dialog', {
      name: 'UnisourceTrustGate — Sample Manga Source',
    });
    expect(dialog).toBeInTheDocument();
    expect(within(dialog).getByText(sha)).toBeInTheDocument();
    expect(within(dialog).getByText(prevSha)).toBeInTheDocument();
    expect(within(dialog).getByText('mangayomi')).toBeInTheDocument();
    expect(within(dialog).getByText('suggestive')).toBeInTheDocument();
    expect(within(dialog).getByText('manga.example.org')).toBeInTheDocument();
    expect(within(dialog).getByText('cdn.example.org')).toBeInTheDocument();
    expect(within(dialog).getByText('fallback_403_451')).toBeInTheDocument();

    await user.click(within(dialog).getByRole('button', { name: 'Approve' }));

    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/extensions/sample-manga/approve',
        expect.objectContaining({
          method: 'POST',
          body: JSON.stringify({ expectedSha256: sha }),
        }),
      );
    });
    const approveCall = fetchMock.mock.calls.find(
      ([url]) => url === '/api/v1/extensions/sample-manga/approve',
    );
    expect(approveCall).toBeDefined();
    expect(new Headers(approveCall?.[1]?.headers).get('Content-Type')).toBe('application/json');
    expect(await screen.findByText('Approved')).toBeInTheDocument();
  });

  it('removes a deleted repository bundles from the rendered list immediately', async () => {
    const user = userEvent.setup();
    const sha = 'b'.repeat(64);

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'First Repo',
              indexUrl: 'https://example.org/first/index.json',
              ecosystem: 'aidoku',
              enabled: true,
            },
            {
              id: 'repo-2',
              name: 'Second Repo',
              indexUrl: 'https://example.org/second/index.json',
              ecosystem: 'tachi',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'bundle-1',
              repoId: 'repo-1',
              name: 'First Bundle',
              version: '1.0.0',
              ecosystem: 'aidoku',
              downloadUrl: 'https://example.org/first/bundle.aix',
              sha256: sha,
              allowedHosts: ['first.example.org'],
              jpProxyPolicy: 'never',
              status: 'pending_approval',
              installed: false,
            },
            {
              id: 'bundle-2',
              repoId: 'repo-2',
              name: 'Second Bundle',
              version: '2.0.0',
              ecosystem: 'tachi',
              downloadUrl: 'https://example.org/second/bundle.apk',
              sha256: sha,
              allowedHosts: ['second.example.org'],
              jpProxyPolicy: 'never',
              status: 'approved',
              installed: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions/repos/repo-1' && init?.method === 'DELETE') {
        return jsonResponse({ ok: true });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('First Bundle')).toBeInTheDocument();
    expect(screen.getByText('Second Bundle')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Remove repository First Repo' }));

    await waitFor(() => {
      expect(screen.queryByText('First Bundle')).not.toBeInTheDocument();
    });
    expect(screen.queryByText('First Repo')).not.toBeInTheDocument();
    expect(screen.getByText('Second Bundle')).toBeInTheDocument();
    expect(screen.getByText('Second Repo')).toBeInTheDocument();
  });

  it('disables Approve until bundle is installed with a SHA-256 digest and omits empty host allowlist badge', async () => {
    const user = userEvent.setup();

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/extensions/repos') {
        return jsonResponse({
          items: [
            {
              id: 'repo-1',
              name: 'Multi Eco Repo',
              indexUrl: 'https://example.org/multi/index.json',
              ecosystem: 'mangayomi',
              enabled: true,
            },
          ],
        });
      }
      if (url === '/api/v1/extensions') {
        return jsonResponse({
          items: [
            {
              id: 'uninstalled-bundle',
              repoId: 'repo-1',
              name: 'Uninstalled Source',
              version: '1.0.0',
              ecosystem: 'mangayomi',
              downloadUrl: 'https://example.org/multi/source.js',
              sha256: '',
              status: 'pending_approval',
              languages: ['en'],
              contentRating: 'safe',
              installed: false,
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<ExtensionsView />);

    expect(await screen.findByText('Uninstalled Source')).toBeInTheDocument();
    expect(screen.queryByText(/0 allowed hosts?/i)).not.toBeInTheDocument();
    expect(screen.getByText('JP Proxy: never')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Review Trust Gate' }));

    const dialog = screen.getByRole('dialog', {
      name: 'UnisourceTrustGate — Uninstalled Source',
    });
    expect(
      within(dialog).getByText('Install the bundle first so its SHA-256 digest can be verified.'),
    ).toBeInTheDocument();
    expect(within(dialog).getByRole('button', { name: 'Approve' })).toBeDisabled();
  });
});
