import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { LibraryView } from './LibraryView';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('LibraryView', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('displays counts, canonical IDs, hydration badge, and triggers hydrate, reinject, and rescan actions', async () => {
    const user = userEvent.setup();
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'manga-1',
              providerId: 'local',
              canonicalIds: { local: 'manga-1', anilist: '105398', mal: '115714' },
              title: 'Sample Manga Volume',
              isAdult: false,
              mediaServerHint: 'komga',
              capabilitiesState: {
                authors: ['Example Author', 'Co Author'],
                artists: ['Example Artist'],
                tags: ['slice-of-life'],
                relativePath: 'Sample Manga Volume',
                chapterCount: 12,
                pageCount: 248,
                hasComicInfo: false,
              },
              updatedAt: '2026-12-01T00:00:00Z',
            },
          ],
        });
      }
      if (url === '/api/v1/library/manga-1/actions/hydrate' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          message: 'AniList metadata hydrated.',
          data: { hydrationStatus: 'hydrated' },
        });
      }
      if (url === '/api/v1/library/manga-1/actions/reinject_comicinfo' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          message: 'ComicInfo.xml re-injected.',
        });
      }
      if (url === '/api/v1/library/scan' && init?.method === 'POST') {
        return jsonResponse({
          ok: true,
          scannedWorks: 3,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    expect(await screen.findByText('Sample Manga Volume')).toBeInTheDocument();
    expect(screen.getByText('Example Author, Co Author')).toBeInTheDocument();
    expect(screen.getByText('12 chapters')).toBeInTheDocument();
    expect(screen.getByText('248 pages')).toBeInTheDocument();
    expect(screen.getByText('anilist: 105398')).toBeInTheDocument();
    expect(screen.getByText('mal: 115714')).toBeInTheDocument();
    expect(screen.getByText('Not Hydrated')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Hydrate Metadata' }));
    expect(await screen.findByText('AniList metadata hydrated.')).toBeInTheDocument();
    expect(screen.getByText('Hydrated')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Re-inject ComicInfo' }));
    expect(await screen.findByText('ComicInfo.xml re-injected.')).toBeInTheDocument();
    expect(screen.getByText('ComicInfo.xml')).toBeInTheDocument();

    await user.click(screen.getByRole('button', { name: 'Rescan Library' }));
    await waitFor(() => {
      expect(fetchMock).toHaveBeenCalledWith(
        '/api/v1/library/scan',
        expect.objectContaining({ method: 'POST', body: '{}' }),
      );
    });
    expect(await screen.findByText('Library scan completed (3 works).')).toBeInTheDocument();
  });

  it('derives hydrated status from hydratedSource/hydratedExternalId and maps hasComicInfo', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/library') {
        return jsonResponse({
          items: [
            {
              externalId: 'manga-2',
              providerId: 'local',
              canonicalIds: { local: 'manga-2', anilist: '99999' },
              title: 'Hydrated Series',
              subtitle: 'Fallback Subtitle',
              isAdult: false,
              mediaServerHint: 'komga:series:s1',
              capabilitiesState: {
                authors: ['Author One', 'Author Two'],
                artists: [],
                tags: ['action'],
                relativePath: 'Hydrated Series',
                chapterCount: 4,
                pageCount: 80,
                hydratedSource: 'anilist',
                hydratedExternalId: '99999',
                hasComicInfo: true,
              },
              updatedAt: '2026-12-02T00:00:00Z',
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<LibraryView />);

    expect(await screen.findByText('Hydrated Series')).toBeInTheDocument();
    expect(screen.getByText('Author One, Author Two')).toBeInTheDocument();
    expect(screen.getByText('Hydrated')).toBeInTheDocument();
    expect(screen.getByText('ComicInfo.xml')).toBeInTheDocument();
  });
});
