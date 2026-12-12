/**
 * The canvas colour per palette: the *exact* sRGB that `--canvas` resolves to in
 * src/styles/global.css — `oklch(0.985 0.002 250)` → `#f9fafb` and
 * `oklch(0.185 0.004 250)` → `#111314`. They live in TypeScript because three
 * places need a literal that exists *before* (or outside) that stylesheet: the
 * critical inline CSS and the `theme-color` metas in BaseLayout.astro, and the
 * meta updates in src/scripts/ui.ts.
 *
 * global.css stays the source of truth once it is parsed — the critical rule
 * reads `var(--canvas)` and only falls back to these — so the hand-over has to
 * be invisible, which means these two values must be the tokens' own sRGB and
 * not an approximation of them. Verified with the stylesheet blocked against the
 * served page in Chromium and Firefox: `rgb(17, 19, 20)` and
 * `rgb(249, 250, 251)` either way. The first attempt here pinned `#1a1b1d`,
 * ~9 levels per channel lighter than the dark token, which is a visible step on
 * every cold load — exactly the flash this exists to remove.
 *
 * Re-derive both if a `--canvas` token changes. Nothing catches the drift
 * automatically: `tests/status/test_personal_site.sh` can assert the *shape* of
 * the inline rule but cannot convert oklch to sRGB, so a stale literal shows up
 * only in a browser (block the stylesheet in devtools and compare the canvas
 * with the served page).
 */
export const canvasColor = { light: '#f9fafb', dark: '#111314' } as const;
