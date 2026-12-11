/**
 * ============================================================================
 *  EDIT ME — this is the only file you need to touch to make the site yours.
 *  Every string below is rendered somewhere on the site or in the SEO tags.
 * ============================================================================
 */

/** Must stay a subset of IconName in components/Icon.astro. */
export type SocialIcon = 'github' | 'linkedin' | 'x' | 'mail';

export interface SocialLink {
  /** Accessible label, also used as the tooltip. */
  label: string;
  href: string;
  icon: SocialIcon;
  /** Short handle for the accessible name; empty when the label says it all. */
  handle?: string;
}

export interface SkillGroup {
  title: string;
  items: string[];
}

export interface Role {
  company: string;
  role: string;
  period: string;
  summary: string;
  highlights: string[];
  stack?: string[];
}

/**
 * A prefilled enquiry: `/contact?topic=<id>` fills the subject and the message, so a
 * button elsewhere on the site starts a conversation instead of a blank form. The
 * client script only fills empty fields, which is why an edited draft survives.
 */
export interface ContactTopic {
  /** Query-string value: `/contact?topic=<id>`. */
  id: string;
  /** Prefilled subject line. */
  subject: string;
  /** Prefilled message body; the API rejects anything shorter than 20 characters. */
  message: string;
}

const fallbackUrl = 'https://example.com';
/** The one address: printed on /contact, and the mail icon in the social row. */
const email = 'pabdom03@ucm.es';

/**
 * Whether the writing archive is shown. `false` is deliberate right now: the
 * posts stay in `src/content/blog/` (nothing is deleted), but they are not
 * listed, not built as pages, not fed to RSS and not put in the sitemap, and
 * `/blog` shows the placeholder below instead. Flip it to `true` and everything
 * comes back on the next build. It is annotated `boolean` on purpose — as the
 * literal `false` it would make every `if` around it statically unreachable,
 * which then reads as dead code to whoever flips it back.
 */
const writingPublished: boolean = false;

export const site = {
  /** Canonical URL. Driven by the SITE_URL build arg in Docker. */
  url: (import.meta.env.SITE as string | undefined) ?? fallbackUrl,

  /** Short name used in the wordmark and browser title suffix. */
  name: 'Pablo',
  /** Full name used for SEO, schema.org and the footer. */
  fullName: 'Pablo Domínguez Balbás',
  /** One line under the hero headline. */
  role: 'AI & Data Engineer',
  /** The big hero headline. The final words get the accent colour. */
  headline: 'I build AI systems that survive production',
  headlineAccent: 'survive production',
  /** 1–2 sentences. Also used as the default meta description. */
  tagline:
    'Six years turning messy data into pipelines, models and interfaces people actually use — Python, Spark and SQL on Azure, Databricks and Snowflake, with mixed-integer models when the question is really an optimisation one.',
  location: 'Granada, Spain',
  timezone: 'Europe/Madrid',
  /**
   * The one public address, defined once at the top of this file. It is *printed*
   * exactly once — the card on /contact — plus schema.org Person markup in
   * BaseLayout.astro; every other surface (hero, header, footer, /about, the post
   * footer) links to /contact instead. It also has an icon in `socials` below.
   */
  email,
  /** Shown as a status pill in the hero. Set to '' to hide. */
  availability: 'Open to senior AI & data engineering roles',
  /**
   * Prefilled enquiry types for the contact form. The CV is deliberately **not** a
   * public download: the button on /about links to `/contact?topic=cv`, which fills in
   * the subject and the message below, so the visitor only adds a name and an address
   * and the PDF is sent by reply. Adding a topic is one entry here plus the link.
   */
  contactTopics: [
    {
      id: 'cv',
      subject: 'CV request',
      message:
        'Hi Pablo,\n\nCould you send me your CV? I would like to read it before we talk.\n\nHere are a line or two about the role, the team and/or the timeline:\n',
    },
  ] satisfies ContactTopic[],

  /** Used by <meta> tags, Open Graph and the RSS feed. */
  seo: {
    titleTemplate: '%s — Pablo Domínguez',
    defaultTitle: 'Pablo Domínguez — AI & Data Engineer',
    description:
      'Portfolio and writing by Pablo Domínguez Balbás, an AI and data engineer in Granada building LLM systems and the pipelines underneath them.',
    locale: 'en_US',
    twitterHandle: '', // EDIT ME if you want Twitter cards
  },

  nav: [
    { label: 'Work', href: '/projects' },
    { label: 'Writing', href: '/blog' },
    { label: 'About', href: '/about' },
    { label: 'Contact', href: '/contact' },
  ],

  /**
   * The icon row: GitHub, LinkedIn and email (icon only — the address itself is
   * printed once, on /contact, so a mail icon cannot repeat it). The RSS feed is
   * still built at /rss.xml with a `<link rel="alternate">` in the head, but it
   * deliberately has no visible icon anywhere.
   */
  socials: [
    {
      label: 'GitHub',
      href: 'https://github.com/Pablo-Dominguez',
      icon: 'github',
      handle: '@Pablo-Dominguez',
    },
    {
      label: 'LinkedIn',
      href: 'https://www.linkedin.com/in/pab-dom-bal/',
      icon: 'linkedin',
      handle: '/in/pab-dom-bal',
    },
    // `handle` stays a present-but-empty key (not an omitted one) so the array
    // elements keep one shape under `as const` — an omitted key would make
    // `social.handle` a type error for every element in the union.
    { label: 'Email', href: `mailto:${email}`, icon: 'mail', handle: '' },
  ] satisfies SocialLink[],

  /** Homepage "about" teaser + the /about page body. Plain strings. */
  about: {
    intro:
      'I started out as a mathematician and ended up as an engineer: six years building data and AI systems for retail, telecoms and consulting.',
    paragraphs: [
      'Most of my work sits between a model and a person — an agent that turns a question into SQL, a retrieval service that answers from documents, a pipeline that someone else has to run at three in the morning. The interesting part is rarely the model.',
      'I studied Mathematics in Seville and Granada, where Haskell was the main programming language on the syllabus. Everything I know about software engineering is self-taught — learned by reading other people’s code, shipping to production, and fixing what broke. Today, I spend much of my week on design and implementation, testing, creating documentation and mentoring.',
      'Between 2020 and 2023 I went back to university: a master’s in advanced mathematics, another in mathematics teaching, and the first year of a doctorate in optimisation. That detour is where the mixed-integer programming comes from, and it is public rather than a line on a CV — a supply-chain model re-released on open solvers, a timetabling prototype that documents exactly where its exact formulation breaks, and a CTL model checker published on Hackage.',
      'The rest of the time I run the infrastructure this site lives on: a single Linux host with two dozen containerised services behind one Traefik edge, DNS filtering for the whole house, a VPN, and a firewall I have written down. Writing the status tests for it taught me more about production than most of the tooling I have been paid to use.',
    ],
    principles: [
      {
        title: 'Start from the question',
        body: 'A model that answers the wrong question is an expensive dashboard. I spend the first days with the people who will actually use the thing.',
      },
      {
        title: 'Boring pipelines win',
        body: 'Idempotent jobs, versioned data, alerts that mean something. If it only runs from my laptop, it does not run.',
      },
      {
        title: 'Measure, then claim',
        body: 'A held-out set, a cost figure and a latency number before anyone says the model works.',
      },
      {
        title: 'Explain it to a non-engineer',
        body: 'If a stakeholder cannot follow the decision, the documentation is not finished.',
      },
    ],
  },

  skills: [
    {
      title: 'Data engineering',
      items: ['Python', 'Spark', 'PySpark', 'SQL', 'Airflow', 'Snowflake'],
    },
    {
      title: 'AI & agents',
      items: ['LangChain', 'LangGraph', 'ReAct', 'RAG', 'Ollama', 'TensorFlow', 'Keras'],
    },
    {
      title: 'Evaluation',
      items: ['Ragas', 'LangSmith', 'Arize Phoenix', 'MLflow'],
    },
    {
      title: 'Optimisation',
      items: ['MILP', 'Gurobi', 'PuLP', 'HiGHS', 'CBC', 'Genetic algorithms'],
    },
    {
      title: 'Platform',
      items: [
        'Azure',
        'Databricks',
        'Docker',
        'Traefik',
        'Caddy',
        'WireGuard',
        'FastAPI',
        'Git',
        'Linux',
      ],
    },
    {
      title: 'Foundations',
      items: ['Mathematics', 'Statistics', 'Model checking', 'Haskell', 'R', 'Scala'],
    },
    {
      title: 'Practice',
      items: ['Mentoring', 'Documentation', 'CI/CD', 'Agile delivery'],
    },
  ] satisfies SkillGroup[],

  experience: [
    {
      company: 'Capgemini',
      role: 'Senior Data & AI Engineer',
      period: 'Jan 2025 — Present',
      summary:
        'Design, development and deployment of AI solutions for a major retail client — from prototype to the pipelines that run them.',
      highlights: [
        'Own delivery end to end: Databricks, Snowflake and MLflow carry the models, along with the DevOps and implementation pipelines around them.',
        'Mentor junior developers in Python, Spark and SQL, and keep the technical work aligned with what the business actually asked for.',
        'The interesting constraint is governance — models, pipelines and data access all have to survive an audit, not just a demo.',
      ],
      stack: ['Databricks', 'Snowflake', 'MLflow', 'Python', 'Spark', 'SQL'],
    },
    {
      company: 'Inetum',
      role: 'Senior GenAI Engineer',
      period: 'May 2024 — Jan 2025',
      summary:
        'Architected an NLP-driven SQL agent framework so that people could question a database in plain language instead of writing queries.',
      highlights: [
        'Built it in Python, LangChain, LangGraph, FastAPI, Ollama, Docker and Azure — ReAct-style reasoning with tool-calling orchestration.',
        'Ran a swarm of agents across seven kinds of tool call, with enterprise rules and safety checks in front of anything that touched data.',
        'Set up the unglamorous half: Ragas for SQL correctness and answer faithfulness, LangSmith, AWS tracing and Arize Phoenix for observability, Active Directory RBAC for access, Confluence as a knowledge source.',
        'Mentored junior developers and owned the integration and deployment pipelines for the GenAI solutions.',
      ],
      stack: ['LangGraph', 'LangChain', 'FastAPI', 'Ollama', 'Azure', 'Docker', 'Snowflake'],
    },
    {
      company: 'Telefónica',
      role: 'AI & DevOps Engineer',
      period: 'May 2023 — May 2024',
      summary:
        'Integrated a custom retrieval-augmented generation solution into Microsoft Teams, making it accessible to teams across the company.',

      highlights: [
        'Designed an OpenAI-inspired internal framework for document-grounded answers over sources that had never been indexed together.',
        'Integrated the solution into Microsoft Teams, bringing company information, data sources and processes into one place.',
        'Kept improving retrieval based on the evidence — which questions it answered poorly, and why — rather than optimizing for the demo.',
      ],
      stack: ['RAG', 'Python', 'Azure', 'Docker'],
    },
    {
      company: 'University',
      role: 'Master’s degrees and a research year',
      period: 'Jul 2020 — May 2023',
      summary:
        'A deliberate detour back into mathematics: an MSc in advanced mathematics and a master’s in mathematics teaching, alongside the first year of doctoral research into the design of farm-to-biomethane supply chains.',
      highlights: [
        'The supply-chain work became a mixed-integer program over four commodity layers — slurry, dried product, methane and fertiliser — solved with Gurobi on the university licence, with a fixed-cost sweep over 81 parameter combinations to see where the network reorganises.',
        'The dissertation project was a CTL model checker in Haskell; it is on Hackage as FSM, with known-answer tables and QuickCheck properties over the labelling algorithm.',
        'Came out of it with the habit that stuck: write the formulation down, document exactly where it stops scaling, and make the experiments reproducible by someone who does not hold your solver licence.',
      ],
      stack: ['Gurobi', 'PuLP', 'HiGHS', 'Haskell', 'Python'],
    },
    {
      company: 'KPMG Spain',
      role: 'Data Scientist',
      period: 'Sep 2019 — Jul 2020',
      summary:
        'Two production projects in the first year: computer vision for road infrastructure, and demand forecasting for a fuel retailer.',
      highlights: [
        'Trained CNNs (OpenCV, cvlib, TensorFlow) to detect and classify road events so maintenance could happen before the asphalt failed.',
        'Built the PySpark ETL and the XGBoost demand models for Repsol, on Databricks over Azure, in weekly agile increments.',
      ],
      stack: ['PySpark', 'XGBoost', 'TensorFlow', 'Keras', 'Databricks', 'Azure'],
    },
    {
      company: 'IBM',
      role: 'DS & AI Intern',
      period: 'Jan 2019 — Aug 2019',
      summary:
        'The first year in the industry, in Madrid: data preparation and model evaluation alongside a data science team.',
      highlights: [
        'Assembled and checked the datasets the team modelled on — the year I learned that most of the work happens upstream of the model.',
        'Sat in on the evaluation discussions, which is where I picked up the habit of asking what a number is actually measuring.',
      ],
      stack: [],
    },
  ] satisfies Role[],

  /** The three numbers inside the profile card (hero on `/`, rail on `/about`). Delete entries to hide. */
  stats: [
    { value: '6+', label: 'years in data & AI' },
    { value: '5', label: 'engineering teams' },
    { value: 'MSc', label: 'Advanced Mathematics' },
  ],

  /** The "Currently" list inside the profile card. */
  now: {
    title: 'Currently',
    items: [
      { label: 'Building', value: 'Retail AI on Databricks and Snowflake' },
      { label: 'Self-hosting', value: 'Two dozen services behind one Traefik edge' },
      { label: 'Reading', value: 'Designing Machine Learning Systems' },
      { label: 'Learning', value: 'Portuguese, leve leve' },
    ],
  },

  /**
   * The writing archive. While `published` is false `/blog` and the homepage's
   * writing section render `placeholder` instead of the post list (see
   * `writingPublished` above), so the section can go quiet without a single
   * post being deleted.
   */
  writing: {
    published: writingPublished,
    placeholder: {
      eyebrow: 'In the backlog',
      /** Rendered inside curly quotes, so no quote marks here. */
      quote:
        'A blank page is just a staging table — the posts are queued up, they have simply not been committed yet.',
      note:
        'Notes on LLM features, evaluation and the pipelines underneath them are being written. The first batch lands here soon.',
    },
  },
} as const;
