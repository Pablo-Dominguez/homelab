import type { APIContext } from 'astro';
import { site } from '../config/site';

export function GET(context: APIContext) {
  const base = (context.site ?? new URL(site.url)).href.replace(/\/$/, '');

  const body = `User-agent: *
Allow: /

# Generated at build time — keep it in sync with src/config/site.ts
Sitemap: ${base}/sitemap-index.xml
`;

  return new Response(body, {
    headers: { 'Content-Type': 'text/plain; charset=utf-8' },
  });
}
