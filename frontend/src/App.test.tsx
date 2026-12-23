import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

describe('App external authentication mode', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
  });

  it('renders external authentication notice with Retry and no password inputs when unauthenticated', async () => {
    const user = userEvent.setup();
    let statusCalls = 0;

    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        statusCalls += 1;
        return jsonResponse({
          authMode: 'external',
          setupRequired: false,
          authenticated: false,
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    const { container } = render(<App />);

    expect(
      await screen.findByRole('heading', { name: 'External Authentication Required' }),
    ).toBeInTheDocument();
    expect(screen.getByText('Remote-User')).toBeInTheDocument();
    expect(screen.getByText('TRUSTED_PROXIES')).toBeInTheDocument();
    expect(container.querySelectorAll('input[type="password"]')).toHaveLength(0);

    const retryButton = screen.getByRole('button', { name: 'Retry' });
    await user.click(retryButton);

    await waitFor(() => {
      expect(statusCalls).toBe(2);
    });
  });

  it('renders the app without local Sign out buttons when externally authenticated', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = typeof input === 'string' ? input : input.toString();
      if (url === '/api/v1/auth/status') {
        return jsonResponse({
          authMode: 'external',
          setupRequired: false,
          authenticated: true,
          username: 'proxy-user',
        });
      }
      if (url === '/api/v1/library') {
        return jsonResponse({ items: [] });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    });

    render(<App />);

    expect(await screen.findByText('proxy-user')).toBeInTheDocument();
    expect(screen.queryAllByRole('button', { name: /sign out/i })).toHaveLength(0);
  });
});
