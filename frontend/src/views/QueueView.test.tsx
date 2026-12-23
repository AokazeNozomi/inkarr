import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { QueueView } from './QueueView';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('QueueView Prowlarr grab and cancellation', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('extracts RJ/BJ/VJ work code as externalId and falls back to release guid otherwise', async () => {
    const user = userEvent.setup();
    const requestBodies: Array<Record<string, unknown>> = [];

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/queue') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests' && (!init?.method || init.method === 'GET')) {
        return jsonResponse({ items: [] });
      }
      if (url.startsWith('/api/v1/releases/search?')) {
        return jsonResponse({
          items: [
            {
              guid: 'guid-rj-release',
              indexerId: 7,
              indexerName: 'Test Indexer',
              title: '[Circle]_[rj01234567] Sample Doujinshi CBZ',
              sizeBytes: 1024 * 1024 * 90,
              protocol: 'torrent',
              downloadUrl: 'https://example.org/rj.torrent',
            },
            {
              guid: 'guid-no-code',
              indexerId: 9,
              indexerName: 'Test Indexer',
              title: 'Original Manga Volume 01 CBZ',
              sizeBytes: 1024 * 1024 * 120,
              protocol: 'nzb',
              downloadUrl: 'https://example.org/vol1.nzb',
            },
          ],
        });
      }
      if (url === '/api/v1/requests' && init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as Record<string, unknown>;
        requestBodies.push(body);
        return jsonResponse({
          remoteRequestId: `req-${requestBodies.length}`,
          status: 'queued',
          libraryExternalId: body.externalId,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<QueueView username="alice" />);

    const searchInput = await screen.findByPlaceholderText(
      'Search by manga title, author, volume, or RJ code…',
    );
    await user.type(searchInput, 'sample');
    await user.click(screen.getByRole('button', { name: 'Search Releases' }));

    const grabButtons = await screen.findAllByRole('button', { name: 'Grab' });
    expect(grabButtons).toHaveLength(2);

    await user.click(grabButtons[0]);
    await user.click(grabButtons[1]);

    await waitFor(() => {
      expect(requestBodies).toHaveLength(2);
    });

    expect(requestBodies[0]).toEqual({
      externalId: 'RJ01234567',
      title: '[Circle]_[rj01234567] Sample Doujinshi CBZ',
      requestedBy: 'alice',
      sourceUrl: 'https://example.org/rj.torrent',
      releaseOverride: {
        guid: 'guid-rj-release',
        indexerId: 7,
      },
    });

    expect(requestBodies[1]).toEqual({
      externalId: 'guid-no-code',
      title: 'Original Manga Volume 01 CBZ',
      requestedBy: 'alice',
      sourceUrl: 'https://example.org/vol1.nzb',
      releaseOverride: {
        guid: 'guid-no-code',
        indexerId: 9,
      },
    });
  });

  it('disables Cancel for cancelled, completed, and failed requests and enables it for queued and downloading', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/queue') {
        return jsonResponse({ items: [] });
      }
      if (url === '/api/v1/requests') {
        return jsonResponse({
          items: [
            { remoteRequestId: 'req-completed', libraryExternalId: 'MANGA-01', status: 'Completed' },
            { remoteRequestId: 'req-failed', libraryExternalId: 'MANGA-02', status: 'failed' },
            { remoteRequestId: 'req-cancelled', libraryExternalId: 'MANGA-03', status: 'cancelled' },
            { remoteRequestId: 'req-queued', libraryExternalId: 'MANGA-04', status: 'queued' },
            { remoteRequestId: 'req-downloading', libraryExternalId: 'MANGA-05', status: 'downloading' },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<QueueView username="alice" />);

    expect(
      await screen.findByRole('button', { name: 'Cancel request MANGA-01' }),
    ).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-02' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-03' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-04' })).toBeEnabled();
    expect(screen.getByRole('button', { name: 'Cancel request MANGA-05' })).toBeEnabled();
  });
});
