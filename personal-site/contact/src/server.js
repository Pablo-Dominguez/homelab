/**
 * Contact API — POST /api/contact
 *
 * Contract (JSON):
 *   { name, email, subject?, message, company? }   company is a honeypot and must be empty
 *   200 { ok: true }
 *   400 { error, issues? }
 *   429 { error }
 *   500 { error }
 *
 * A plain HTML form post (application/x-www-form-urlencoded) is also accepted and answered with a
 * 303 redirect: success lands on FORM_SUCCESS_PATH, a static page, so the confirmation works with
 * JavaScript switched off. Failures return to the form with ?error=1 for the UI to explain.
 */
import express from 'express';
import rateLimit from 'express-rate-limit';
import helmet from 'helmet';
import nodemailer from 'nodemailer';
import { z } from 'zod';

const PORT = Number(process.env.PORT ?? 3000);
const ENV = process.env.NODE_ENV ?? 'development';

const smtpHost = process.env.SMTP_HOST ?? '';
const smtpPort = Number(process.env.SMTP_PORT ?? 587);
const smtpSecure = process.env.SMTP_SECURE ? process.env.SMTP_SECURE === 'true' : smtpPort === 465;

const MAIL_TO = process.env.MAIL_TO ?? process.env.SMTP_USER ?? '';
const MAIL_FROM = process.env.MAIL_FROM ?? 'Website contact form <no-reply@example.com>';
const SUBJECT_PREFIX = process.env.MAIL_SUBJECT_PREFIX ?? '[website]';

/**
 * Redirect targets for a form post (no JavaScript). Success points at a static confirmation page, so
 * it needs no script; failure goes back to the form, where the enhancement explains what happened.
 */
const FORM_SUCCESS_PATH = process.env.FORM_SUCCESS_PATH ?? '/contact/thanks/';
const FORM_ERROR_PATH = process.env.FORM_ERROR_PATH ?? '/contact/?error=1';

/**
 * Delivery is dry-run when DRY_RUN=true *or* when no SMTP host is configured. The second case keeps
 * `docker compose up` usable out of the box (messages are logged, not sent); set REQUIRE_SMTP=true
 * to fail fast in production instead.
 */
const DRY_RUN = process.env.DRY_RUN === 'true' || !smtpHost;

if (ENV === 'production' && !DRY_RUN && !MAIL_TO) {
  console.error('[contact] SMTP_HOST is set but MAIL_TO (or SMTP_USER) is missing — cannot deliver.');
  process.exit(1);
}

if (DRY_RUN) {
  if (process.env.REQUIRE_SMTP === 'true') {
    console.error('[contact] REQUIRE_SMTP=true but SMTP_HOST is not configured.');
    process.exit(1);
  }
  if (ENV === 'production') {
    console.warn(
      '[contact] No SMTP configured — running in dry-run mode. Messages are logged to stdout only. ' +
        'Set SMTP_HOST / SMTP_USER / SMTP_PASS / MAIL_TO to deliver email.',
    );
  }
}

/* -------------------------------------------------------------------------- */
/* Mail transport                                                             */
/* -------------------------------------------------------------------------- */

const transporter = DRY_RUN
  ? nodemailer.createTransport({ jsonTransport: true })
  : nodemailer.createTransport({
      host: smtpHost,
      port: smtpPort,
      secure: smtpSecure,
      auth: process.env.SMTP_USER
        ? { user: process.env.SMTP_USER, pass: process.env.SMTP_PASS ?? '' }
        : undefined,
      // Give a hung SMTP server a chance to fail before the proxy gives up.
      connectionTimeout: 10_000,
      greetingTimeout: 10_000,
      socketTimeout: 20_000,
    });

/** Minimal HTML escaping — the email body renders user input. */
function escapeHtml(value) {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

async function sendEnquiry({ name, email, subject, message }) {
  const line = subject?.trim() ? subject.trim() : `New message from ${name}`;

  const text = [
    `Name:    ${name}`,
    `Email:   ${email}`,
    `Subject: ${line}`,
    '',
    message,
    '',
    '---',
    'Sent from the contact form.',
  ].join('\n');

  const html = `
    <div style="font:15px/1.6 -apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;color:#18181b">
      <h2 style="margin:0 0 16px;font-size:18px">${escapeHtml(line)}</h2>
      <p style="margin:0 0 4px"><strong>Name:</strong> ${escapeHtml(name)}</p>
      <p style="margin:0 0 16px"><strong>Email:</strong> ${escapeHtml(email)}</p>
      <pre style="margin:0;padding:16px;border-radius:12px;background:#f4f4f5;white-space:pre-wrap;font:inherit">${escapeHtml(
        message,
      )}</pre>
      <p style="margin:16px 0 0;font-size:12px;color:#71717a">Sent from the contact form.</p>
    </div>
  `;

  const info = await transporter.sendMail({
    from: MAIL_FROM,
    to: MAIL_TO,
    replyTo: `${name} <${email}>`,
    subject: `${SUBJECT_PREFIX} ${line}`.slice(0, 180),
    text,
    html,
  });

  if (DRY_RUN) {
    console.log('[contact] DRY_RUN — message not delivered:', JSON.parse(info.message).subject);
  }

  return info;
}

/* -------------------------------------------------------------------------- */
/* Validation                                                                 */
/* -------------------------------------------------------------------------- */

const EMAIL_PATTERN = /^[^\s@]+@[^\s@.]+(\.[^\s@.]+)+$/;

const contactSchema = z.object({
  name: z.string().trim().min(2, 'Please tell me your name.').max(80),
  email: z
    .string()
    .trim()
    .max(160)
    .regex(EMAIL_PATTERN, 'That email address does not look right.'),
  subject: z.string().trim().max(120).optional().default(''),
  message: z
    .string()
    .trim()
    .min(20, 'A little more detail, please — at least 20 characters.')
    .max(4000),
  /** Honeypot: hidden in the UI, so anything here means a bot. */
  company: z.string().max(200).optional().default(''),
});

/* -------------------------------------------------------------------------- */
/* App                                                                        */
/* -------------------------------------------------------------------------- */

const app = express();
app.disable('x-powered-by');

// Behind Caddy (and optionally Traefik) every hop is a private address, so this resolves the real
// client IP for rate limiting without trusting arbitrary X-Forwarded-For headers from the internet.
app.set('trust proxy', 'loopback, linklocal, uniquelocal');

app.use(helmet());
app.use(express.json({ limit: '32kb' }));
app.use(express.urlencoded({ extended: false, limit: '32kb' }));

const limiter = rateLimit({
  windowMs: Number(process.env.RATE_LIMIT_WINDOW_MS ?? 10 * 60 * 1000),
  limit: Number(process.env.RATE_LIMIT_MAX ?? 5),
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Too many messages from this address. Please try again in a few minutes.' },
});

function wantsJson(req) {
  return Boolean(req.is('application/json'));
}

function reply(req, res, status, payload) {
  if (wantsJson(req)) return res.status(status).json(payload);
  // No-JS fallback: a real static page on success, the form with a flag on failure.
  return res.redirect(303, status === 200 ? FORM_SUCCESS_PATH : FORM_ERROR_PATH);
}

app.get('/healthz', (_req, res) => {
  res.json({ ok: true, uptime: Math.round(process.uptime()) });
});

app.post('/api/contact', limiter, async (req, res) => {
  const parsed = contactSchema.safeParse(req.body ?? {});

  if (!parsed.success) {
    const issues = parsed.error.issues.map((issue) => ({
      field: issue.path.join('.') || 'form',
      message: issue.message,
    }));
    return reply(req, res, 400, { error: issues[0]?.message ?? 'Invalid submission.', issues });
  }

  const { company, ...enquiry } = parsed.data;

  // Silently accept honeypot hits: bots get a 200 and never reach SMTP.
  if (company.trim().length > 0) {
    console.log('[contact] honeypot triggered, dropping submission');
    return reply(req, res, 200, { ok: true });
  }

  try {
    await sendEnquiry(enquiry);
    return reply(req, res, 200, { ok: true });
  } catch (error) {
    console.error('[contact] delivery failed:', error instanceof Error ? error.message : error);
    return reply(req, res, 500, {
      error: 'The message could not be sent. Please email me directly.',
    });
  }
});

app.use((_req, res) => {
  res.status(404).json({ error: 'Not found' });
});

// Express 5 forwards rejected async handlers here automatically.
app.use((error, _req, res, _next) => {
  if (error?.type === 'entity.too.large') {
    return res.status(413).json({ error: 'That message is too long.' });
  }
  if (error instanceof SyntaxError && 'body' in error) {
    return res.status(400).json({ error: 'Malformed JSON body.' });
  }
  console.error('[contact] unhandled error:', error);
  res.status(500).json({ error: 'Unexpected server error.' });
});

/* -------------------------------------------------------------------------- */
/* Lifecycle                                                                  */
/* -------------------------------------------------------------------------- */

const server = app.listen(PORT, '0.0.0.0', () => {
  console.log(`[contact] listening on :${PORT} (${ENV}${DRY_RUN ? ', dry run' : ''})`);
});

function shutdown(signal) {
  console.log(`[contact] ${signal} received, shutting down`);
  server.close(() => {
    transporter.close();
    process.exit(0);
  });
  // Do not hang forever on keep-alive connections.
  setTimeout(() => process.exit(1), 10_000).unref();
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
