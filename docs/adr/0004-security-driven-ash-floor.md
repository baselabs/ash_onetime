<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0004: Security-driven dependency floors

Published consumer requirements enforce patched minimums, independently of the development lock:

- Ash `>= 3.40.1 and < 4.0.0`;
- AshPostgres `~> 2.15 and >= 2.15.2`, AshSql `~> 0.9 and >= 0.9.1`;
- DBConnection `~> 2.10 and >= 2.10.3`, Postgrex `~> 0.22 and >= 0.22.4`;
- optional Plug `~> 1.20 and >= 1.20.4`, Igniter `~> 0.8 and >= 0.8.4`, Mint `~> 1.10 and >= 1.10.2`.

These floors cover authorization, runtime policy checks, atomic bulk filter authorization,
pagination cursor security, keyword input validation, tenant isolation, query-cache security,
stream logging, installer safety, and HTTP memory exhaustion and response smuggling.
A lock update alone does not protect consumers.
Security-driven floor raises ship as minors with explicit upgrade instructions; non-security
raises require demonstrated compatibility. Breaking library DSL/API changes require a major.

## November 24, 2026 amendment

The minimum Ash version rose from 3.37.2 to 3.38.0 to address
[GHSA-m5v6-3qwf-6w9r (CVE-2026-124283)](https://github.com/ash-project/ash/security/advisories/GHSA-m5v6-3qwf-6w9r),
which affects Ash `>= 3.31.3 and < 3.38.0`. The fix prevents code execution and SQL
injection through forged keyset pagination cursors. Both committed locks must resolve to
patched Ash releases.

## November 24, 2026 amendment — keyword input validation

The minimum Ash version rose from 3.38.0 to 3.38.1 to address
[EEF-CVE-2026-120299 (GHSA-rwmx-99mc-qr2x)](https://cna.erlef.org/osv/EEF-CVE-2026-120299.html),
which affects Ash `>= 3.24.0 and < 3.38.1`. The fix makes `Ash.Type.Keyword` validate each
field through its input cast when handling client input.

## November 24, 2026 amendment — DBConnection stream logging

Declare a DBConnection floor of `~> 2.10 and >= 2.10.3` for
[EEF-CVE-2026-133555 (GHSA-gmmq-fw75-wq46)](https://cna.erlef.org/osv/EEF-CVE-2026-133555.html),
which affects releases `>= 1.1.0 and < 2.10.3`. Postgrex and Ecto SQL already bring DBConnection
into the dependency graph. The explicit requirement protects every consumer's resolution, and
both committed locks must also resolve to patched releases.

## November 24, 2026 amendment — Plug and Postgrex

Raise the optional Plug floor to `~> 1.20 and >= 1.20.4` for the multipart length fix in
[EEF-CVE-2026-120287](https://cna.erlef.org/osv/EEF-CVE-2026-120287.html). Raise the Postgrex floor
to `~> 0.22 and >= 0.22.4` for the stream comment fix in
[EEF-CVE-2026-66838](https://cna.erlef.org/osv/EEF-CVE-2026-66838.html) and the earlier notification
channel fixes. The requirements test compares every declared Hex range, including optional
dependencies and the floating Ash range, with the live OSV advisories and Hex release history.

## December 3, 2026 amendment — runtime policy checks and atomic bulk filters

The minimum Ash version rose from 3.38.1 to 3.39.0 to address
[EEF-CVE-2026-126333 (GHSA-82c8-2w33-xggc)](https://cna.erlef.org/osv/EEF-CVE-2026-126333.html)
and [EEF-CVE-2026-135701 (GHSA-85xv-49qm-66hh)](https://cna.erlef.org/osv/EEF-CVE-2026-135701.html),
which affect Ash `>= 3.4.44 and < 3.39.0`, and
[EEF-CVE-2026-137159 (GHSA-hg4m-9gg5-r5hj)](https://cna.erlef.org/osv/EEF-CVE-2026-137159.html),
which affects Ash `>= 2.17.20 and < 3.39.0`. The fixes decide a runtime policy check by the value
its policy needs and give the check the whole record, and authorize the related records an atomic
bulk update or destroy filter references.

## December 12, 2026 amendment — Ash policy fixes and AshSql tenant-scoped aggregates

The minimum Ash version rose from 3.39.0 to 3.40.1 to address [EEF-CVE-2026-140867](https://cna.erlef.org/osv/EEF-CVE-2026-140867.html) (fixed in 3.39.1),
[EEF-CVE-2026-137446](https://cna.erlef.org/osv/EEF-CVE-2026-137446.html) (3.39.2), [EEF-CVE-2026-141127](https://cna.erlef.org/osv/EEF-CVE-2026-141127.html) (3.40.0) and [EEF-CVE-2026-118894](https://cna.erlef.org/osv/EEF-CVE-2026-118894.html) (3.40.1). The fixes apply read
policies to aggregates and to bulk updates that fall back from atomic to stream, run generic
action transaction hooks after authorization, and authorize relationships that `authorize? true`
calculations load.

The AshSql floor rose from 0.8.6 to 0.9.1 to address [EEF-CVE-2026-128360](https://cna.erlef.org/osv/EEF-CVE-2026-128360.html), which affects AshSql
`>= 0.1.0 and < 0.9.1`: an aggregate given a tenant through `Ash.Query.aggregate/5` was read
partly outside that tenant.
