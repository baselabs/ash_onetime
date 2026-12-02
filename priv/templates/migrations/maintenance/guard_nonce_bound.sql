BEGIN
  IF TG_OP = 'DELETE' THEN
    -- rule:nonce-bound-delete-refusal
    RAISE EXCEPTION 'nonce cleanup bound cannot be removed' USING ERRCODE = '23514';
  END IF;
  -- Every update waits for admissions holding the shared key, so none of
  -- them can read the old bound after this transaction deletes a claim.
  -- rule:nonce-bound-update-lock
  PERFORM pg_catalog.pg_advisory_xact_lock(1095716418, TG_RELID::integer);
  IF NEW.cutoff < OLD.cutoff OR NEW.singleton IS DISTINCT FROM OLD.singleton THEN
    -- rule:nonce-bound-monotonic
    RAISE EXCEPTION 'nonce cleanup bound cannot move backwards' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END
