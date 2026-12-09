import { marked, Renderer } from 'marked'
import readingTime from 'reading-time'

export type BlogStatus = 'draft' | 'published' | 'archived'

export type BlogPost = {
  id: string
  slug: string
  title: string
  excerpt: string | null
  content: string
  cover_image_url: string | null
  cover_image_alt: string | null
  tags: string[]
  author_name: string
  status: BlogStatus
  published_at: string | null
  seo_title: string | null
  seo_description: string | null
  reading_time_minutes: number | null
  created_by: string | null
  created_at: string
  updated_at: string
}

export type BlogPostSummary = Pick<
  BlogPost,
  | 'id'
  | 'slug'
  | 'title'
  | 'excerpt'
  | 'cover_image_url'
  | 'cover_image_alt'
  | 'tags'
  | 'author_name'
  | 'published_at'
  | 'reading_time_minutes'
>

// Basic slugify: lowercase, spaces→hyphens, strip non-alphanumeric-hyphen.
export function slugify(input: string): string {
  return input
    .toLowerCase()
    .trim()
    .replace(/['"]/g, '')
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 80)
}

export function estimateReadingMinutes(markdown: string): number {
  const { minutes } = readingTime(markdown)
  return Math.max(1, Math.round(minutes))
}

// Configured once. GFM enabled for tables/autolinks. No `mangle` / `headerIds`
// args: those were removed in marked v12. We sanitize by trusting admin-only
// authorship (RLS enforced at DB).
marked.setOptions({ gfm: true, breaks: false })

// Every blog table is wrapped in a scroll container so a wide table scrolls
// inside its own box instead of making the page scroll sideways on phones.
const blogRenderer = new Renderer()
const renderTable = blogRenderer.table
blogRenderer.table = function (token) {
  return '<div class="blog-table-scroll">' + renderTable.call(this, token) + '</div>\n'
}

export async function renderMarkdown(md: string): Promise<string> {
  return marked.parse(md, { renderer: blogRenderer }) as string
}

export function postUrl(slug: string, base?: string): string {
  const root = base ?? 'https://www.localpunchcard.io'
  return `${root}/blog/${slug}`
}

export function formatDate(iso: string | null): string {
  if (!iso) return ''
  return new Date(iso).toLocaleDateString('en-US', {
    year: 'numeric',
    month: 'long',
    day: 'numeric',
  })
}

// Alt text for a blog cover image: the stored cover_image_alt, or the post title.
export function coverImageAlt(
  alt: string | null | undefined,
  fallback: string,
): string {
  const trimmed = alt?.trim()
  return trimmed ? trimmed : fallback
}
