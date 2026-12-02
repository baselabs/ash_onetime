DECLARE
  deleted_count bigint;
  swept_through timestamptz;
  previous_setting text := current_setting('ash_onetime.maintenance', true);
BEGIN
  IF batch_size IS NULL OR batch_size < 1 OR batch_size > 10000 THEN
    -- rule:cleanup-nonce-arguments
    RAISE EXCEPTION 'invalid cleanup batch size' USING ERRCODE = '22023';
  END IF;
<%= if maintenance do %>
  -- rule:maintenance-check-before-lock
  PERFORM @routines@.ash_onetime_maintenance_lock(false::boolean, 5000::integer);
  PERFORM @routines@.ash_onetime_maintenance_trust();
<% end %>
  PERFORM set_config('ash_onetime.maintenance', 'on', true);
  -- Move the bound up to this batch's eligibility cutoff before deleting,
  -- even when nothing is eligible. Admission refuses proofs at or before it.
  -- The bound key comes before the bound row and the claim rows.
  -- rule:nonce-cleanup-bound-lock
  PERFORM pg_catalog.pg_advisory_xact_lock(1095716418, @bound@::regclass::oid::integer);
  UPDATE @schema@.ash_onetime_nonce_cleanup_bound
  -- rule:nonce-cleanup-bound-advance
  SET cutoff = greatest(cutoff, transaction_timestamp())
  RETURNING cutoff INTO STRICT swept_through;
  WITH candidates AS (
    SELECT logical_partition, operation_hash, id FROM @schema@.ash_onetime_nonce_claims
    WHERE @routines@.ash_onetime_cleanup_eligible(retain_until::timestamptz)
    ORDER BY retain_until, logical_partition, operation_hash, id
    -- rule:nonce-candidate-lock
    FOR UPDATE SKIP LOCKED LIMIT batch_size
  ), deleted AS (
    DELETE FROM @schema@.ash_onetime_nonce_claims claims USING candidates
    WHERE claims.logical_partition=candidates.logical_partition
      AND claims.operation_hash=candidates.operation_hash AND claims.id=candidates.id
    RETURNING claims.id
  ) SELECT count(*) INTO deleted_count FROM deleted;
<%= if maintenance do %>
  INSERT INTO @schema@.ash_onetime_maintenance_runs(step,last_success_at,last_counts,last_refusals,updated_at)
  VALUES ('cleanup',clock_timestamp(),jsonb_build_object('nonce',deleted_count),'{}',clock_timestamp())
  ON CONFLICT(step) DO UPDATE SET last_success_at=EXCLUDED.last_success_at,
    last_counts=ash_onetime_maintenance_runs.last_counts || EXCLUDED.last_counts,
    last_refusals=EXCLUDED.last_refusals,updated_at=EXCLUDED.updated_at;
<% end %>
  PERFORM set_config('ash_onetime.maintenance', coalesce(previous_setting,''), true);
  RETURN deleted_count;
END
