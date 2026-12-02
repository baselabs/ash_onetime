<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0011: External-effect callbacks retain the caller transaction

`execute/3` and `recover/3` run synchronously inside the caller's open PostgreSQL transaction.
The library imposes no wall-clock timeout on these callbacks. Moving them to another process
would break same-transaction adapter writes, including transactional outbox rows.

Adapters must bound their own peer calls. Ambiguous execute immediately invokes recover in
the same request and transaction, so budget for both waits and the checked-out connection.
Claim-lock and completion-statement bounds apply only to package statements (ADR 0010),
not to adapter SQL or peer calls.

Recovery by claim id uses the recovery Ash action as the caller transaction. The peer's
`recover/3`, the consumer's authorized local finalization, and the claim completion run
in that transaction. An independent outcome commit can record an attempt the caller
could not finalize. See [ADR 0015](0015-claim-recovery-and-delivery.md).
