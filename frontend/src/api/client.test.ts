import { beforeEach, describe, expect, it, vi } from 'vitest';
import { api, ApiError } from './client';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('api client mutating request headers and error parsing', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('sends Content-Type: application/json and empty JSON body on empty-body POST calls', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/logout') {
        return jsonResponse({ authenticated: false });
      }
      if (url === '/api/v1/library/scan') {
        return jsonResponse({ ok: true, message: 'Scan started.' });
      }
      if (url === '/api/v1/library/work-1/actions/hydrate') {
        return jsonResponse({ ok: true, message: 'Hydrated.', data: { hydrationStatus: 'hydrated' } });
      }
      if (url === '/api/v1/library/work-1/actions/reinject_comicinfo') {
        return jsonResponse({ ok: true, message: 'ComicInfo updated.' });
      }
      if (url === '/api/v1/extensions/ext-1/disable') {
        return jsonResponse({
          id: 'ext-1',
          repoId: 'repo-1',
          name: 'Sample Extension',
          version: '1.0.0',
          ecosystem: 'aidoku',
          downloadUrl: 'https://example.org/ext.aix',
          sha256: 'a'.repeat(64),
          status: 'disabled',
          jpProxyPolicy: 'never',
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    await api.logout();
    await api.scanLibrary();
    await api.hydrateLibraryWork('work-1');
    await api.reinjectComicInfo('work-1');
    await api.disableExtension('ext-1');

    expect(fetchMock).toHaveBeenCalledTimes(5);

    for (const [url, init] of fetchMock.mock.calls) {
      expect(typeof url).toBe('string');
      expect(init?.method).toBe('POST');
      expect(init?.body).toBe('{}');
      const headers = new Headers(init?.headers);
      expect(headers.get('Content-Type')).toBe('application/json');
    }
  });

  it('parses structured { error: { code, message } } responses into ApiError', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
      return jsonResponse(
        {
          error: {
            code: 'digest_mismatch',
            message: 'Expected SHA-256 digest does not match bundle.',
          },
        },
        409,
      );
    });

    await expect(api.approveExtension('ext-1', 'b'.repeat(64))).rejects.toMatchObject({
      name: 'ApiError',
      status: 409,
      code: 'digest_mismatch',
      message: 'Expected SHA-256 digest does not match bundle.',
    });

    try {
      await api.approveExtension('ext-1', 'b'.repeat(64));
    } catch (caught) {
      expect(caught).toBeInstanceOf(ApiError);
    }
  });
});
