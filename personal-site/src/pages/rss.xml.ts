import rss from '@astrojs/rss';
import { getCollection } from 'astro:content';
import type { APIContext } from 'astro';
import { site } from '../config/site';

export async function GET(context: APIContext) {
  // The feed stays a valid RSS document at /rss.xml (it is still advertised with
  // <link rel="alternate"> and asserted by tests/status/test_personal_site.sh),
  // but it carries no items while the writing archive is a placeholder. Same
  // flag as /blog: flip `site.writing.published` and the posts come back here too.
  const showPosts: boolean = site.writing.published;
  const posts = showPosts
    ? (
        await getCollection('blog', ({ data }) => !data.draft && data.pubDate <= new Date())
      ).sort((a, b) => b.data.pubDate.valueOf() - a.data.pubDate.valueOf())
    : [];

  return rss({
    title: site.seo.defaultTitle,
    description: site.seo.description,
    site: context.site ?? site.url,
    items: posts.map((post) => ({
      title: post.data.title,
      description: post.data.description,
      pubDate: post.data.pubDate,
      link: `/blog/${post.id}/`,
      categories: post.data.tags,
    })),
    customData: `<language>en-gb</language><copyright>© ${new Date().getFullYear()} ${site.fullName}</copyright>`,
  });
}
