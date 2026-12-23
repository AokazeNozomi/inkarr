import type { ReactNode } from 'react';
import {
  BookOpen,
  ExternalLink,
  ListChecks,
  LogOut,
  Puzzle,
  Settings,
} from 'lucide-react';

export type NavTab = 'library' | 'queue' | 'extensions' | 'settings';

const NAV_ITEMS: Array<{ id: NavTab; label: string; icon: typeof BookOpen }> = [
  { id: 'library', label: 'Library', icon: BookOpen },
  { id: 'queue', label: 'Queue & Requests', icon: ListChecks },
  { id: 'extensions', label: 'Extensions', icon: Puzzle },
  { id: 'settings', label: 'Settings', icon: Settings },
];

export function Layout({
  activeTab,
  onSelectTab,
  username,
  authMode,
  onLogout,
  children,
}: {
  activeTab: NavTab;
  onSelectTab: (tab: NavTab) => void;
  username?: string | null;
  authMode?: string | null;
  onLogout: () => void;
  children: ReactNode;
}) {
  const showSignOut = authMode !== 'external';
  return (
    <div className="flex min-h-screen bg-[#0B0D14] text-slate-100">
      <aside className="hidden w-60 shrink-0 flex-col border-r border-[#1F2638] bg-[#0E111A] md:flex">
        <div className="flex items-center gap-2.5 border-b border-[#1F2638] px-5 py-4">
          <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-indigo-500/20 text-indigo-300 ring-1 ring-indigo-500/40">
            <BookOpen className="h-5 w-5" />
          </div>
          <div>
            <div className="text-sm font-semibold tracking-wide text-white">Inkarr</div>
            <div className="text-[11px] uppercase tracking-wider text-indigo-300/80">Beta</div>
          </div>
        </div>

        <nav aria-label="Primary navigation" className="flex-1 space-y-1 p-3">
          {NAV_ITEMS.map(({ id, label, icon: Icon }) => {
            const active = activeTab === id;
            return (
              <button
                key={id}
                type="button"
                onClick={() => onSelectTab(id)}
                className={`flex w-full items-center gap-3 rounded-lg px-3 py-2 text-sm font-medium transition ${
                  active
                    ? 'bg-indigo-500/20 text-indigo-200 ring-1 ring-indigo-500/35'
                    : 'text-slate-400 hover:bg-[#171C2B] hover:text-slate-100'
                }`}
              >
                <Icon className="h-4 w-4 shrink-0" />
                {label}
              </button>
            );
          })}
        </nav>

        <div className="space-y-2 border-t border-[#1F2638] p-3">
          <a
            href="/api-docs"
            target="_blank"
            rel="noreferrer"
            className="flex items-center justify-between rounded-lg px-3 py-2 text-xs font-medium text-slate-400 transition hover:bg-[#171C2B] hover:text-slate-100"
          >
            <span>API Docs</span>
            <ExternalLink className="h-3.5 w-3.5" />
          </a>
          <div className="flex items-center justify-between rounded-lg bg-[#141926] px-3 py-2">
            <span className="truncate text-xs text-slate-300">{username ?? 'Admin'}</span>
            {showSignOut ? (
              <button
                type="button"
                onClick={onLogout}
                aria-label="Sign out"
                className="rounded p-1 text-slate-400 transition hover:bg-slate-800 hover:text-white"
              >
                <LogOut className="h-3.5 w-3.5" />
              </button>
            ) : null}
          </div>
        </div>
      </aside>

      <div className="flex min-w-0 flex-1 flex-col">
        <header className="flex items-center justify-between border-b border-[#1F2638] bg-[#0E111A] px-4 py-3 md:hidden">
          <div className="flex items-center gap-2">
            <BookOpen className="h-5 w-5 text-indigo-400" />
            <span className="font-semibold text-white">Inkarr</span>
          </div>
          {showSignOut ? (
            <button
              type="button"
              onClick={onLogout}
              aria-label="Sign out"
              className="rounded-lg border border-[#232B40] px-2.5 py-1.5 text-xs text-slate-300"
            >
              Sign out
            </button>
          ) : null}
        </header>

        <nav
          aria-label="Mobile navigation"
          className="flex gap-1 overflow-x-auto border-b border-[#1F2638] bg-[#0E111A] px-3 py-2 md:hidden"
        >
          {NAV_ITEMS.map(({ id, label, icon: Icon }) => {
            const active = activeTab === id;
            return (
              <button
                key={id}
                type="button"
                onClick={() => onSelectTab(id)}
                className={`flex shrink-0 items-center gap-1.5 rounded-lg px-3 py-1.5 text-xs font-medium ${
                  active ? 'bg-indigo-500/20 text-indigo-200' : 'text-slate-400'
                }`}
              >
                <Icon className="h-3.5 w-3.5" />
                {label}
              </button>
            );
          })}
        </nav>

        <main className="mx-auto w-full max-w-6xl flex-1 px-4 py-6 sm:px-6 lg:px-8">{children}</main>
      </div>
    </div>
  );
}
