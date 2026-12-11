import { defineCollection } from 'astro:content';
import { glob } from 'astro/loaders';
import { z } from 'astro/zod';

const blog = defineCollection({
  loader: glob({ pattern: '**/*.{md,mdx}', base: './src/content/blog' }),
  schema: z.object({
    title: z.string().max(120),
    description: z.string().max(300),
    /** ISO date, e.g. 2026-02-14 */
    pubDate: z.coerce.date(),
    updatedDate: z.coerce.date().optional(),
    tags: z.array(z.string()).default([]),
    draft: z.boolean().default(false),
    /** Optional cover image, relative to src/assets or an absolute /public path. */
    cover: z.string().optional(),
    coverAlt: z.string().optional(),
  }),
});

const projects = defineCollection({
  loader: glob({ pattern: '**/*.{md,mdx}', base: './src/content/projects' }),
  schema: z.object({
    title: z.string().max(80),
    /** Short pitch shown on the card. */
    summary: z.string().max(220),
    year: z.string().regex(/^\d{4}$/, 'Use a 4-digit year'),
    tags: z.array(z.string()).default([]),
    /**
     * Professional delivery (an employer or client), something built for myself,
     * or research and open-source work — the public repos behind the writing.
     * /projects renders the three as separate sections, so a personal build is
     * never mixed into the client work, and client work is never mistaken for
     * research software.
     */
    kind: z.enum(['professional', 'personal', 'research']).default('professional'),
    /** Sort order on /projects — lower numbers come first. Keep the most recent project at 1. */
    order: z.number().default(99),
    featured: z.boolean().default(false),
    links: z
      .array(
        z.object({
          label: z.string(),
          /** Absolute URL, e.g. a repository or package page. */
          href: z.url(),
        }),
      )
      .default([]),
    draft: z.boolean().default(false),
  }),
});

export const collections = { blog, projects };
