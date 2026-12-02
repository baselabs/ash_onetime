<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0021: Permanent freeze of canonical format 1

This record defines the compatibility obligation for maintainers and hosts
that compute format 1 bytes, fingerprints, or token signatures.

## Decision

Freeze canonical format 1 permanently. Its value algebra, type tags, frame
layout, map key ordering, and size and depth bounds are part of the format.
The same supported value always encodes to the same bytes. Keep the published
vector file byte-for-byte and place additional vectors in a new file.

## Context and consequences

`AshOnetime.Fingerprint.compute/1` hashes the canonical bytes with SHA-256.
Token signing and verification use the same canonical body. Changing the
bytes under the existing format can change persisted key lookups or make an
existing signature unverifiable. The canonical format's stability is
independent of how long a token remains acceptable. [Token wire compatibility](0008-token-wire-format-compatibility.md)

`Canonical.encode/1` orders maps by complete encoded key bytes. The internal
`Canonical.Decoder.decode/1` enforces the bounds and rejects malformed
frames, duplicate keys, and noncanonical encodings. The vector tests pin
the file's SHA-256 and check accepted bytes, fingerprints, decoded values,
limits, and invalid encodings.

## What would change it

A different encoding, supported value set, or bound takes a new format
number and its own vectors. Before a writer uses it, the affected readers
need an explicit way to select the format and a transition for retained
fingerprints and signed data.

## Implementation

- `Canonical.format/0`, `bounds/0`, `encode/1`, and `Canonical.Decoder.decode/1`. [Encoder and decoder](../../lib/ash_onetime/canonical.ex)
- The hash and signature consumers. [Fingerprint](../../lib/ash_onetime/fingerprint.ex), [token](../../lib/ash_onetime/token.ex)
- The published fixture and its immutability and conformance checks. [Vectors](../../priv/vectors/canonical-1.json), [vector tests](../../test/ash_onetime/canonical_vectors_test.exs)
