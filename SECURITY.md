<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Security policy

Use [GitHub private vulnerability reporting](https://github.com/baselabs/ash_onetime/security/advisories/new)
to contact the maintainers. Keep the report private until the maintainers confirm
disclosure is safe.

## Supported versions

The latest two published stable minor lines receive security fixes, including across a
major release. The latest line also receives general bug fixes. Upgrade older lines and
pre-1.0 releases to one of the supported lines.

The window may widen. Any narrowing is announced one minor ahead in release notes.
Support is fixed at advisory intake: both supported lines retain their patch obligations
even if the fix ships as a new security-driven minor.

## Fix and disclosure policy

- Security fixes ship as patches on the supported lines. A dependency-floor raise ships
  as a new minor on the latest line, with a floor-only patch backport on the previous
  supported line. Maintainers develop fixes in the advisory's private collaboration
  space and publish the advisory when the fixes are out.
- Dependency advisories that affect a supported minor's resolvable range receive the
  same intake, severity, and backport handling as direct defects. See the
  [compatibility page](documentation/topics/security/compatibility-and-security-floors.md)
  for the current floors.
- Advisories publish as GitHub Security Advisories (GHSA; CVE IDs via GitHub's CNA) and
  are linked from the CHANGELOG entry of the fixing release. Reporters are credited by
  name unless they decline.
- Maintainers acknowledge private reports within 7 days, send status updates
  at least weekly while a report is open, and publish cooperatively with the reporter.
  When a fix needs longer, maintainers publish mitigations and workarounds first.

Reports should include the affected commit or release, a minimal reproduction, impact,
and the affected surface. Examples include scope isolation, admission uncertainty,
replay and delivery, key custody, response persistence, external claim recovery,
and the maintenance privilege and readiness checks.

Security invariants include mandatory explicit scope, PostgreSQL-only admission authority,
fail-closed nonce uncertainty, digest- and contract-bound response replay, trusted-local-only
verification facts, strict post-horizon cleanup, and durable external recovery points.
The maintenance verdict governs claim readiness. PostgreSQL checks the privileges and
object shapes of the maintenance routines. See the
[security model](documentation/topics/security/security-model.md) for trust boundaries.

Do not include production keys, tokens, signatures, response payloads, tenant data, or database
credentials in a report. Use synthetic evidence and coordinate encrypted transfer if a secret
is essential to reproduction.
