/**
 * Theme + mobile menu controller.
 *
 * Both are wired with document-level event delegation and a global `bound`
 * flag, so this module is safe to execute on every page load *and* after
 * every client-side view transition (no duplicate listeners, no double toggles).
 */

import { canvasColor } from '../config/palette';

type Theme = 'light' | 'dark';

const STORAGE_KEY = 'theme';

/**
 * Marks a root element whose page arrived through a client-side navigation.
 * Only CSS reads it (entrance animations off — see `global.css`); it is never
 * removed, because the whole visit is client-side from here on.
 */
const CLIENT_NAV_CLASS = 'is-client-nav';

declare global {
  interface Window {
    __siteUiBound?: boolean;
  }
}

function systemTheme(): Theme {
  return window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
}

/** The visitor's explicit choice, or null when they have never used the toggle. */
function storedTheme(): Theme | null {
  try {
    const value = localStorage.getItem(STORAGE_KEY);
    return value === 'dark' || value === 'light' ? value : null;
  } catch {
    return null;
  }
}

function currentTheme(): Theme {
  return document.documentElement.classList.contains('dark') ? 'dark' : 'light';
}

/**
 * The theme the page *should* be showing. Needed after every ClientRouter swap:
 * the swapped-in markup is the statically built HTML, which has no `dark` class,
 * so without re-applying it here the palette snaps back to light mid-visit.
 */
function preferredTheme(): Theme {
  return storedTheme() ?? systemTheme();
}

/** True while the visitor is holding a text selection (i.e. mid drag-select). */
function hasTextSelection(): boolean {
  const selection = document.getSelection();
  if (!selection || selection.isCollapsed) return false;
  return selection.toString().trim().length > 0;
}

/**
 * The palette decision, applied to any root element. Split out of `applyTheme`
 * so `astro:before-swap` can stamp it onto the *incoming* document (which is
 * still detached from the DOM at that point) as well as onto the live one.
 */
function stampTheme(root: HTMLElement, theme: Theme): void {
  root.classList.toggle('dark', theme === 'dark');
  root.style.colorScheme = theme;
}

function applyTheme(theme: Theme): void {
  stampTheme(document.documentElement, theme);
  document
    .querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]')
    .forEach((meta) => {
      const media = meta.getAttribute('media') ?? '';
      if (theme === 'dark' && media.includes('dark')) meta.content = canvasColor.dark;
      if (theme === 'light' && media.includes('light')) meta.content = canvasColor.light;
    });
  syncToggles();
}

function syncToggles(): void {
  const isDark = currentTheme() === 'dark';
  document.querySelectorAll<HTMLElement>('[data-theme-toggle]').forEach((button) => {
    button.setAttribute('aria-pressed', String(isDark));
    button.setAttribute('aria-label', isDark ? 'Switch to light theme' : 'Switch to dark theme');
    button.setAttribute('title', isDark ? 'Switch to light theme' : 'Switch to dark theme');
    const label = button.querySelector<HTMLElement>('[data-theme-label]');
    if (label) label.textContent = isDark ? 'Light' : 'Dark';
  });
}

function toggleTheme(): void {
  const next: Theme = currentTheme() === 'dark' ? 'light' : 'dark';
  applyTheme(next);
  try {
    localStorage.setItem(STORAGE_KEY, next);
  } catch {
    /* private mode — the theme still applies for this page view */
  }
}

function setMenu(open: boolean): void {
  const panel = document.getElementById('mobile-nav');
  const button = document.querySelector<HTMLElement>('[data-menu-toggle]');
  if (!panel || !button) return;

  panel.dataset.open = String(open);
  panel.toggleAttribute('inert', !open);
  button.setAttribute('aria-expanded', String(open));
  button.setAttribute('aria-label', open ? 'Close menu' : 'Open menu');
  document.documentElement.classList.toggle('overflow-hidden', open);
}

function closeMenu(): void {
  setMenu(false);
}

function bind(): void {
  if (window.__siteUiBound) return;
  window.__siteUiBound = true;

  /**
   * A drag that ends over a link must not navigate — the visitor is selecting
   * text, not opening a page — but a *click* is not a drag, and swallowing one
   * breaks the site for anybody who holds a selection: with the earlier "any
   * click while a selection exists" guard, a navbar link did nothing at all, and
   * because `preventDefault()` cancelled the default action along with the
   * navigation the selection was not even collapsed, so the only way out was to
   * click an empty area. Both of those are the browser's job. The guard is
   * therefore scoped to what it was written for: a pointer that went down, moved
   * further than DRAG_SLOP and left a selection behind. `detail === 0` is a
   * keyboard activation (or a scripted click), which never drags.
   */
  const DRAG_SLOP = 4;
  let press: { x: number; y: number } | null = null;

  document.addEventListener(
    'pointerdown',
    (event) => {
      press = { x: event.clientX, y: event.clientY };
    },
    true,
  );

  document.addEventListener(
    'click',
    (event) => {
      const start = press;
      press = null;
      if (!start || event.detail === 0 || !hasTextSelection()) return;
      if (Math.hypot(event.clientX - start.x, event.clientY - start.y) <= DRAG_SLOP) return;
      event.preventDefault();
      event.stopPropagation();
    },
    true,
  );

  document.addEventListener('click', (event) => {
    const target = event.target;
    if (!(target instanceof Element)) return;

    if (target.closest('[data-theme-toggle]')) {
      toggleTheme();
      return;
    }

    const menuButton = target.closest('[data-menu-toggle]');
    if (menuButton) {
      const open = menuButton.getAttribute('aria-expanded') === 'true';
      setMenu(!open);
      return;
    }

    // Any link inside the mobile panel closes it.
    if (target.closest('#mobile-nav a')) closeMenu();
  });

  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') closeMenu();
  });

  // Follow the OS preference until the visitor makes an explicit choice.
  window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', (event) => {
    if (!storedTheme()) applyTheme(event.matches ? 'dark' : 'light');
  });

  /**
   * ClientRouter swaps in statically built markup, which carries no `dark` class
   * and no `color-scheme` inline style. Stamp the palette onto the *incoming*
   * document first: `astro:before-swap` hands us `ev.newDocument` before it is
   * inserted and before the new snapshot is taken, so the incoming page is
   * already dark at its first paint instead of being corrected afterwards.
   * `astro:after-swap` re-applies it to the live root (and fixes up the
   * theme-color metas and the toggles), `astro:page-load`/`pageshow` cover full
   * loads and back/forward-cache restores.
   */
  document.addEventListener('astro:before-swap', (event) => {
    const root = event.newDocument.documentElement;
    stampTheme(root, preferredTheme());
    // Entrance animations are for a page load, not a navigation: the arrival
    // animation on `main` is the entrance here (see the note next to
    // `.is-client-nav` in global.css). Set on the *incoming* root so it is in
    // place before the new snapshot is captured — the snapshot is where a
    // replayed hero fade-up would show up.
    root.classList.add(CLIENT_NAV_CLASS);
  });
  document.addEventListener('astro:after-swap', () => {
    applyTheme(preferredTheme());
    // Idempotent, and covers a swap path that does not carry root attributes.
    document.documentElement.classList.add(CLIENT_NAV_CLASS);
    closeMenu();
  });
  document.addEventListener('astro:page-load', () => {
    applyTheme(preferredTheme());
    closeMenu();
  });
  window.addEventListener('pageshow', () => applyTheme(preferredTheme()));
}

bind();
applyTheme(preferredTheme());

export { applyTheme, toggleTheme, systemTheme };
