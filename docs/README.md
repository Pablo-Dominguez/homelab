# Documentation

The documents that describe how this homelab works, where each one is the
authority:

| File | Status | Contents |
|------|--------|----------|
| [`../README.md`](../README.md) | deployment manual (predates the split compose layout — context, not ground truth) | from-scratch host setup, service catalogue, troubleshooting |
| [`../ARCHITECTURE.md`](../ARCHITECTURE.md) | current | networks, trust boundaries, traffic paths |
| [`INFRASTRUCTURE.md`](INFRASTRUCTURE.md) | current (derived from the 9 compose files) | layered topology at a glance, Docker-network zone map, router/middleware table, request-lifecycle and media/VPN data-flow diagrams |
| [`../SECURITY.md`](../SECURITY.md) | living | security posture, tracked findings (M/W/U items), scorecard |
| [`../AGENTS.md`](../AGENTS.md) | current | operational ground truth: compose layout, service wiring quirks, workflow |
| [`SECURITY_AUDIT.md`](archive/SECURITY_AUDIT.md) | point-in-time (2026-10-19) | service exposure, authentication, remediation plan |
| [`SECURITY_CVE_TRACKER.md`](SECURITY_CVE_TRACKER.md) | living | CVE register, scan history, remediation workflow |
| [`AUDIT_REPORT.md`](archive/AUDIT_REPORT.md) | historical (2026-10-19) | first-pass audit summary |
| [`VPN_PRIVACY_AUDIT.md`](archive/VPN_PRIVACY_AUDIT.md) | historical (2026-10-19) | ISP privacy / leak findings |

The two historical reports are kept for the reasoning behind decisions that are
still visible in the config (kill switch, DNS handling, IPv6). Do not treat
their open items as current: `SECURITY.md` tracks what is still open.

Everything in [`archive/`](archive/) predates the current repository layout
(root scripts moved to `scripts/`, the reports themselves moved here), so paths
quoted inside those reports describe where files lived then, not now.

Tooling that produces/consumes these documents lives in [`../audit/`](../audit/README.md)
(security checks) and [`../tests/status/`](../tests/status/) (post-deploy status).
