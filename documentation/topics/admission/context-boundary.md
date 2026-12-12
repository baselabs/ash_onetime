<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Context boundaries

Use a context boundary when an action can append a fact only if the facts it read
are still current. This guide covers conditional appends across rows, such as a
refund based on the facts already recorded for its capture.

## Fact tables

An AshPostgres resource opts in by naming an append-only fact table with a validated,
non-reserved identifier. Each fact carries a monotonic
`seq` (from a per-table identity), a `type`, and a `tags` array (GIN-indexed); every
call is scoped by an explicit `:tenant`, and the fact table is append-only by trigger.

```elixir
use Ash.Resource,
  data_layer: AshPostgres.DataLayer,
  extensions: [AshOnetime.Resource]

postgres do
  table "refunds"
  repo MyApp.Repo
end

context_boundary do
  fact_table "refund_facts"
end
```

A fresh install creates the table with the migration generator:

```sh
mix ash_onetime.gen.migrations --repo MyApp.Repo --fact-tables refund_facts
```

The generator refuses a migration directory that already holds an AshOnetime install. For
an existing install, write the fact-table migration from
`Mix.Tasks.AshOnetime.Gen.Migrations.render_fact_tables/2` into the migrations directory
under a new timestamp, then apply it with `mix ecto.migrate`:

```elixir
source =
  Mix.Tasks.AshOnetime.Gen.Migrations.render_fact_tables(MyApp.Repo,
    fact_tables: ["refund_facts"]
  )

File.write!("priv/repo/migrations/20270101000000_add_refund_facts.exs", source)
```

## Conditional appends

`read/3` returns matching facts and the highest matching `seq` as the cutoff. Facts
are newest first. The cutoff covers all matches even when the page limit returns fewer facts.

```elixir
{:ok, %{facts: facts, cutoff: cutoff}} =
  AshOnetime.Boundary.read(Refund, {:tag, "capture:#{capture_id}"}, tenant: tenant)
```

A query is a boolean expression over tags and types:

```elixir
{:tag, "capture:42"}
{:all, [tag: "capture:42", type: "refund"]}
{:any, [tag: "order:7", tag: "order:8"]}
{:not, {:tag, "voided"}}                       # only inside an :all that also anchors
```

Every query must be **tag-anchored**: any fact it matches carries at least one tag the
query names. This lets the lock set cover all matching facts. Validation refuses a query
that a bare `:type` branch or a negation can satisfy without a named tag.

After deciding on the facts, `append_if/5` appends inside the caller's transaction:

```elixir
query = {:tag, "capture:#{capture_id}"}
new_facts = [%{type: "refund", tags: ["capture:#{capture_id}"]}]

MyApp.Repo.transaction(fn ->
  case AshOnetime.Boundary.append_if(Refund, query, cutoff, new_facts, tenant: tenant) do
    {:ok, appended} -> appended
    {:error, reason} -> MyApp.Repo.rollback(reason)
  end
end)
```

`append_if/5` runs in the caller's open PostgreSQL `READ COMMITTED` transaction.
It locks the query and fact tags in sorted order, checks the cutoff, and appends.
Pass `timeout: milliseconds` to set the timeout for each SQL statement.
On `{:error, {:context_changed, max_seq}}`, read the facts again and make a fresh decision.

## Create actions

`AshOnetime.Boundary.Change` places the same append on a create action. Query leaves
and tenant can be literals or `{:argument, name}` and `{:attribute, name}` references.
Cutoff and facts use references. Each reference reads its declared source. A missing
reference returns `:invalid_request`. Supply an authorized `:account_id` here. The change
uses the changeset's AshPostgres target and forwards its timeout to the SQL statements.

```elixir
create :refund do
  transaction? true
  accept [:account_id, :capture_id, :amount]
  argument :context_tag, :string, allow_nil?: false
  argument :context_cutoff, :integer, allow_nil?: false
  argument :context_facts, {:array, :map}, allow_nil?: false

  change {AshOnetime.Boundary.Change,
          query: {:all, [tag: {:argument, :context_tag}, type: "refund"]},
          cutoff: {:argument, :context_cutoff},
          facts: {:argument, :context_facts},
          tenant: {:attribute, :account_id}}
end
```

A changed context fails the action with a typed `:context_changed` error carrying the
seq that moved (`AshOnetime.Error.code/1`); admitted seqs are stamped into the record's
metadata under `:ash_onetime_boundary`. The change composes with `onetime` protection
on the same action. A stored replay skips the append.

## Locking and isolation

Writers of one context serialize on its tags; writers with no tag in common never block.

- **Commit order equals seq order.** A writer allocates its `seq` from the table
  identity while holding its tag locks, and advisory locks release only at commit. A
  competing writer for the same context therefore allocates a later `seq` strictly after
  the earlier writer commits. Facts with disjoint tags can interleave.
- **No phantom admission.** The check runs under the locks: any matching competitor is
  either already committed (visible, refuses the append) or still holding a shared tag
  lock (the check blocks until it commits, then sees its fact). A writer cannot slip
  between the check and the append.
- **Fail-closed tenancy.** Every call carries `:tenant`; rows, checks, and lock keys all
  include it. No tenant means no admission.

## Counter rows

Use a counter row locked `FOR UPDATE` for a hot numeric total, such as a stock level.
Use a context boundary when a decision depends on relevant facts across records. The two
can compose when an action needs both a numeric total and a record of its decision.
