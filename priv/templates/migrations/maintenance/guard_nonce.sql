DECLARE
  owner_name name;
  previous_role text;
  recorded timestamptz;
BEGIN
  IF pg_catalog.current_setting('session_replication_role') = 'replica'
    -- rule:M-replica-admit-nonce
    AND pg_catalog.pg_has_role(current_user, (SELECT relowner FROM pg_catalog.pg_class WHERE oid=TG_RELID), 'SET') THEN
    -- A trusted apply may change or delete any claim. A deleted claim's proofs
    -- stay refused because the bound records its deadline first, under the
    -- bound's key, as the owner. An apply already running as the owner keeps
    -- its own identity.
    IF TG_OP = 'UPDATE' THEN
      RETURN NEW;
    END IF;
    owner_name := pg_catalog.pg_get_userbyid((SELECT relowner FROM pg_catalog.pg_class WHERE oid=TG_RELID));
    previous_role := pg_catalog.current_setting('role');
    IF current_user <> owner_name THEN
      PERFORM pg_catalog.set_config('role', owner_name, true);
    END IF;
    PERFORM pg_catalog.pg_advisory_xact_lock(1095716418, @bound@::regclass::oid::integer);
    UPDATE @schema@.ash_onetime_nonce_cleanup_bound
    -- rule:nonce-guard-replica-bound
    SET cutoff = greatest(cutoff, OLD.retain_until)
    RETURNING cutoff INTO STRICT recorded;
    IF previous_role IS DISTINCT FROM pg_catalog.current_setting('role') THEN
      PERFORM pg_catalog.set_config('role', previous_role, true);
    END IF;
    RETURN OLD;
  END IF;
  -- No package path updates a claim. Its stored deadline decides when this guard
  -- lets it go, so nothing else may shorten it or move it to another key.
  IF TG_OP = 'UPDATE' THEN
    -- rule:nonce-guard-immutable
    RAISE EXCEPTION 'nonce claims cannot be updated' USING ERRCODE = '23514';
  END IF;
  -- rule:nonce-guard-inline-eligibility
  IF NOT (transaction_timestamp() > OLD.retain_until) THEN
    RAISE EXCEPTION 'nonce claim is inside its retention horizon' USING ERRCODE = '23514';
  END IF;
  -- A deleted claim's proofs stay refused only while its deadline is at or
  -- before the cleanup bound, so deletion requires the bound to cover it.
  IF NOT EXISTS (SELECT 1 FROM @schema@.ash_onetime_nonce_cleanup_bound b WHERE b.cutoff >= OLD.retain_until) THEN
    -- rule:nonce-guard-swept-bound
    RAISE EXCEPTION 'nonce claim is above the nonce cleanup bound' USING ERRCODE = '23514';
  END IF;
  RETURN OLD;
END
