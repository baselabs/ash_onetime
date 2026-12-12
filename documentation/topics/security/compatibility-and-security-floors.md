<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Compatibility and security floors

Use these requirements when adopting AshOnetime or updating your application's existing
dependency constraints. The Hex package declares the supported ranges.

## Runtime

- Elixir `~> 1.20` (1.20.0 or later in the 1.x series).
- Erlang/OTP 28 and 29.
- PostgreSQL 17 and 18. The maintenance migration uses PostgreSQL's `MAINTAIN` privilege.

## Dependency floors

| Dependency | Supported range | Floor | Reason |
| --- | --- | --- | --- |
| Ash | `>= 3.40.1 and < 4.0.0` | 3.40.1 | Authorization and policy enforcement ([EEF-CVE-2026-126333](https://cna.erlef.org/osv/EEF-CVE-2026-126333.html), [EEF-CVE-2026-135701](https://cna.erlef.org/osv/EEF-CVE-2026-135701.html), [EEF-CVE-2026-137159](https://cna.erlef.org/osv/EEF-CVE-2026-137159.html), [EEF-CVE-2026-140867](https://cna.erlef.org/osv/EEF-CVE-2026-140867.html), [EEF-CVE-2026-137446](https://cna.erlef.org/osv/EEF-CVE-2026-137446.html), [EEF-CVE-2026-141127](https://cna.erlef.org/osv/EEF-CVE-2026-141127.html), [EEF-CVE-2026-118894](https://cna.erlef.org/osv/EEF-CVE-2026-118894.html)), [keyword input validation](https://cna.erlef.org/osv/EEF-CVE-2026-120299.html), and [keyset cursor security](https://github.com/ash-project/ash/security/advisories/GHSA-m5v6-3qwf-6w9r). |
| AshPostgres | `~> 2.15 and >= 2.15.2` | 2.15.2 | Tenant isolation. See [EEF-CVE-2026-115627](https://cna.erlef.org/osv/EEF-CVE-2026-115627.html) and [EEF-CVE-2026-115635](https://cna.erlef.org/osv/EEF-CVE-2026-115635.html). |
| AshSql | `~> 0.9 and >= 0.9.1` | 0.9.1 | [Tenant-scoped aggregates](https://cna.erlef.org/osv/EEF-CVE-2026-128360.html) and query-cache security. Hex marks [0.8.4](https://hex.pm/packages/ash_sql/0.8.4) and [0.8.5](https://hex.pm/packages/ash_sql/0.8.5) retired. |
| DBConnection | `~> 2.10 and >= 2.10.3` | 2.10.3 | [Stream logging](https://cna.erlef.org/osv/EEF-CVE-2026-133555.html). |
| Postgrex | `~> 0.22 and >= 0.22.4` | 0.22.4 | [Stream comment escaping](https://cna.erlef.org/osv/EEF-CVE-2026-66838.html) and notification channel fixes. |
| Plug (optional) | `~> 1.20 and >= 1.20.4` | 1.20.4 | [Multipart length accounting](https://cna.erlef.org/osv/EEF-CVE-2026-120287.html). |
| Igniter (optional) | `~> 0.8 and >= 0.8.4` | 0.8.4 | Installer safety. See [Igniter 0.8.4](https://hex.pm/packages/igniter/0.8.4). |
| Mint (optional) | `~> 1.12` | 1.12.0 | TLS hostname verification ([EEF-CVE-2026-144982](https://cna.erlef.org/osv/EEF-CVE-2026-144982.html)) and HTTP/1 and HTTP/2 resource bounds ([EEF-CVE-2026-140329](https://cna.erlef.org/osv/EEF-CVE-2026-140329.html), [EEF-CVE-2026-134902](https://cna.erlef.org/osv/EEF-CVE-2026-134902.html), [EEF-CVE-2026-144881](https://cna.erlef.org/osv/EEF-CVE-2026-144881.html), [EEF-CVE-2026-143856](https://cna.erlef.org/osv/EEF-CVE-2026-143856.html), [EEF-CVE-2026-142018](https://cna.erlef.org/osv/EEF-CVE-2026-142018.html)), plus the earlier fixes in [EEF-CVE-2026-91043](https://cna.erlef.org/osv/EEF-CVE-2026-91043.html), [EEF-CVE-2026-92103](https://cna.erlef.org/osv/EEF-CVE-2026-92103.html), and [EEF-CVE-2026-94194](https://cna.erlef.org/osv/EEF-CVE-2026-94194.html). |

Plug and Igniter are application-owned integrations. The optional Mint constraint applies
to the installer's HTTP dependency graph. See
[ADR 0004](https://github.com/baselabs/ash_onetime/blob/f920b1a81bcf2d0a64f25ffdba03916b69269b0c/docs/adr/0004-security-driven-ash-floor.md)
for the dependency floor policy and [Upgrades](../operations/upgrading.md) for migration steps.
