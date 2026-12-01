# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.SchemaConstraintsTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    alias AshOnetime.Test.SchemaFixture
    @moduletag hash_partitions: partitioning
    @moduletag install_in_test: true

    for {rule, label, table, prelude, statement, sqlstate} <- [
          {"idempotency-claims-check-logical-partition",
           "ash_onetime_idempotency_claims rejects invalid logical-partition",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"idempotency-claims-check-operation-hash",
           "ash_onetime_idempotency_claims rejects invalid operation-hash",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global','x'::bytea,sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"idempotency-claims-check-scope-hash",
           "ash_onetime_idempotency_claims rejects invalid scope-hash",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),'x'::bytea,sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"idempotency-claims-check-key-hash",
           "ash_onetime_idempotency_claims rejects invalid key-hash",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),'x'::bytea,sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"idempotency-claims-check-fingerprint",
           "ash_onetime_idempotency_claims rejects invalid fingerprint",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),'x'::bytea,'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"idempotency-claims-check-state",
           "ash_onetime_idempotency_claims rejects invalid state",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'invalid',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"idempotency-claims-check-hold", "ash_onetime_idempotency_claims rejects invalid hold",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour','held')",
           "23514"},
          {"idempotency-claims-check-retention",
           "ash_onetime_idempotency_claims rejects invalid retention",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp(),transaction_timestamp(),transaction_timestamp(),NULL)",
           "23514"},
          {"idempotency-claims-check-inserted-at",
           "ash_onetime_idempotency_claims rejects invalid inserted-at",
           "ash_onetime_idempotency_claims", [],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp()-interval '1 second',transaction_timestamp()+interval '1 hour',NULL)",
           "23514"},
          {"nonce-claims-check-logical-partition",
           "ash_onetime_nonce_claims rejects invalid logical-partition",
           "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'test')",
           "23514"},
          {"nonce-claims-check-operation-hash",
           "ash_onetime_nonce_claims rejects invalid operation-hash", "ash_onetime_nonce_claims",
           [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global','x'::bytea,sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'test')",
           "23514"},
          {"nonce-claims-check-scope-hash", "ash_onetime_nonce_claims rejects invalid scope-hash",
           "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),'x'::bytea,sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'test')",
           "23514"},
          {"nonce-claims-check-key-hash", "ash_onetime_nonce_claims rejects invalid key-hash",
           "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),'x'::bytea,transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'test')",
           "23514"},
          {"nonce-claims-check-verifier-id",
           "ash_onetime_nonce_claims rejects invalid verifier-id", "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'')",
           "23514"},
          {"nonce-claims-check-expiry", "ash_onetime_nonce_claims rejects invalid expiry",
           "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),transaction_timestamp()-interval '1 second','test')",
           "23514"},
          {"nonce-claims-check-issued-retention",
           "ash_onetime_nonce_claims rejects invalid issued-retention",
           "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '2 hours',NULL,'test')",
           "23514"},
          {"nonce-claims-check-admitted-retention",
           "ash_onetime_nonce_claims rejects invalid admitted-retention",
           "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()-interval '1 hour',transaction_timestamp(),transaction_timestamp()-interval '2 hours',NULL,'test')",
           "23514"},
          {"nonce-claims-check-inserted-at",
           "ash_onetime_nonce_claims rejects invalid inserted-at", "ash_onetime_nonce_claims", [],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp()-interval '1 second',transaction_timestamp(),NULL,'test')",
           "23514"},
          {"response-payloads-check-logical-partition",
           "ash_onetime_response_payloads rejects invalid logical-partition",
           "ash_onetime_response_payloads", [],
           "INSERT INTO @schema@.ash_onetime_response_payloads (logical_partition,partition_date,claim_id,encoded_response) VALUES ('',current_date,'00000000-0000-0000-0000-000000000001'::uuid,'one'::bytea)",
           "23514"},
          {"response-payloads-check-size", "ash_onetime_response_payloads rejects invalid size",
           "ash_onetime_response_payloads", [],
           "INSERT INTO @schema@.ash_onetime_response_payloads (logical_partition,partition_date,claim_id,encoded_response) VALUES ('global',current_date,'00000000-0000-0000-0000-000000000001'::uuid,repeat('x',16777217)::bytea)",
           "23514"},
          {"idempotency-claims-primary-key",
           "ash_onetime_idempotency_claims refuses a repeated claim id",
           "ash_onetime_idempotency_claims",
           [
             "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)"
           ],
           "INSERT INTO @schema@.ash_onetime_idempotency_claims (id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,state,admitted_at,retain_until,inserted_at,response_retain_until,hold_reference) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('other-key'::bytea),sha256('request'::bytea),'processing',transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp()+interval '1 hour',NULL)",
           "23505"},
          {"nonce-claims-primary-key", "ash_onetime_nonce_claims refuses a repeated claim id",
           "ash_onetime_nonce_claims",
           [
             "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'test')"
           ],
           "INSERT INTO @schema@.ash_onetime_nonce_claims (id,logical_partition,operation_hash,scope_hash,key_hash,admitted_at,retain_until,inserted_at,issued_at,expires_at,verifier_id) VALUES ('00000000-0000-0000-0000-000000000001'::uuid,'global',sha256('op'::bytea),sha256('scope'::bytea),sha256('other-key'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 hour',transaction_timestamp(),transaction_timestamp(),NULL,'test')",
           "23505"},
          {"payload-primary-key", "payloads refuse a repeated claim and partition",
           "ash_onetime_response_payloads",
           [
             "INSERT INTO @schema@.ash_onetime_response_payloads (logical_partition,partition_date,claim_id,encoded_response) VALUES ('global',current_date,'00000000-0000-0000-0000-000000000001'::uuid,'one'::bytea)"
           ],
           "INSERT INTO @schema@.ash_onetime_response_payloads (logical_partition,partition_date,claim_id,encoded_response) VALUES ('global',current_date,'00000000-0000-0000-0000-000000000001'::uuid,'two'::bytea)",
           "23505"},
          {"facts-check-tenant", "facts reject invalid tenant", "inventory_facts", [],
           "INSERT INTO @schema@.inventory_facts (seq,tenant,type,tags) VALUES (1,'','recorded',ARRAY['tag'])",
           "23514"},
          {"facts-check-type", "facts reject invalid type", "inventory_facts", [],
           "INSERT INTO @schema@.inventory_facts (seq,tenant,type,tags) VALUES (1,'global','',ARRAY['tag'])",
           "23514"},
          {"facts-check-tags", "facts reject invalid tags", "inventory_facts", [],
           "INSERT INTO @schema@.inventory_facts (seq,tenant,type,tags) VALUES (1,'global','recorded',ARRAY[]::text[])",
           "23514"},
          {"facts-primary-key", "facts refuse a repeated sequence", "inventory_facts",
           [
             "INSERT INTO @schema@.inventory_facts (seq,tenant,type,tags) VALUES (1,'global','recorded',ARRAY['tag'])"
           ],
           "INSERT INTO @schema@.inventory_facts (seq,tenant,type,tags) VALUES (1,'global','recorded',ARRAY['tag'])",
           "23505"},
          {"facts-append-only-refusal", "fact updates are refused", "inventory_facts",
           [
             "INSERT INTO @schema@.inventory_facts (seq,tenant,type,tags) VALUES (1,'global','recorded',ARRAY['tag'])"
           ], "UPDATE @schema@.inventory_facts SET type='changed' WHERE seq=1", "23514"},
          {"maintenance-runs-primary-key", "maintenance steps cannot be duplicated",
           "ash_onetime_maintenance_runs",
           ["INSERT INTO @schema@.ash_onetime_maintenance_runs(step) VALUES ('install')"],
           "INSERT INTO @schema@.ash_onetime_maintenance_runs(step) VALUES ('install')", "23505"},
          {"maintenance-runs-check-step", "maintenance refuses an unknown step",
           "ash_onetime_maintenance_runs", [],
           "INSERT INTO @schema@.ash_onetime_maintenance_runs(step) VALUES ('unknown')", "23514"}
        ] do
      @label label
      @table table
      @prelude prelude
      @statement statement
      @sqlstate sqlstate
      @tag [
        {String.to_atom("enforcement_" <> String.replace(rule, "-", "_") <> "_mutation"), true}
      ]
      test "#{partitioning || "plain"}: #{@label}", c do
        assert :ok = SchemaFixture.install!(c, @table)
        previous = Repo.put_dynamic_repo(c.owner_repo)

        try do
          Repo.transaction(fn ->
            SQL.query!(c.owner_repo, "SET LOCAL session_replication_role=replica", [])

            for statement <- @prelude do
              SQL.query!(c.owner_repo, String.replace(statement, "@schema@", q(c.schema)), [])
            end

            assert {:error, %Postgrex.Error{postgres: %{pg_code: @sqlstate}}} =
                     SQL.query(
                       c.owner_repo,
                       String.replace(@statement, "@schema@", q(c.schema)),
                       []
                     )

            Repo.rollback(:constraint_checked)
          end)
        after
          Repo.put_dynamic_repo(previous)
        end
      end
    end
  end
end
