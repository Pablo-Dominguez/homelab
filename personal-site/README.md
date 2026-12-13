# personal_site

Portfolio + blog, built as a fully static Astro site and shipped as two containers: **Caddy** serving
the build, and a small **contact API** that turns form submissions into email.

- **Astro 7** with MDX content collections — zero client JS unless a component needs it.
- **Tailwind CSS v4** with OKLCH design tokens, a near-monochrome graphite palette and a light/dark
  theme driven by a `.dark` class (no flash of the wrong theme — the choice is applied before
  first paint).
- **Self-hosted fonts** (Inter, Space Grotesk, JetBrains Mono via Fontsource) — no third-party
  requests, no cookie banner.
- **Caddy 2** serving static files with security headers, long-lived caching for hashed assets and a
  same-origin `/api/*` proxy to the contact service.
- **Express 5** contact API with Zod validation, a honeypot, per-IP rate limiting and SMTP delivery.

## Quick start (local)

```bash
npm install
npm run dev            # http://localhost:4321
```

The contact form posts to `/api/contact`. In development Astro proxies that path to
`http://127.0.0.1:3000`, so to exercise the real thing:

```bash
cd contact
npm install
npm run dev            # http://localhost:3000, dry-run: submissions are logged, not emailed
```

Both processes can run at once: the site on 4321, the API on 3000. If the API listens elsewhere, set
`CONTACT_DEV_URL=http://127.0.0.1:3001` before `npm run dev`.

## Scripts

| Command | What it does |
| --- | --- |
| `npm run dev` | Astro dev server with HMR on `:4321` |
| `npm run build` | Static build into `dist/` |
| `npm run preview` | Serve the built output locally |
| `npm run check` | `astro check` — TypeScript + Astro diagnostics |
| `npm run audit` | `npm audit` against the lockfile (triage; see *Dependency installs and advisories*) |
| `npm run audit:fix` | `npm audit fix` — patches the lockfile within the declared ranges, never `--force` |
| `npm run astro -- <cmd>` | Escape hatch for any Astro CLI command |

## Project structure

```
.
├── astro.config.mjs          # site URL, MDX, sitemap, Tailwind, dev API proxy
├── Caddyfile                 # static serving + /api proxy + security headers
├── Dockerfile                # node build stage → caddy runtime stage
├── docker-compose.yml        # web + contact, internal network, Traefik labels (commented)
├── .env.example              # copy to .env before `docker compose up`
├── contact/                  # the contact API (own package, own Dockerfile)
│   ├── src/server.js
│   └── .env.example
├── public/                   # favicon.svg + its generated PNG/ICO set, og.png (+ og.svg source), site.webmanifest, cv.pdf (unlinked — the CV is sent on request, see `site.contactTopics`)
├── tools/make-icons.py       # renders the favicon raster set from public/favicon.svg
└── src/
    ├── config/site.ts        # ← the one file to edit first
    ├── config/palette.ts      # the two canvas colours, before/outside the stylesheet (see "No white flash")
    ├── content.config.ts     # schemas for the blog and projects collections
    ├── content/
    │   ├── blog/*.mdx        # posts
    │   └── projects/*.mdx    # case studies
    ├── components/           # Header, Hero, cards, ContactForm, Icon, …
    ├── layouts/BaseLayout.astro
    ├── lib/utils.ts
    ├── pages/
    │   ├── index.astro       # hero, selected work, principles, latest posts, CTA
    │   ├── blog/index.astro  # archive grouped by year
    │   ├── blog/[...slug].astro
    │   ├── projects/index.astro
    │   ├── projects/[...slug].astro
    │   ├── about.astro
    │   ├── contact.astro
    │   ├── contact/thanks.astro # no-JS confirmation landing page (noindex)
    │   ├── 404.astro
    │   ├── robots.txt.ts     # generated from the build-time site URL
    │   └── rss.xml.ts
    ├── scripts/ui.ts         # theme toggle + mobile menu (works across view transitions)
    └── styles/global.css     # tokens, components, prose styles
```

## Making it yours

1. **`src/config/site.ts`** — name, role, headline, email, socials, nav, skills, experience, stats and
   the "currently" card. Every string on the site comes from here or from content files.
2. **Content** — add `.mdx` files to `src/content/blog/` and `src/content/projects/`. Frontmatter is
   validated; a bad field fails the build with a useful message.
3. **Brand** — one accent, one neutral ramp. Change the OKLCH values in `src/styles/global.css`
   (`--brand`, `--brand-soft`, `--brand-ink`, and the graphite `--canvas` / `--ink*` steps). Both
   palettes live in the same file: `:root` for light, `.dark` for dark. The two canvas values are
   mirrored as literals in `src/config/palette.ts` — change both together; see "No white flash" below.
4. **Social image and icons** — `public/og.png` is rendered from `public/og.svg`. Edit the SVG and
   re-export at 1200×630 (it must stay a raster format; most platforms ignore SVG). The favicon works
   the other way round: `public/favicon.svg` is the source, and `tools/make-icons.py` paints the
   rasters from it (`icon-192.png`, `icon-512.png`, `apple-touch-icon.png`, `maskable-512.png`,
   `favicon.ico`, `favicon-32.png`) — SVG alone is not enough, because Safari and iOS do not render an
   SVG favicon and an `apple-touch-icon` has to be a 180×180 PNG. Edit the SVG, run
   `python3 tools/make-icons.py` (needs Pillow), and both stay in step.
5. **Socials** — GitHub, LinkedIn and email (icon only) live in `site.ts` under `socials` and render
   in the hero, the footer and the `/about` and `/contact` rails. The address itself is printed once,
   on the `/contact` card, and everything else links there; `/rss.xml` still exists (and `<link
   rel="alternate">` still advertises it) but there is deliberately no RSS icon anywhere. The GitHub
   entry is read again — never re-typed as a literal — by the two profile CTAs: the button beside the
   `research` section heading on `/projects`, and the `More on GitHub` button in the closing band of
   every research and personal project page (client work has no public code, so it gets neither).

### Content conventions

Six rules the code assumes, so a well-meaning edit does not undo them:

- **The address appears once.** `site.email` is *printed* on `/contact` and in schema.org `Person`
  markup; the hero, header, footer, `/about` rail, form footer and the thanks page link to `/contact`.
  It is also the mail icon in the social row — an icon, never text.
- **One profile card.** `/` and `/about` both render `ProfileCard.astro` (avatar, the three stats,
  "Currently"); the rail only adds `sticky`. Edit the component, not the two pages, or the boxes drift
  apart again.
- **Surfaces come from `global.css`.** `.card` is a repeated grid item (radius `4xl`), `.panel` is a
  one-off container — sticky rail, form, CTA band, notice (radius `5xl`), and both are always paired
  with `.glass`. The principle and skill cards on `/` and `/about` are the same components
  (`PrincipleCard.astro`, `SkillGroupCard.astro`), and every closing invitation is `CtaPanel.astro`
  (`align="center"` on the homepage, `align="row"` at the end of a page).
- **The CV is a request, not a file.** `/about` renders a button to `/contact?topic=cv` instead of
  linking `public/cv.pdf`; `site.contactTopics` (one `{ id, subject, message }` per enquiry type) is
  serialised into the form's `data-topic-prefills` and filled in by `ContactForm`'s script, which only
  touches empty fields so an edited draft survives. Adding an enquiry type is one entry there plus a
  link to `?topic=<id>` — do not hardcode the copy in a page, and keep `message` above the API's
  20-character minimum. `public/cv.pdf` is left unlinked: delete it if the PDF should not be
  downloadable at all.
- **Professional work, personal projects and research are separate.** `/projects` groups by the
  `kind` field: `professional` (default, employer/client delivery), `personal` (the homelab) and
  `research` (the open-source repos — `farms-logistics`, `GenTT`, `FSM`). A personal build must set
  `kind: personal` so it never reads as client experience, and research software must set
  `kind: research` so it is not read as delivered client work; the detail page labels the three
  `Client work` / `Personal project` / `Research`. Four entries carry `links`, which render as
  buttons under the summary: the homelab and the three research repos, with Hackage added for `FSM`.
  The same split decides who gets a profile CTA: the `research` group heading carries a
  `GitHub profile` button, and the detail page of every `research`/`personal` entry ends with
  `More on GitHub` beside `Get in touch` — a `professional` page has no code to browse, so it shows
  only the contact button. Both read the URL from `site.socials`.
- **The writing archive can go quiet without losing anything.** `site.writing.published` (a `boolean`
  in `site.ts`, `false` today) is the one switch: while it is off `/blog` and the homepage section
  show `WritingNote.astro` (`site.writing.placeholder` — the quote and the "it is coming" line), the
  post pages are not built at all, `/rss.xml` stays valid but carries no items, and the posts stay
  untouched in `src/content/blog/`. Do not delete posts to hide them, and set the flag back to `true`
  rather than reintroducing a second empty-state somewhere else.

### Blog frontmatter

| Field | Type | Notes |
| --- | --- | --- |
| `title` | string (≤120) | required |
| `description` | string (≤300) | used for meta tags, cards and RSS |
| `pubDate` | date | `2026-02-14` |
| `updatedDate` | date | optional, shown in the article header |
| `tags` | string[] | rendered as chips |
| `draft` | boolean | drafts are excluded from pages, sitemap and RSS |
| `cover` / `coverAlt` | string | optional Open Graph image override |

Posts dated in the future are hidden in production builds and visible in `npm run dev`, so you can
write ahead without publishing.

### Project frontmatter

| Field | Type | Notes |
| --- | --- | --- |
| `title` | string (≤80) | required |
| `summary` | string (≤220) | card copy |
| `year` | `'2025'` | four-digit string |
| `tags` | string[] | first four are shown on the card |
| `kind` | `professional` \| `personal` \| `research` | `professional` by default; groups `/projects` |
| `order` | number | lower first (most recent = 1); default 99 |
| `featured` | boolean | featured projects fill the homepage grid |
| `links` | `{ label, href }[]` | external links (demo, repo, case study) |
| `draft` | boolean | hidden from every page |

## The contact service

`POST /api/contact` accepts JSON (or a plain form post from a browser without JavaScript):

```jsonc
{ "name": "...", "email": "...", "subject": "...", "message": "...", "company": "" }
```

| Response | Meaning |
| --- | --- |
| `200 { "ok": true }` | Delivered (or logged in dry-run mode) |
| `400 { "error", "issues" }` | Validation failed; `issues` lists field-level messages |
| `429 { "error" }` | Rate limited (default: 5 submissions per IP per 10 minutes) |
| `500 { "error" }` | SMTP failure — the UI tells the visitor to email directly |

A non-empty `company` field is the honeypot: the request is answered with `200` and silently dropped.

Form-encoded submissions (a browser with JavaScript disabled) get a `303` instead: success redirects
to `FORM_SUCCESS_PATH` — a static `/contact/thanks/` page, so the confirmation needs no script — and
failure returns to `/contact/?error=1`, where the enhancement explains what went wrong.

The service only listens on the compose network (`expose: 3000`); Caddy proxies `/api/*` to it, so the
browser never talks to a second origin. Rate-limit state is in memory — it resets on restart and is
per replica, which is the right trade-off for a single-container deployment.

### Environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `SMTP_HOST` / `SMTP_PORT` / `SMTP_SECURE` | — / `587` / derived | SMTP server; blank means dry-run |
| `SMTP_USER` / `SMTP_PASS` | — | Credentials, if the server needs them |
| `MAIL_TO` | `SMTP_USER` | Where enquiries are delivered |
| `MAIL_FROM` | `Website contact form <no-reply@example.com>` | Envelope sender |
| `MAIL_SUBJECT_PREFIX` | `[website]` | Prepended to the subject line |
| `REQUIRE_SMTP` | `false` | Fail to start instead of falling back to dry-run |
| `DRY_RUN` | `false` | Force dry-run even when SMTP is configured |
| `FORM_SUCCESS_PATH` | `/contact/thanks/` | No-JS success redirect (static confirmation page) |
| `FORM_ERROR_PATH` | `/contact/?error=1` | No-JS failure redirect (form explains the flag) |
| `RATE_LIMIT_WINDOW_MS` / `RATE_LIMIT_MAX` | `600000` / `5` | Rate-limit window and budget |
| `PORT` | `3000` | Listen port inside the container |

### Delivering the form by email (SMTP)

Out of the box **nothing is emailed**: with `SMTP_HOST` empty the service runs in **dry-run**
(nodemailer's `jsonTransport`) and only logs the submission —

```
[contact] DRY_RUN — message not delivered: [website] CV request
```

— which is what lets `docker compose up` (or `./scripts/start-homelab.sh`) work before any
credentials exist. The form still validates, still answers `200 { "ok": true }` and still redirects
to `/contact/thanks/`, so a dry-run stack *looks* like a working contact form. Turning it into real
mail is four steps.

In the homelab checkout one command does all four (it prompts for the app password, writes the
`PERSONAL_SITE_*` keys atomically, recreates only `personal-site-contact`, then reads the container's
own log back — the steps below stay as the reference, and apply as written to a standalone checkout):

```bash
./scripts/set-personal-site-smtp.sh --provider gmail --user you@gmail.com    # smtp.gmail.com:587
./scripts/set-personal-site-smtp.sh --provider brevo --user you@example.com \
  --from 'Portfolio <you@example.com>' --require-smtp --test
./scripts/set-personal-site-smtp.sh --dry-run     # print the plan; touch nothing
```

`--provider` covers `gmail`, `fastmail`, `brevo`, `smtp2go` and `custom` (then `--host/--port`); the
password is never echoed and never printed back, and a literal `$` is stored as `$$` so Compose's
dotenv does not interpolate it.

**1. Create an app password, not the account password.** Almost every provider refuses plain SMTP
logins, and an app password can be revoked on its own:

| Provider | Where | Host / port |
| --- | --- | --- |
| Gmail / Google Workspace | 2-Step Verification on, then <https://myaccount.google.com/apppasswords> (16 chars, strip the spaces) | `smtp.gmail.com` `587` (STARTTLS) or `465` (implicit TLS) |
| Fastmail | Settings → Privacy & Security → App passwords | `smtp.fastmail.com` `465` |
| Microsoft 365 | MFA on → Security → Additional security options → App passwords (often disabled by tenant policy; an SMTP relay is usually the way out) | `smtp.office365.com` `587` |
| Mailjet / Brevo / Postmark / SES (relay) | dashboard → SMTP credentials (user + token) | usually `587` |

**2. Put the values in `.env`.** The process reads the unprefixed `SMTP_*`/`MAIL_*` names; in the
homelab stack the `PERSONAL_SITE_*` names are mapped onto them in `docker-compose.services.yml`.

```bash
PERSONAL_SITE_SMTP_HOST=smtp.gmail.com
PERSONAL_SITE_SMTP_PORT=587
PERSONAL_SITE_SMTP_SECURE=false          # true only for implicit TLS on 465
PERSONAL_SITE_SMTP_USER=you@example.com
PERSONAL_SITE_SMTP_PASS="abcd efgh ijkl mnop"   # quote it: app passwords contain spaces
PERSONAL_SITE_MAIL_TO=you@example.com    # defaults to SMTP_USER
PERSONAL_SITE_MAIL_FROM="Website <you@example.com>"
PERSONAL_SITE_MAIL_SUBJECT_PREFIX="[website]"
PERSONAL_SITE_DRY_RUN=false              # env.example ships true: it forces dry-run by itself
PERSONAL_SITE_REQUIRE_SMTP=true          # a typo now fails at startup instead of dry-running
```

Four rules cover almost every "it validates but no mail arrives":

- **`DRY_RUN` wins over everything.** `DRY_RUN=true` forces dry-run even with perfect credentials,
  and `env.example` ships it as `true` on purpose (a fresh deploy must not try to send), so flipping
  it to `false` is a real step, not a formality.
- `MAIL_FROM` must be an address the account is allowed to send **as**. Gmail rewrites or rejects
  anything else (`550`/`553` in the log), and a custom domain must first be verified with the relay —
  a `no-reply@<your-own-domain>` sender on a Gmail account is refused, however plausible it looks.
- `REQUIRE_SMTP=true` is the switch that turns a bad host or password into a startup failure. Leave
  it off while experimenting, turn it on once a test message has arrived.
- `SMTP_SECURE` is not "use TLS". When it is unset the service derives it from the port (`465` ⇒
  `true`); on `587` nodemailer upgrades with STARTTLS by itself, so forcing `true` there fails the
  handshake, and on `465` leaving it `false` fails the same way. In the homelab stack the compose file
  always passes the variable (default `false`), so the derived default never applies there — set
  `PERSONAL_SITE_SMTP_SECURE=true` yourself when you move to `465`.

**3. Recreate the container** — the transport is built at startup, so a config change needs a
recreate, not a restart:

```bash
docker compose up -d --force-recreate contact   # standalone project (service `contact`)
./scripts/start-homelab.sh                      # in the homelab stack (service `personal-site-contact`)
```

**4. Verify, in this order.**

```bash
docker logs personal-site-contact | head -5
# [contact] listening on :3000 (production)   ← without ", dry run", SMTP is live
```

Then submit the real form at `https://<your site>/contact` (the `?topic=cv` prefill on `/about` is a
convenient body of text) and check three things: the inline status reads "Thanks — your message is
on its way", the log shows no `delivery failed`, and the mail arrives at `MAIL_TO` — look in spam
once, because a first message from a new sending domain often lands there.

Failure signatures, from the log:

| Log | Meaning |
| --- | --- |
| `Invalid login` / `535` | Wrong user or app password, or plain-password SMTP refused |
| `553` / `550 … not allowed` | `MAIL_FROM` is not the authenticated account (or an unverified domain) |
| `ECONNREFUSED` / `ETIMEDOUT` | Wrong port, or the container cannot reach the internet (it has egress by design — see the network notes) |
| `[contact] DRY_RUN — …` | `SMTP_HOST` is still empty, or `DRY_RUN=true` forces it |

The submission itself is never retried: a `500` is answered as "email me directly", which is why
`REQUIRE_SMTP=true` plus one successful test message is worth more than any amount of validation.

## Deploying with Docker

```bash
cp .env.example .env      # set SITE_URL, MAIL_TO and SMTP credentials
docker compose up --build -d
docker compose ps         # both services should report "healthy"
```

The site is then on <http://localhost:8080> (override with `WEB_PORT`). `SITE_URL` is a **build arg**:
it is baked into canonical tags, Open Graph URLs, the sitemap and RSS, so rebuilding is required when
it changes.

### Image layout

| Stage | Base | Purpose |
| --- | --- | --- |
| `deps` | `node:24-alpine` | `npm ci` in its own layer, cached until the lockfile changes |
| `build` | `deps` | `npm run build` with `SITE_URL` |
| `runtime` | `caddy:2-alpine` | ~40 MB image: Caddy config + `dist/`, no Node, no `node_modules` |

Both containers run with `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges` and a writable
`tmpfs` for scratch files. `caddy:2-alpine` ships no unprivileged account, so the Dockerfile creates
`caddy` (uid/gid 10001) and runs the server as that user on port 8080; the contact image runs as the
built-in `node` user on 3000. Neither needs a privileged port or a root shell.

### Dependency installs and advisories

Both Dockerfiles install with `npm ci --no-audit --no-fund` and `NPM_CONFIG_UPDATE_NOTIFIER=false`, so a
build log no longer prints the funding line, npm's "new major version" notice or an advisory summary.
That is deliberate: none of the three changes what gets installed, and the advice the summary gives —
`npm audit fix --force` — resolves to major bumps, and an `astro`/`vite` major is not a patch. The check
is a step of its own instead, run in the same image so the host needs no Node:

```bash
# Resolve the tree instead of trusting the shell's cwd — pointing `-v` at the repo root
# fails with "Could not read package.json: … /app/package.json".
SITE="$(git rev-parse --show-toplevel)/personal-site"

# report — reads the lockfile, writes nothing
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$SITE":/app -w /app \
  node:24-alpine npm run audit

# fix within the declared ranges, then review the lockfile like any other change
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$SITE":/app -w /app \
  node:24-alpine npm run audit:fix
git diff --stat personal-site/package-lock.json
```

`-u "$(id -u):$(id -g)"` and `-e HOME=/tmp` are load-bearing: without them the container leaves a
root-owned `package-lock.json` behind (and npm, finding no writable cache, can fail outright), which is
an ownership change no later `git add` repairs quietly. `npm run audit:fix` may create a `node_modules/`
in the checkout — gitignored, and excluded from both images by `.dockerignore`.

The contact service has its own tree, its own lockfile and its own `npm run audit`
(`--omit=dev`) — run the same command with `-v "$SITE/contact":/app`. To make a **build** prove the
tree is clean, switch the gate on — it fails while npm
reports anything at moderate or above:

```bash
sudo docker build --build-arg AUDIT=1 -t site-check personal-site              # web
sudo docker build --build-arg AUDIT=1 -t contact-check personal-site/contact   # contact
```

It is off by default because `./scripts/start-homelab.sh` builds these images on an ordinary `up`, and
a fresh advisory must not be able to break the stack. The two trees are not equally exposed: the web
image copies only `dist/` into the runtime stage, so no `node_modules` from it ever ships (an advisory
there is build-toolchain, not exploitable on the server), while the contact image ships `node_modules`
— which is why its audit is `--omit=dev` and its gate is the one worth watching.

**Current disposition (checked 2026-12-11).** `npm run audit` reports **7 moderate** findings, and
`npm run audit:fix` cannot clear them — it is not a matter of running it again:

| Package | Installed | Advisories | Pinned by |
| --- | --- | --- | --- |
| `css-what` | `7.0.0` | GHSA-4x64-245j-54h4, GHSA-2xp8-p559-r942, GHSA-9j36-46c5-8qff | `svgo@4.1.0` (latest) → `css-what@^7.0.0`, and `css-select@6.0.0` → `css-what@^7.0.0`. `7.0.0` is the **only** 7.x release: the fix is `css-what@8`, which neither parent allows. |
| `postcss-selector-parser` | `6.0.10` | GHSA-rj75-hqrm-r3gf | `@tailwindcss/typography@0.5.20` (latest) pins it **exactly** (`"6.0.10"`, no caret). |

The tree resolves `css-what` twice (under `svgo` and under `css-select`), which is how three advisories
become six counts; plus that one `postcss-selector-parser` node, that is npm's "7 moderate". So the only
levers are `npm audit fix --force` or an `overrides` block, and both break a declared range:
`css-what@8` under `svgo`/`css-select` is a semver-major API change that nothing on this host can
verify offline. Leaving them is the defensible outcome *because of what they are*: all of it is
build-time (the web image copies only `dist/`, no `node_modules` ships), and the inputs are the SVGs and
CSS in this repository — the advisories are about parsing attacker-controlled selectors, which no
visitor can inject here. The contact tree, whose `node_modules` really is in the image, audits **clean**
(0 findings, `--omit=dev`).

What ends this: a `svgo` release depending on `css-what@^8` (the blocker; `postcss-selector-parser`
follows `@tailwindcss/typography`). If an override is wanted anyway, the experiment is reversible —
the build is the test:

```bash
SITE="$(git rev-parse --show-toplevel)/personal-site"
# 1. add "overrides": { "css-what": "^8.0.0", "postcss-selector-parser": "^6.1.6" } to $SITE/package.json
sudo docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$SITE":/app -w /app \
  node:24-alpine npm install --package-lock-only
sudo docker build --build-arg AUDIT=1 -t site-check personal-site    # must still build
git checkout -- personal-site/package.json personal-site/package-lock.json   # rollback
```

`npm run audit:fix` is still worth running after a dependency bump: on 2026-12-11 it moved `astro`
7.4.14 → 7.5.0 plus 25 in-range packages (compiler bindings, `@astrojs/mdx`, shiki) — a real change that
needs the build to prove it, and a separate commit from any code edit.

### Behind Traefik

The compose file ships with the edge configuration commented out so a plain `docker compose up` works
without extra setup. To route through an existing Traefik:

1. `docker network create proxy` (once, if it does not exist).
2. Uncomment the `proxy` network in `networks:` and under the `web` service.
3. Uncomment the `labels:` block on `web` and set `SITE_HOST` in `.env`.
4. Remove the `ports:` mapping — traffic should arrive through Traefik only.
5. `docker compose up -d`.

TLS terminates at Traefik; Caddy runs with `auto_https off` and trusts `X-Forwarded-For` only from
private ranges, so the rate limiter still sees real client IPs.

### Health and operations

- `web`: `GET /healthz` → `200 ok`, served by Caddy itself (a container that cannot route is
  unhealthy even if the files exist).
- `contact`: `GET /healthz` → `{ "ok": true, "uptime": n }`.
- `web` waits for `contact` to be healthy before starting (`depends_on: condition: service_healthy`).
- Logs are capped at 10 MB × 3 files per service.

### URL handling in Caddy

- `try_files {path} {path}/index.html` resolves `/about` and `/about/` in a single hop — neither
  redirects, so internal links stay short without costing a round trip.
- A miss is a real `404` (there is no `/404.html` fallback inside `try_files`), which lets
  `handle_errors` serve the styled 404 page *with* the 404 status.
- `/_astro/*` is content-hashed and cached for a year; everything else revalidates.
- `handle /api/*` proxies to `{$CONTACT_UPSTREAM}`, so the form is same-origin in development and
  production alike.

### Troubleshooting

- **`permission denied … /var/run/docker.sock`** — your user is not in the `docker` group. Run
  `sudo usermod -aG docker "$USER"`, then log out and back in (or `newgrp docker`) before retrying.
- **`Bind for 0.0.0.0:8080 failed: port is already allocated`** — another process on the host already
  owns 8080 (VS Code's local server binds `127.0.0.1:8080` on this machine; check with
  `ss -ltnp | grep 8080`). Set `WEB_PORT=8088` in `.env`, then `docker compose up -d` again.
- **`web` never becomes healthy** — check that `contact` is healthy first (`docker compose ps`); `web`
  waits on it. `docker compose logs contact` shows SMTP/dry-run status at startup.
- **Contact form validates but no mail arrives** — `SMTP_HOST` is empty, so the service is in dry-run
  mode and only logs. Set the `SMTP_*` variables and `MAIL_TO`, or `REQUIRE_SMTP=true` to fail loudly.
  [Delivering the form by email](#delivering-the-form-by-email-smtp) has the provider list and the
  log signatures.
- **Edits are not visible after a deploy** — `docker compose up` only *builds* an image that does not
  exist yet, so an `up` happily reuses the previous build and serves the old `dist/`. Build explicitly
  first (`docker compose build web contact` here, or the equivalent `build personal-site-web
  personal-site-contact` from the root checkout), then `up`. In the root stack,
  `sudo docker images --format '{{.Repository}} {{.CreatedAt}}' | grep personal-site` shows when each
  image was built; if that predates your last commit, that is the whole explanation.
- **Canonical URLs point at `example.com`** — `SITE_URL` is a build arg; change it in `.env` and
  `docker compose up --build`.

## Accessibility and performance notes

- Skip link, single `<h1>` per page, landmarks, `aria-labelledby` on every section, visible
  `:focus-visible` rings and `prefers-reduced-motion` handled in CSS.
- No layout shift from fonts (`font-display: swap` + matched fallback metrics via Fontsource
  variables) and no third-party scripts at all.
- Only three icons-worth of JS on most pages: the theme toggle, the mobile menu and the contact form.
  Astro's `ClientRouter` keeps that state across navigations.
- Selecting text never disables the site. A click on a link with a live selection navigates and the swap
  clears the selection; only a *drag* is swallowed. `ui.ts` records where the pointer went down and
  cancels the click only when it travelled further than `DRAG_SLOP` (4 px) and left a selection behind —
  `detail === 0` (keyboard activation, scripted clicks) never drags. The first version of that guard
  swallowed every pointer click while a selection existed, so the navbar was dead until the visitor
  clicked an empty area, and because `preventDefault()` also cancelled the default action the selection
  was not even collapsed.
- Hashed assets under `/_astro/*` are served with `Cache-Control: immutable`; HTML revalidates.

### No white flash (dark theme)

Three separate things keep a visitor from ever seeing a canvas the palette did not choose, and each
one covers a case the others cannot. They are easy to undo by "tidying up", so they are pinned by
`tests/status/test_personal_site.sh` against the deployed bytes:

1. **The canvas is painted on `<html>`, not only on `<body>`** (`@layer base` in `global.css`).
   Without an author background on the root, the browser paints its own surface behind the document:
   white in a light scheme, and in a dark one a near-black of its own choosing — measured with every
   stylesheet blocked, `#121212` in Chromium and `#1c1b22` in Firefox, two different colours and
   neither of them `--canvas`. The root rule is also what a view-transition snapshot composites onto,
   so it is what a semi-transparent snapshot reveals.
2. **A copy of that rule is inlined into `<head>`** (`criticalCss` in `BaseLayout.astro`), before the
   stylesheet is even requested. `global.css` is a 55 kB render-blocking file (≈12 kB over the wire,
   compressed), so on a cold load over a slow link there is a window in which *no* stylesheet has been
   applied — measured as `html`/`body` computing to `rgba(0,0,0,0)` for the full 2 s of an artificial
   CSS delay, in both Chromium and Firefox. The inline rule themes the canvas in that window. It reads
   `var(--canvas)` and only falls back to the literals from `src/config/palette.ts`, which are the
   tokens' exact sRGB (`#f9fafb` / `#111314`), so the hand-over to the stylesheet is pixel-identical
   and the stylesheet stays the source of truth once parsed.
3. **`::view-transition-group(root)` carries the canvas colour** (`global.css`). `ClientRouter` runs a
   view transition per navigation, and a snapshot with transparent areas composites onto whatever is
   behind the top layer — the UA's own backdrop — unless the group supplies the palette. A navigation
   dissolves the incoming page over the outgoing one (below), which keeps the outgoing snapshot opaque,
   so in practice nothing shows through; the group keeps the colour as a fallback for a snapshot with
   transparent areas (a page shorter than the viewport).

The theme itself is applied by the inline script in `<head>` (before first paint), by
`astro:before-swap` onto the incoming document (`ev.newDocument.documentElement`), and again by
`astro:after-swap` on the live document. The middle one is not redundant: Astro builds the incoming
document with `DOMParser`, which never runs the inline theme script in its head, so it arrives with
`class=""`/`style=""` and therefore at the initial `color-scheme: normal` — a white canvas — until it
is stamped. Measured on both builds at `astro:before-swap`: the incoming `<html>` is
`class="scroll-pt-24" style=""` before the fix and `class="scroll-pt-24 dark" style="color-scheme: dark;"`
after it, for every navigation, in Chromium and Firefox alike.

### Navigation dissolves the incoming page over the outgoing one

Clicking a nav link used to dissolve one page into the next by accident: Astro hands the navigation to
`document.startViewTransition` and the stylesheet animated nothing, so the browser's own cross-fade ran
(`-ua-view-transition-fade-out` / `-fade-in` on `::view-transition-old/new(root)`, ~306 ms). That is not
a plain dissolve — the UA fades the old snapshot out with `plus-lighter`, an *additive* blend — so
half-way through, both snapshots are composited on top of each other at partial alpha and the result is
*brighter* than either page: a near-white frame in the light theme (the "white blip" between clicks), a
washed-out one in the dark theme. The sticky header dimmed or brightened with it because its blurred
backdrop is part of the snapshot that fades, which is what made the flicker look like a navbar problem
when it was the whole page.

Animating nothing removes the blip but makes the navigation a hard cut — correct, and too abrupt. The
fix is a dissolve in which only the incoming page is translucent:

```css
::view-transition-old(root) {
  animation: none;
  mix-blend-mode: normal;
}

::view-transition-new(root) {
  animation: 180ms ease-out both vt-dissolve; /* opacity 0 → 1 */
  mix-blend-mode: normal;
}
```

Both parts are load-bearing. `mix-blend-mode: normal` on *both* pseudo-elements turns the composition
into a blend instead of an addition (their UA default is `plus-lighter`), and leaving `-old(root)`
opaque means one full page is always underneath, so every frame is a convex combination of the two
snapshots and can never be brighter or darker than both. Give the old snapshot a fade-out as well and the
blip returns, because the moment both layers are semi-transparent the canvas shows through.

Measured with a per-frame screencast over four route pairs in both themes (short→tall, tall→short,
home→about, blog→projects), every frame classified pixel-by-pixel against a shot of the page before the
click and one after it settled — a frame is "off-envelope" where a pixel is brighter than the brighter
reference or darker than the darker one:

| | transition | frames off-envelope | worst pixel |
|---|---|---|---|
| UA cross-fade | ~306 ms | 1.4–2.0 % of the page, 4.4–5.1 % of the header | +42…+50 of 255 |
| swap (`animation: none` everywhere) | 41–96 ms | 0 | 0 |
| this dissolve | 169–254 ms | 0 | 0 |

The dissolve frames are also each explained by `(1-a)·old + a·new` with a residual of ≤0.9/255 (JPEG
noise) and a monotonic `a`, so nothing but a blend of the two pages is ever on screen — including when
the click starts from a scrolled page (Astro resets the offset inside the update callback, before the
incoming snapshot is taken, so the dissolve runs from where the visitor was to the top of the next page).
`prefers-reduced-motion: reduce` drops back to the swap; the universal duration rule in `global.css`
cannot do that, because `*` does not match view-transition pseudo-elements.

`::view-transition-group(root)` keeps the canvas colour as a fallback for snapshots with transparent
areas (a page shorter than the viewport), not as the mechanism — with the outgoing snapshot opaque there
is nothing to see through.

#### Nothing may move or replay while it dissolves

Two side effects of the swap were still visible *during* the 180 ms blend, and neither is a compositing
bug — both are ordinary layout/animation work happening while a snapshot of it fades:

- **The scrollbar.** `/` is 4325 px tall at a 1500×1400 viewport and scrolls; `/blog` is 1400 px and does
  not. As the scrollbar left the layout the header bar grew 1485 → 1500 px and the centred container
  moved 166.5 → 174 px, re-wrapping every line — mid-dissolve, so the page appeared to slide and shimmer
  as it faded. `html { scrollbar-gutter: stable }` (also inlined in the critical CSS, so the width is
  settled before the stylesheet parses) pins the geometry: identical on both pages, and equal to what a
  scrolling page already shows, so only short pages gain a 15 px strip of canvas on the right. Measure
  the header's rect, not `clientWidth`: Chromium keeps reporting 1500 on the short page even when the
  content is pinned at 1485.
- **The hero's entrance animation.** `.animate-fade-up` is static markup, so Astro re-creates it on every
  swap and the 450 ms fade-up starts over — inside the incoming snapshot, which is captured after the DOM
  update. Measured on the deployed build, arriving at `/` from `/about`: the hero is at `opacity: 0` on
  the first frame after the swap and ramps to 1 over ~880 ms while the dissolve runs, i.e. the dissolve
  faded in a home page with no hero and the hero then faded up on its own. `ui.ts` adds `is-client-nav`
  to the *incoming* root in `astro:before-swap`, and
  `.is-client-nav .animate-fade-up { animation: none }` makes the dissolve the only entrance. The rule is
  deliberately unlayered in `global.css`: `.animate-fade-up` is a generated utility, and a layered rule
  loses to it whatever its specificity. A first load still animates — only a swap sets the class.

Playwright masks the first one completely: it launches Chromium with `--hide-scrollbars`, so every
headless probe reports an unchanged width. Pass
`ignore_default_args=['--hide-scrollbars']` to see the reflow (and `clientWidth` alone will still not
show it once the gutter is reserved).

It can also invent a second, non-existent problem, so do not measure snapshot sharpness with it.
`device_scale_factor` *emulates* a HiDPI display rather than rendering at one: the compositor still
captures a 1× surface and the result is displayed at 2×, so `::view-transition-old(root)` measured ~40 %
of the live page's high-frequency (Laplacian) energy at 1.5×/2× while `-new(root)` measured 100 % — which
looks exactly like "the outgoing snapshot is captured at half resolution and the dissolve is blurry". It
is not. In a real 2× window (`chrome --force-device-scale-factor=2`, `devicePixelRatio === 2` with no
override), old and new both match the live page, and a 1-CSS-px black/white stripe pattern — which aliases
at 1× but is resolved at 2× — keeps its full standard deviation of 127.5 on all three. `image-rendering:
pixelated`/`crisp-edges` on the snapshot changes nothing in either setup and should not be added: it is a
compositor texture, not a replaced element, so CSS never touches it. Measure crispness only in a window
whose scale factor comes from the display.

The header is a snapshot of its own instead — `header.site-header { view-transition-name: site-header }`,
with `animation: none` and `mix-blend-mode: normal` on `::view-transition-old/new/group(site-header)`.
Left inside the root snapshot the bar is the one element that cannot dissolve cleanly: it is translucent
(`--glass-strong` is 0.88) and blurred, so the outgoing snapshot shows the *old* page's ink through it
while the incoming one shows the new page's — two texts inside one 64 px bar — and a `backdrop-filter`
layer is exactly the thing a compositor is entitled to sample differently while it is being captured.
Named, the pair is static: two opaque, un-animated layers with the new one painted over the old, so the
bar switches instantly and invisibly (the only difference between the two is the active-link pill).
Verified on the deployed build by marking `::view-transition-new(site-header)` with a probe animation —
the pseudo-element only exists if the name was captured in both snapshots — and by comparing the header
band pixel-by-pixel in every screencast frame of a `/` → `/about` navigation against the settled shot:
mean difference ≤0.06, worst pixel 7/255 on 0.7 % of the band, so a separately captured bar still renders
its own backdrop. `mix-blend-mode: normal` is load-bearing here for the opposite reason than on the root
pair: two *opaque* layers at the UA default `plus-lighter` add up to a washed-out bar.

An earlier attempt flattened the bar instead (`backdrop-filter: none` plus an opaque
`--glass-strong-solid` background while `html:active-view-transition` matched), on the theory that the
compositor was dropping its backdrop sample. It measured inert and was removed, along with its token — do
not re-add it; a named snapshot keeps the real bar and needs no per-transition styling.

What the test pins, so none of this is undone by a tidy-up: nothing may animate `-old(root)` or the
group (a rule that declares *no* animation passes — the group's canvas fallback is one — only an actual
`animation`/`animation-name` fails), `-new(root)` must carry the `vt-dissolve` fade-in, both must carry
`mix-blend-mode: normal`, and `@keyframes vt-dissolve` must have been emitted: an `animation` naming
keyframes that a build dropped is not an error anywhere, it just degrades to the hard cut. It also pins
the three remedies above against the deployed bytes: the header has `view-transition-name: site-header`
with a pair that animates nothing and blends normally, `html` carries `scrollbar-gutter: stable` in the
stylesheet *and* in both inlined critical-CSS rules, and the emitted CSS contains
`.is-client-nav .animate-fade-up { animation: none }`.

`scroll-behavior: smooth` (on `html`) is unrelated to any of this and stays: a navigation is not animated
by it, because Astro scrolls with an explicit `scrollTo({ behavior: "instant" })` inside the update
callback — sampled per frame from the bottom of a page, a nav click reaches the top in 252–285 ms with
`smooth`, `auto` or a `:has(:target)` variant alike. What the rule drives is an in-page `#hash` jump,
which is a ~900 ms glide with it and a 127 ms teleport without it.

## Editing the social image

`public/og.png` is a raster render of `public/og.svg`. Any SVG tool can regenerate it, e.g.:

```bash
npx --yes sharp-cli -i public/og.svg -o public/og.png resize 1200 630
```

Keep the same dimensions (1200×630) and filename so `BaseLayout.astro` and the OG/Twitter tags stay
correct.

## Licence

Content (posts, project write-ups, images) is © the site owner. Code is MIT — take what is useful.
