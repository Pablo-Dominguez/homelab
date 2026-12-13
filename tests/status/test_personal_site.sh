#!/bin/bash
# ============================================================
# personal_site — portfolio + blog, and its contact form API
# ============================================================
# Two containers behind one origin: `personal-site-web` (Caddy serving the Astro
# build from /srv and proxying /api/* to the contact service) and
# `personal-site-contact` (Express + Zod + nodemailer; dry-run while no SMTP host
# is configured, so a test submission is logged and discarded, never sent).
#
# This is the stack's only *public* service, so most assertions here are the
# inverse of the admin-UI tests: the site must answer 200 to anyone (no `auth`,
# no `*-local-only` allowlist — CrowdSec and the shared rate limit are the
# perimeter), and the contact container must stay off the edge network. The
# header checks pin the Caddyfile's own security headers, which is also why the
# router deliberately has no `sec-headers` middleware (it would loosen
# referrer-policy) — see AGENTS.md.
#
# Note on the POST probes: the contact limiter allows 5 requests / 10 min per IP.
# A second run of this suite inside that window therefore sees 429, which is the
# limiter doing its job, so those assertions skip instead of failing.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_helpers.sh"
parse_verbose "$@"
set_service_name "personal_site"
log_header "Personal Site (portfolio + contact form)"

# Router hosts: $PERSONAL_SITE_DOMAIN and the optional second name
# $PERSONAL_SITE_ALT_DOMAIN, both from _helpers.sh, which mirrors the nested
# defaults in docker-compose.services.yml (user.<STREAMING_DOMAIN>; alt unset, so
# the rule reads `Host(a) || Host(a)` and requests no extra certificate). Unlike
# the admin UIs this one is reachable from the WAN too, and through the same
# letsencrypt resolver, so a hairpin still answers 200 — only the certificate
# and the allowlists differ.
#
# SITE_CANONICAL_HOST is the origin the *image* was built to declare
# (PERSONAL_SITE_URL, i.e. the SITE_URL build arg). Either router host may be
# canonical — moving it is a PERSONAL_SITE_URL change plus a rebuild, not a
# migration — so the expectation is read from .env instead of assuming the
# primary name; the assertion below also checks that it names a host this router
# actually answers on.
PERSONAL_SITE_URL="${PERSONAL_SITE_URL:-https://${PERSONAL_SITE_DOMAIN}}"
PERSONAL_SITE_URL="${PERSONAL_SITE_URL%/}"
SITE_CANONICAL_HOST="${PERSONAL_SITE_URL#*://}"
SITE_CANONICAL_HOST="${SITE_CANONICAL_HOST%%/*}"

log_info "--- Containers ---"
for site_container in personal-site-web personal-site-contact; do
    check_container_running "$site_container"
    check_container_healthy "$site_container"
done
# USER caddy (uid 10001) / USER node (uid 1000): neither needs a privileged port
# (Caddy binds 8080, Express 3000) and neither writes outside its tmpfs.
check_container_user "personal-site-web" "caddy"
check_container_user "personal-site-contact" "node"
check_no_published_ports "personal-site-web"
check_no_published_ports "personal-site-contact"
check_routed_through_traefik "personal-site-web"

log_info ""
log_info "--- Network Placement ---"
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Network placement — Docker checks disabled"
else
    site_networks() {
        docker_cmd inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}' "$1" 2>/dev/null | tr -s ' '
    }

    web_nets="$(site_networks personal-site-web)"
    if echo "$web_nets" | grep -q 'proxy_network' && echo "$web_nets" | grep -q 'personal-site-net'; then
        log_pass "personal-site-web is dual-homed ($web_nets)"
    else
        log_fail "personal-site-web networks are '${web_nets:-unknown}' — expected proxy_network + personal-site-net"
    fi

    # The contact API has SMTP egress and nothing else: on the edge network it
    # could reach Traefik, the admin UIs and both backends, which is exactly the
    # blast radius a public-facing container must not have.
    contact_nets="$(site_networks personal-site-contact)"
    if echo "$contact_nets" | grep -q 'proxy_network'; then
        log_fail "personal-site-contact is attached to proxy_network — the contact API must stay off the edge"
    else
        log_pass "personal-site-contact is off the edge network (${contact_nets:-none})"
    fi

    contact_labels="$(docker_cmd inspect personal-site-contact --format '{{json .Config.Labels}}' 2>/dev/null)"
    if echo "$contact_labels" | grep -q 'traefik'; then
        log_fail "personal-site-contact carries Traefik labels — it must only be reachable through Caddy"
    else
        log_pass "personal-site-contact has no Traefik labels (reached only via /api/* on Caddy)"
    fi

    # Dual-homed router: without this label the Docker provider can pick the
    # personal-site-net address and Docker's isolation chain DROPs Traefik's
    # SYNs (30 s dial timeout → 504, see AGENTS.md).
    web_labels="$(docker_cmd inspect personal-site-web --format '{{json .Config.Labels}}' 2>/dev/null)"
    if echo "$web_labels" | grep -q 'traefik.docker.network.*proxy_network'; then
        log_pass "personal-site-web pins traefik.docker.network=proxy_network"
    else
        log_fail "traefik.docker.network=proxy_network is missing — routing would be a coin flip"
    fi
fi

log_info ""
log_info "--- Container Hardening ---"
if [ "$SKIP_DOCKER_CHECKS" = "1" ]; then
    log_skip "Hardening flags — Docker checks disabled"
else
    for site_container in personal-site-web personal-site-contact; do
        inspect_site() { docker_cmd inspect -f "$1" "$site_container" 2>/dev/null; }

        if [ "$(inspect_site '{{.HostConfig.ReadonlyRootfs}}')" = "true" ]; then
            log_pass "$site_container: root filesystem is read-only"
        else
            log_fail "$site_container: root filesystem is writable (expected read_only: true)"
        fi

        if inspect_site '{{json .HostConfig.CapDrop}}' | grep -q 'ALL'; then
            log_pass "$site_container: all capabilities dropped (cap_drop: ALL)"
        else
            log_fail "$site_container: cap_drop does not contain ALL"
        fi

        if inspect_site '{{json .HostConfig.SecurityOpt}}' | grep -q 'no-new-privileges'; then
            log_pass "$site_container: no-new-privileges is set"
        else
            log_fail "$site_container: no-new-privileges is missing"
        fi

        if inspect_site '{{json .HostConfig.Tmpfs}}' | grep -q '/tmp'; then
            log_pass "$site_container: /tmp is a tmpfs (the only writable path)"
        else
            log_fail "$site_container: no tmpfs at /tmp — a read-only rootfs would break it"
        fi

        case "$site_container" in
            personal-site-web)     site_mem_expected=268435456 ;; # 256M
            personal-site-contact) site_mem_expected=201326592 ;; # 192M
            *)                     site_mem_expected=0 ;;
        esac
        site_mem="$(inspect_site '{{.HostConfig.Memory}}')"
        if [ "${site_mem:-0}" = "$site_mem_expected" ]; then
            log_pass "$site_container: memory is capped at $site_mem_expected bytes"
        else
            log_fail "$site_container: memory limit is '${site_mem:-unknown}' (expected $site_mem_expected) — an internet-facing container must have one"
        fi
        unset -f inspect_site
    done
fi

log_info ""
log_info "--- Public Access (no auth, no allowlist) ---"
# check_router pins the hostname to $HOST_IP (curl --resolve), so SNI, Host and
# the certificate are all validated without trusting public DNS: from the LAN
# this name resolves through AdGuard's wildcard rewrite.
check_router "$PERSONAL_SITE_DOMAIN" "200"
check_http "$PERSONAL_SITE_URL" "200"
# A 401 would mean someone re-added the shared `auth` (which also breaks the
# no-JS form post and every crawler). Assert the challenge is absent *and* that
# the anonymous request actually got a page: "no WWW-Authenticate" is also true
# of a 000 or a Traefik 404, i.e. of a site that is not deployed at all.
site_headers="$(curl -s -o /dev/null -D - -w '\nSTATUS:%{http_code}' \
    --connect-timeout 10 --max-time 15 "$PERSONAL_SITE_URL" 2>/dev/null)"
site_status="$(printf '%s\n' "$site_headers" | sed -n 's/^STATUS://p')"
if printf '%s\n' "$site_headers" | grep -qi '^www-authenticate:'; then
    log_fail "Traefik answered with a basic-auth challenge — auth was re-added to the router"
elif [ "$site_status" = "200" ]; then
    log_pass "No WWW-Authenticate challenge and the homepage answers 200 anonymously"
else
    log_fail "No WWW-Authenticate, but the homepage answered ${site_status:-nothing} — the public router is not serving"
fi

log_info ""
log_info "--- Headers & Pages ---"
# These come from the Caddyfile's security_headers snippet, and they are the
# reason the router carries no `sec-headers` middleware: that one would overwrite
# referrer-policy with `no-referrer` and replace the Permissions-Policy.
check_header "$PERSONAL_SITE_URL" "strict-transport-security" "max-age=31536000"
check_header "$PERSONAL_SITE_URL" "x-frame-options" "DENY"
check_header "$PERSONAL_SITE_URL" "referrer-policy" "strict-origin-when-cross-origin"
# nosniff is the one header Traefik's own "404 page not found" also sets, so it
# cannot distinguish "Caddy served this" from "the route is missing" on its own:
# only assert it once $site_status (the probe above) proved Caddy answered 200.
if [ "$site_status" = "200" ]; then
    check_header "$PERSONAL_SITE_URL" "x-content-type-options" "nosniff"
else
    log_skip "x-content-type-options — no 200 from Caddy to check (Traefik's error page sets nosniff too)"
fi

check_http "$PERSONAL_SITE_URL/healthz" "200"
check_http_body_contains "$PERSONAL_SITE_URL/healthz" "ok"
check_http "$PERSONAL_SITE_URL/robots.txt" "200"
check_http "$PERSONAL_SITE_URL/rss.xml" "200"

# The canonical URL comes from the SITE_URL *build arg*, so this asserts what
# went into the image rather than merely that the page renders: a wrong SITE_URL
# produces a perfectly healthy site whose canonical/OG/sitemap links point at
# another origin. The expectation comes from .env (either router host may be the
# canonical one), and it must name a host this router answers on — otherwise the
# page declares an origin nobody can reach, and no runtime check would say so.
if [ "$SITE_CANONICAL_HOST" = "$PERSONAL_SITE_DOMAIN" ] ||
   { [ -n "${PERSONAL_SITE_ALT_DOMAIN:-}" ] && [ "$SITE_CANONICAL_HOST" = "$PERSONAL_SITE_ALT_DOMAIN" ]; }; then
    log_pass "canonical origin $SITE_CANONICAL_HOST is a host of the personal-site router"
else
    log_fail "PERSONAL_SITE_URL names '$SITE_CANONICAL_HOST', which is neither $PERSONAL_SITE_DOMAIN nor ${PERSONAL_SITE_ALT_DOMAIN:-<alt unset>} — the page would declare an origin this router does not serve"
fi
check_http_body_contains "$PERSONAL_SITE_URL" "rel=\"canonical\" href=\"https://${SITE_CANONICAL_HOST}"

# The CV is not a public download any more: the /about button opens the contact
# form prefilled (`?topic=cv`, filled in by `site.contactTopics`), so it must
# point at /contact and the form must carry the prefill payload. Asserting both
# halves is the point — the link alone would pass with the script gone.
check_http "$PERSONAL_SITE_URL/about" "200"
check_http_body_contains "$PERSONAL_SITE_URL/about" 'href="/contact?topic=cv"'
check_http "$PERSONAL_SITE_URL/contact" "200"
check_http_body_contains "$PERSONAL_SITE_URL/contact" "data-topic-prefills"

# The hero's second CTA is "More about me" → /about. It used to be "Read the
# notes" → /blog, which `site.writing.published: false` leaves as a placeholder.
# The homepage CTA panel repeats the label with the same classes, so a body-wide
# match alone cannot prove the hero changed: pin the label/href pair *and* the
# disappearance of the old CTA.
check_http_body_contains "$PERSONAL_SITE_URL" 'href="/about" class="btn btn-ghost">More about me'
homepage_body="$(curl -s -k --connect-timeout 10 --max-time 15 "$PERSONAL_SITE_URL" 2>/dev/null)"
if [ -z "$homepage_body" ]; then
    log_skip "\"Read the notes\" absence — homepage body empty (cannot check)"
elif printf '%s' "$homepage_body" | grep -q 'Read the notes'; then
    log_fail "The homepage still offers the old \"Read the notes\" hero CTA"
else
    log_pass "The homepage hero no longer offers \"Read the notes\""
fi

# Anti-flash invariants (2026-12-12). Three failures look identical in a browser
# — a full-screen flash of a canvas the palette never chose — and all of them are
# invisible to every other check here (the page renders, the HTML is valid, the
# build is green):
#   1. the canvas: `html` must carry an *author* background, including a copy
#      inlined in <head> that exists before the stylesheet is parsed. Until then
#      the UA paints its own surface — measured with every stylesheet blocked,
#      white in a light scheme and `#121212` (Chromium) / `#1c1b22` (Firefox) for
#      a dark one, i.e. engine-specific and never this palette's `#111314` — so
#      a cold load over a slow link flashes a foreign colour for as long as
#      global.css takes. The document Astro parses for a client-side navigation
#      does not even run the inline theme script, so it starts at the initial
#      `color-scheme: normal`, i.e. white, until `astro:before-swap` stamps it;
#   2. the transition tree: `::view-transition-group(root)` must carry the canvas
#      colour, or the ClientRouter transition composites a snapshot with
#      transparent areas onto that same UA backdrop;
#   3. the transition itself: no snapshot may animate and both must blend
#      normally. The UA default cross-fades with `plus-lighter`, an *additive*
#      blend of two half-transparent snapshots that is brighter than either
#      page — the white blip between clicks; a root dissolve is a double
#      exposure of two different layouts and was rejected by eye after it had
#      measured clean. The motion lives on `main` instead (asserted below).
# The inlined rule and the two stylesheet rules are asserted against the deployed
# bytes (the served HTML and the emitted stylesheet), not the sources, so a
# refactor that drops any of them fails here.
site_css_path="$(printf '%s' "$homepage_body" | grep -oE '/_astro/[A-Za-z0-9._-]+\.css' | head -1)"
if [ -z "$homepage_body" ]; then
    log_skip "Anti-flash critical CSS — homepage body empty (cannot check)"
else
    # Both palettes: the dark rule is the one that prevents the white flash for a
    # dark-theme visitor, the light rule is what keeps a light-theme visitor from
    # getting the dark fallback (the pinned fallbacks are the only values that
    # work before --canvas exists).
    site_flash_missing=""
    for site_needle in \
        '<style>html{background-color:var(--canvas' \
        'html.dark{background-color:var(--canvas'; do
        printf '%s' "$homepage_body" | grep -qF "$site_needle" \
            || site_flash_missing="$site_flash_missing [$site_needle]"
    done
    if [ -z "$site_flash_missing" ]; then
        log_pass "Inlined critical CSS themes the canvas before the stylesheet parses"
    else
        log_fail "Inlined critical CSS is missing or incomplete:$site_flash_missing — the canvas stays the UA's own (white, or a near-black this palette never chose) until global.css arrives (flash)"
    fi
fi
if [ -z "$site_css_path" ]; then
    log_skip "Canvas / view-transition rules — no stylesheet referenced by the homepage"
else
    site_css="$(curl -s -k --connect-timeout 10 --max-time 20 "$PERSONAL_SITE_URL$site_css_path" 2>/dev/null)"
    if printf '%s' "$site_css" | grep -Eq 'html\{[^}]*background-color:var\(--canvas\)'; then
        log_pass "The stylesheet paints the canvas on <html>, not only on <body>"
    else
        log_fail "$site_css_path has no 'html{…background-color:var(--canvas)}' — the canvas falls back to the UA surface behind the body"
    fi
    # Split on `}` and look inside the declaration block instead of matching a
    # literal `…{background-color:var(--canvas)}`: the group rule also carries
    # `animation: none`, and a reformatted or reordered declaration must not read
    # as "the fallback is gone".
    if printf '%s' "$site_css" | tr '}' '\n' \
        | grep -F '::view-transition-group(root)' \
        | grep -qF 'background-color:var(--canvas)'; then
        log_pass "::view-transition-group(root) carries the canvas colour (no white frame mid-transition)"
    else
        log_fail "$site_css_path does not set a background on ::view-transition-group(root) — a page transition can composite onto white"
    fi
    # 3. the transition itself is a swap: no snapshot animates, on either side.
    #    Three shapes were measured here. The UA default (nothing declared)
    #    cross-fades with `plus-lighter`, i.e. *adds* two half-transparent
    #    snapshots into a frame brighter than either page — the white blip. A
    #    root dissolve (opaque `-old`, `-new` fading in) stays inside the
    #    [old, new] envelope and measured 0.00 % off it, and was still rejected
    #    by eye: a dissolve of two different pages is a double exposure for its
    #    whole length. The shape that both measured and *looked* clean is the
    #    swap, and the motion moved onto the real page (checked below). So no
    #    root pseudo-element may declare an animation, and both keep
    #    `mix-blend-mode: normal` as the guard for a UA that animates them
    #    anyway. Asserted on the *emitted* bytes: these are bare pseudo-element
    #    selectors that an optimizer could drop, and nothing looks wrong at rest.
    site_vt_blocks="$(printf '%s' "$site_css" | tr '}' '\n' | grep 'view-transition-.*(root)')"
    site_vt_animated=""
    while IFS= read -r site_vt_rule; do
        [ -n "$site_vt_rule" ] || continue
        case "$site_vt_rule" in
            *'view-transition-old(root)'* | *'view-transition-new(root)'* | *'view-transition-group(root)'*)
                # A rule that declares *no* animation is fine — the group's
                # canvas fallback is exactly that, and treating it as a failure
                # would flag any future split of these rules. Only an actual
                # animation re-creates the flash or the ghosting, whichever
                # longhand or shorthand spells it out.
                site_vt_anim_decls="$(printf '%s' "$site_vt_rule" \
                    | grep -oE 'animation(-name)?:[^;}]*')"
                if [ -n "$site_vt_anim_decls" ] \
                    && printf '%s\n' "$site_vt_anim_decls" \
                        | grep -vqE '^animation(-name)?:[[:space:]]*(none|0m?s)([[:space:]]*!important)?$'; then
                    site_vt_animated="$site_vt_animated [$site_vt_rule]"
                fi
                ;;
        esac
    done <<< "$site_vt_blocks"
    if [ -z "$site_vt_animated" ]; then
        log_pass "No view-transition snapshot is animated (the navigation is a swap)"
    else
        log_fail "$site_css_path animates a snapshot:$site_vt_animated — a fade on ::view-transition-old(root) lets the canvas through (the flash), a fade-in on ::view-transition-new(root) is the dissolve of two pages that reads as a double exposure, and an animated group fades both at once"
    fi
    site_vt_blend_missing=""
    for site_vt_pseudo in old new; do
        printf '%s\n' "$site_vt_blocks" \
            | grep -F "view-transition-$site_vt_pseudo(root)" \
            | grep -Eq 'mix-blend-mode:\s*normal' \
            || site_vt_blend_missing="$site_vt_blend_missing [::$site_vt_pseudo]"
    done
    if [ -z "$site_vt_blend_missing" ]; then
        log_pass "Both root snapshots blend normally instead of additively (mix-blend-mode: normal)"
    else
        log_fail "$site_css_path leaves mix-blend-mode at the UA default (plus-lighter) on$site_vt_blend_missing — if either snapshot is ever animated the two half-transparent layers add up to a frame brighter than either page (the flash)"
    fi
    # 4. the bar stays inside the one page snapshot. It got a
    #    `view-transition-name` of its own while the root dissolve shipped; with
    #    a swap there is nothing to gain from splitting it out, and a
    #    translucent, `backdrop-filter`ed element is the one thing a compositor
    #    may render differently inside a snapshot (that was the "the navbar
    #    changed" half of the original report), so the name must be gone rather
    #    than merely un-animated.
    if printf '%s' "$site_css" | grep -qF 'view-transition-name:site-header'; then
        log_fail "$site_css_path lifts the header into a snapshot of its own (view-transition-name:site-header) — with a swap there is nothing to animate, and a blurred, translucent bar is the one element whose snapshot can look different from the page"
    else
        log_pass "The header is not split into its own snapshot (one page, one snapshot)"
    fi
    # 5. the layout must not reflow mid-arrival: `/` scrolls and `/blog` does
    #    not, so an `auto` gutter changes the content width by 15px between the
    #    two (measured: the header bar 1485 -> 1500px, the centred container
    #    166.5 -> 174px) while the page is fading. The gutter is reserved, and it
    #    is reserved in the inlined critical CSS too, so the width is settled
    #    before the stylesheet parses.
    if printf '%s' "$site_css" | grep -Eq 'html\{[^}]*scrollbar-gutter:stable'; then
        log_pass "The stylesheet reserves the scrollbar gutter on <html> (no width change between pages)"
    else
        log_fail "$site_css_path does not set 'scrollbar-gutter: stable' on html — navigating from a scrolling page to a short one re-widens the layout by the scrollbar's 15px while the arrival runs"
    fi
    site_critical="$(printf '%s' "$homepage_body" | grep -oF 'scrollbar-gutter:stable' | wc -l)"
    if [ "$site_critical" -ge 2 ]; then
        log_pass "The inlined critical CSS reserves the gutter in both palette rules"
    else
        log_fail "The inlined critical CSS carries 'scrollbar-gutter: stable' in $site_critical of 2 palette rules — the gutter (and the 15px reflow) would arrive only when global.css does"
    fi
    # 6. the motion a navigation keeps is the *arrival* of the real content, not
    #    a snapshot pair: `main` settles in on the incoming page (one painted
    #    layer over the page's own canvas). Two halves, both asserted on the
    #    emitted bytes because neither is visible at rest: the animation (and
    #    its keyframes — an `animation` naming a definition the build dropped is
    #    not an error anywhere, it just resolves to nothing) and the
    #    reduced-motion opt-out.
    if printf '%s' "$site_css" | tr '}' '\n' | grep -F '.is-client-nav main' \
        | grep -Eq 'animation(-name)?:[^;}]*nav-arrive'; then
        log_pass "A client-side navigation animates the real content, not the snapshots"
    else
        log_fail "$site_css_path has no '.is-client-nav main { animation: … nav-arrive }' — the navigation is then a bare cut with no motion at all"
    fi
    if printf '%s' "$site_css" | grep -qF '@keyframes nav-arrive'; then
        log_pass "The nav-arrive keyframes are emitted, so the arrival has a definition"
    else
        log_fail "$site_css_path emits no '@keyframes nav-arrive' — the animation resolves to nothing and the navigation is a bare cut while the declaration check above stays green"
    fi
    if printf '%s' "$site_css" | grep -qF '.is-client-nav main{animation:none'; then
        log_pass "A reduced-motion visitor gets the swap without the arrival"
    else
        log_fail "$site_css_path does not switch '.is-client-nav main' off under 'prefers-reduced-motion: reduce' — the arrival ignores the visitor's motion preference"
    fi
    # ...and the hero's *load* animation must not replay inside the swap: Astro
    #    re-creates the markup, so without this rule the fade-up starts from
    #    opacity 0 on the incoming page and the arrival above animates a page
    #    whose hero is missing, which reads as content flickering in.
    #    `is-client-nav` is set by ui.ts in `astro:before-swap`.
    if printf '%s' "$site_css" | tr '}' '\n' | grep -F '.is-client-nav .animate-fade-up' \
        | grep -Eq 'animation(-name)?:[^;}]*\b(none|0m?s)\b'; then
        log_pass "Entrance animations are switched off for client-side navigations"
    else
        log_fail "$site_css_path has no '.is-client-nav .animate-fade-up { animation: none }' — the hero replays from opacity 0 on every navigation home, on top of the arrival"
    fi
fi

# A miss must be a real 404 (the site's own error page, status preserved), not
# the index served with 200 — that is what handle_errors plus try_files is for.
# The body needle is a sentence from src/pages/404.astro, *not* the bare "404":
# Traefik's own "404 page not found" would satisfy that even when the site is
# down, which is exactly how this assertion passed while the service was
# undeployed.
check_http "$PERSONAL_SITE_URL/this-page-does-not-exist" "404"
check_http_body_contains "$PERSONAL_SITE_URL/this-page-does-not-exist" "This page took a different route"

# /_astro/* filenames are content-hashed, so Caddy serves them immortal. Pick a
# real one out of the homepage instead of guessing a hash.
asset_path="$(curl -s --connect-timeout 10 --max-time 15 "$PERSONAL_SITE_URL" 2>/dev/null \
    | grep -oE '/_astro/[A-Za-z0-9._-]+\.(js|css)' | head -1)"
if [ -z "$asset_path" ]; then
    log_fail "No /_astro/ asset referenced by the homepage — the built site did not deploy"
else
    asset_cc="$(curl -sI -k --connect-timeout 10 --max-time 15 "$PERSONAL_SITE_URL$asset_path" 2>/dev/null \
        | grep -i '^cache-control:' | tr -d '\r')"
    if echo "$asset_cc" | grep -qi 'immutable'; then
        log_pass "Hashed asset is served immutable: $asset_path ($asset_cc)"
    else
        log_fail "Hashed asset $asset_path Cache-Control is '${asset_cc:-none}' (expected immutable)"
    fi
fi

log_info ""
log_info "--- Contact API (through the edge: Traefik → Caddy → Express) ---"
# These probes exercise the whole chain, so they also prove the Caddyfile's
# /api/* reverse_proxy works. The answers are Express's JSON — Caddy on its own
# would answer plain text — which is how the proxy hop is visible from outside.
site_tmp="$(mktemp)"
cleanup_site_tmp() { rm -f -- "$site_tmp"; }
trap cleanup_site_tmp EXIT

post_contact() { # <content-type> <body>
    curl -s -o "$site_tmp" -w '%{http_code}' \
        -X POST -H "Content-Type: $1" --data-binary "$2" \
        --connect-timeout 10 --max-time 20 "$PERSONAL_SITE_URL/api/contact" 2>/dev/null
}

check_contact_post() { # <label> <expected status> <content-type> <body> <body needle>
    local label="$1" expected="$2" ctype="$3" body="$4" needle="$5" status
    status="$(post_contact "$ctype" "$body")"
    if [ "$status" = "429" ]; then
        log_skip "$label — 429: the contact limiter allows 5 per 10 min per IP; rerun after the window"
        return 0
    fi
    if [ "$status" != "$expected" ]; then
        log_fail "$label — HTTP ${status:-no response} (expected $expected)"
        $VERBOSE && echo "    Body: $(head -c 300 "$site_tmp" 2>/dev/null)"
        return 1
    fi
    if ! grep -q "$needle" "$site_tmp"; then
        log_fail "$label — body does not contain '$needle'"
        $VERBOSE && echo "    Body: $(head -c 300 "$site_tmp" 2>/dev/null)"
        return 1
    fi
    log_pass "$label — HTTP $status"
}

check_contact_post "Malformed JSON is rejected by Express" \
    "400" "application/json" '{"name":' "Malformed JSON body"
check_contact_post "Incomplete submission is rejected with field issues" \
    "400" "application/json" '{"name":"A"}' '"issues"'
check_contact_post "Valid submission is accepted (dry-run: logged, never sent)" \
    "200" "application/json" \
    '{"name":"Status Check","email":"status@example.com","subject":"Monitor","message":"This is the status suite verifying the contact endpoint end to end."}' \
    '"ok":true'
# The honeypot must answer 200 too, so a bot learns nothing, and must not reach SMTP.
check_contact_post "Honeypot hit is silently accepted" \
    "200" "application/json" \
    '{"name":"Status Check","email":"status@example.com","message":"This is the status suite verifying the honeypot handling.","company":"bot"}' \
    '"ok":true'

# A GET on the POST-only route shows Express's catch-all, i.e. the request did
# reach the contact container instead of dying in Caddy.
check_http "$PERSONAL_SITE_URL/api/contact" "404"
check_http_body_contains "$PERSONAL_SITE_URL/api/contact" '"error":"Not found"'

log_info ""
log_info "--- In-Container ---"
if [ "$SKIP_CONTAINER_CHECKS" = "1" ]; then
    log_skip "In-container probes — container checks disabled"
else
    web_health="$(docker_http_get personal-site-web http://127.0.0.1:8080/healthz)"
    if [ "$web_health" = "ok" ]; then
        log_pass "Caddy answers /healthz on :8080 with 'ok'"
    else
        log_fail "Caddy /healthz probe failed (got '${web_health:-no output}')"
    fi

    # node:24-alpine ships neither curl nor wget (so docker_http_get cannot be
    # used here, same as markets), but node's own fetch is enough.
    contact_health="$(docker_exec personal-site-contact node -e "
fetch('http://127.0.0.1:3000/healthz')
  .then(async (r) => {
    const body = await r.json();
    if (!r.ok || body.ok !== true || typeof body.uptime !== 'number') process.exit(1);
    console.log('ok uptime');
  })
  .catch(() => process.exit(1));
")"
    if [ "$contact_health" = "ok uptime" ]; then
        log_pass "Contact /healthz answers {ok:true, uptime} on :3000"
    else
        log_fail "Contact /healthz probe failed (got '${contact_health:-no output}')"
    fi

    check_process_in_container "personal-site-web" "caddy"
    check_process_in_container "personal-site-contact" "node"
fi

log_info ""
log_info "--- Sources (they are the build contexts, so they must be in the repo) ---"
check_file_exists "$REPO_ROOT/personal-site/Dockerfile"
check_file_exists "$REPO_ROOT/personal-site/Caddyfile"
check_file_exists "$REPO_ROOT/personal-site/astro.config.mjs"
check_file_exists "$REPO_ROOT/personal-site/src/pages/index.astro"
check_file_exists "$REPO_ROOT/personal-site/contact/Dockerfile"
check_file_exists "$REPO_ROOT/personal-site/contact/src/server.js"

check_tls_cert "$PERSONAL_SITE_DOMAIN" 443

# --- Alternate hostname (PERSONAL_SITE_ALT_DOMAIN) --------------------------
# Optional second name on *the same router*, so it must answer exactly like the
# primary (same middlewares) with its own certificate. The router and body
# probes pin SNI/Host to $HOST_IP (check_router, then --resolve), so they test
# the label on its own; check_tls_cert resolves the name in public DNS like the
# primary's does, i.e. it also proves the record is live. The canonical tag comes
# from SITE_URL either way, so the alternate hostname must declare the *same*
# origin as the primary does — not itself — which is what keeps it a second
# address for one site instead of two competing origins.
if [ -n "${PERSONAL_SITE_ALT_DOMAIN:-}" ]; then
    log_info ""
    log_info "--- Alternate hostname: ${PERSONAL_SITE_ALT_DOMAIN} ---"
    check_router "$PERSONAL_SITE_ALT_DOMAIN" "200"
    check_tls_cert "$PERSONAL_SITE_ALT_DOMAIN" 443
    check_http_body_contains "https://${PERSONAL_SITE_ALT_DOMAIN}" \
        "rel=\"canonical\" href=\"https://${SITE_CANONICAL_HOST}" \
        --resolve "${PERSONAL_SITE_ALT_DOMAIN}:443:${HOST_IP}"
    # Same-origin form: Caddy proxies /api/*, so the contact API answers on the
    # alternate name too, without a second Traefik route (a GET on the POST-only
    # route is Express's catch-all, i.e. proof the hop reached the container).
    check_http "https://${PERSONAL_SITE_ALT_DOMAIN}/api/contact" "404" \
        --resolve "${PERSONAL_SITE_ALT_DOMAIN}:443:${HOST_IP}"
else
    log_info "PERSONAL_SITE_ALT_DOMAIN unset — the router serves a single hostname"
fi

log_info ""
log_info "NOTE: this service is deliberately reachable from the WAN (no allowlist)."
log_info "Check it from mobile data: curl -sI ${PERSONAL_SITE_URL} | head -3"

print_summary
