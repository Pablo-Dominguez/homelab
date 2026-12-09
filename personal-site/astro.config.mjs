// @ts-check
import { defineConfig } from 'astro/config';
import mdx from '@astrojs/mdx';
import sitemap from '@astrojs/sitemap';
import tailwindcss from '@tailwindcss/vite';

/**
 * `SITE_URL` is injected at build time (see Dockerfile + docker-compose.yml).
 * It drives canonical URLs, Open Graph tags, the sitemap and the RSS feed,
 * so it must be the public URL the site is reached at.
 */
const site = process.env.SITE_URL || 'https://example.com';

export default defineConfig({
  site,
  // `ignore` keeps both /blog and /blog/ working behind the reverse proxy.
  trailingSlash: 'ignore',
  build: {
    // Emit directory-style URLs (/about/ -> /about/index.html) so Caddy's
    // try_files can resolve clean paths without extension guessing.
    format: 'directory',
  },
  integrations: [
    mdx(),
    sitemap({
      // /404 is the error page and /contact/thanks is the no-JS confirmation landing spot.
      filter: (page) => !page.includes('/404') && !page.includes('/contact/thanks'),
    }),
  ],
  vite: {
    plugins: [tailwindcss()],
    server: {
      // `astro dev` has no Caddy in front of it, so proxy the contact API to the local service:
      //   cd contact && npm install && npm run dev
      proxy: {
        '/api': {
          target: process.env.CONTACT_DEV_URL || 'http://127.0.0.1:3000',
          changeOrigin: true,
        },
      },
    },
  },
});

