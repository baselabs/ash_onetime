BEGIN
  IF TG_OP = 'DELETE' THEN
    -- rule:nonce-bound-delete-refusal
    RAISE EXCEPTION 'nonce cleanup bound cannot be removed' USING ERRCODE = '23514';
  END IF;
  -- Package routines take the bound's key before its row. An update without the
  -- key would lock the row first and could deadlock with them or slip past an
  -- admission that holds the key shared.
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_locks l
    WHERE l.locktype = 'advisory' AND l.pid = pg_catalog.pg_backend_pid() AND l.granted
      AND l.classid = 1095716418::oid AND l.objid = TG_RELID AND l.objsubid = 2
      AND l.mode = 'ExclusiveLock') THEN
    -- rule:nonce-bound-key-required
    RAISE EXCEPTION 'nonce cleanup bound changes only under its exclusive advisory key' USING ERRCODE = '23514';
  END IF;
  IF NEW.cutoff < OLD.cutoff OR NEW.singleton IS DISTINCT FROM OLD.singleton THEN
    -- rule:nonce-bound-monotonic
    RAISE EXCEPTION 'nonce cleanup bound cannot move backwards' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END
