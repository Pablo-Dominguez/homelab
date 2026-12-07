/** Shared formatting helpers. */

const DEFAULT_DATE: Intl.DateTimeFormatOptions = {
  day: 'numeric',
  month: 'short',
  year: 'numeric',
};

export function formatDate(date: Date | string, options: Intl.DateTimeFormatOptions = {}): string {
  const value = typeof date === 'string' ? new Date(date) : date;
  if (Number.isNaN(value.getTime())) return '';
  return new Intl.DateTimeFormat('en-GB', { ...DEFAULT_DATE, ...options, timeZone: 'UTC' }).format(
    value,
  );
}

/** ISO string for <time datetime="..."> */
export function toIsoDate(date: Date | string): string {
  const value = typeof date === 'string' ? new Date(date) : date;
  return value.toISOString().slice(0, 10);
}

/**
 * Rough reading time from the raw Markdown body.
 * 220 wpm is a conservative average for technical writing.
 */
export function readingTime(body: string | undefined, wordsPerMinute = 220): number {
  if (!body) return 1;
  const words = body.trim().split(/\s+/).length;
  return Math.max(1, Math.round(words / wordsPerMinute));
}

export function pluralize(count: number, singular: string, plural = `${singular}s`): string {
  return count === 1 ? singular : plural;
}

/** Sort newest first, tolerant of missing/invalid dates. */
export function byDateDesc(
  a: { data: { pubDate: Date } },
  b: { data: { pubDate: Date } },
): number {
  return b.data.pubDate.valueOf() - a.data.pubDate.valueOf();
}

/** 2026-02-14 -> 2026/02/14, used for <time> and permalinks. */
export function slugifyTag(tag: string): string {
  return tag
    .toLowerCase()
    .trim()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/(^-|-$)/g, '');
}
