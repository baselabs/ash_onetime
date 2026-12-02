DECLARE
  raised timestamptz;
BEGIN
  IF handover IS NULL OR NOT isfinite(handover) THEN
    -- rule:nonce-bound-handover-arguments
    RAISE EXCEPTION 'invalid nonce cleanup bound' USING ERRCODE = '22023';
  END IF;
<%= if maintenance do %>
  PERFORM @routines@.ash_onetime_maintenance_lock(false::boolean, 5000::integer);
  PERFORM @routines@.ash_onetime_maintenance_trust();
<% end %>
  -- Take the bound key before the bound row, the order nonce cleanup uses.
  -- rule:nonce-bound-handover-lock
  PERFORM pg_catalog.pg_advisory_xact_lock(1095716418, @bound@::regclass::oid::integer);
  UPDATE @schema@.ash_onetime_nonce_cleanup_bound
  -- rule:nonce-bound-handover-only
  SET cutoff = greatest(cutoff, handover)
  RETURNING cutoff INTO STRICT raised;
  RETURN raised;
END
