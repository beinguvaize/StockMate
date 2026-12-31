import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import { AuthProvider } from './context/AuthContext'
import { TenantProvider } from './context/TenantContext'
import { NotificationProvider } from './context/NotificationContext'
import { OfflineProvider } from './context/OfflineContext'
import App from './App.jsx'
import { swUpdater } from './lib/swUpdateInstance'
import { isElectron } from './lib/offline/mode'
import { writesInFlight } from './lib/supabase'
import { getSyncing } from './lib/offline/syncEngine'
import { hasUnsavedWork } from './lib/unsavedWork'
import { reloadForMissingFile } from './lib/chunkReload'
import { isQuietLoadError } from './lib/rustcore/quietLoad'

// Any modal on screen: the shared Dialog and the native <dialog>.
const dialogOpen = () => {
  try { return !!document.querySelector('[role="dialog"], [aria-modal="true"], dialog[open]'); } catch { return false; }
};

// Chunk load failure = stale service worker after deploy. Reload forces SW to fetch fresh manifest.
// Not for the Rust core's own files: that check must never reload a page in use.
window.addEventListener('vite:preloadError', (e) => { if (!isQuietLoadError(e)) reloadForMissingFile(); });

// A deploy installs a new service worker, and skipWaiting/clientsClaim hand it
// this page straight away -- but the JavaScript already running is still the
// old build. lib/swUpdate.js decides when to reload onto the new one: at once
// if it lands while the page is still opening and untouched, otherwise at the
// next screen change or when the tab goes to the background -- never under a
// cart, an open dialog, a half-typed form or a save in flight. This is a
// billing app; reloading a bill to pick up a CSS change costs more than the
// stale build does. It also asks for a new build every 30 minutes and when
// the tab comes back (a single-page app never reloads, so the browser alone
// would never look), and shows "A new version is ready" with a Reload button
// that asks first over unsaved work (components/UpdateNotice.jsx). The handler
// above only catches the harder failure, where a lazy chunk has stopped
// existing.
if ('serviceWorker' in navigator) {
  swUpdater.configure({
    container: navigator.serviceWorker,
    isElectron,
    isSaving: () => writesInFlight() > 0 || getSyncing(),
    isBusy: () => hasUnsavedWork() || dialogOpen() || writesInFlight() > 0 || getSyncing(),
  });
}

// Prevent mouse scroll from changing number input values anywhere in the app.
document.addEventListener('wheel', (e) => {
  if (document.activeElement === e.target && e.target.type === 'number') {
    e.target.blur();
  }
}, { passive: true });

createRoot(document.getElementById('root')).render(
  <StrictMode>
    <AuthProvider>
      <TenantProvider>
        <NotificationProvider>
          <OfflineProvider>
            <App />
          </OfflineProvider>
        </NotificationProvider>
      </TenantProvider>
    </AuthProvider>
  </StrictMode>,
)
