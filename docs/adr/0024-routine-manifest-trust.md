<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0024: Routine manifest trust

This record explains how maintenance verifies the package routines that own
its privileged work before it acts on application rows.

## Decision

Install declared routines in an owner-controlled schema and capture the
definitions at installation. The manifest selects each routine by schema,
name, and input argument types. It records the owner, definer flag, routine
settings, catalog identity, SHA-256 of the stored source, and executable
metadata for support functions, argument defaults, and SQL bodies.

`ash_onetime_maintenance_trust()` compares the installed routines against
the manifest embedded in its body. The installer records a second manifest
including the trust function itself. `ash_onetime_maintenance_status()`
uses that copy to check definitions. Trust refuses unexpected support
functions before invoking the tree normalizer.

## Context and consequences

An owner-executed maintenance routine can act beyond the caller's ordinary
row visibility. Matching a routine name alone leaves its definition and
executable metadata unchecked. Exact signatures distinguish package routines
from unrelated overloads. A changed definition or metadata refuses trusted
maintenance, even when the routine name is unchanged.

The manifest is one part of the trust check. The same check also validates
relation shapes, dependencies, and effective privileges. On upgrade, the
installer validates existing relation shapes against a reference built from
package DDL on the same server. The design relies on trusted installation
owners and server administrators to control those definitions.

## What would change it

Change trusted routine definitions through the package migration that seals
their manifest. Any replacement trust mechanism must verify exact routine
identity and executable content before maintenance uses them, and preserve
the owner boundary checked by the existing grant and dependency rules.

## Implementation

- `install_maintenance/1` and the declared routine inventory. [Installer](../../priv/templates/migrations/maintenance_helpers.exs), [routine definitions](../../priv/templates/migrations/maintenance_routines.exs)
- `ash_onetime_maintenance_trust()` and `ash_onetime_maintenance_status()`. [Trust checks](../../priv/templates/migrations/maintenance/trust.sql), [status checks](../../priv/templates/migrations/maintenance/status.sql)
- Definition, executable-metadata, and attribute cases on the [dedicated test substrate](0022-test-substrate-guard.md). [Maintenance tests](../../test/ash_onetime/store/maintenance_test.exs), [routine attribute tests](../../test/ash_onetime/external_state/routine_attributes_test.exs), [maintenance security model](../../documentation/topics/security/security-model.md#maintenance-and-the-trusted-server)
