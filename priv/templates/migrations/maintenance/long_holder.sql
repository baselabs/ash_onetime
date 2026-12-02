-- SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
--
-- SPDX-License-Identifier: MIT

DECLARE
  database_oid oid := (SELECT oid FROM pg_database WHERE datname=current_database());
  own_pid integer := pg_backend_pid();
  first_sample text[];
  sample text[];
BEGIN
  FOR sample_number IN 1..2 LOOP
    -- rule:long-holder-transaction
    SELECT array_agg(DISTINCT l.virtualtransaction) INTO sample
    FROM pg_locks l JOIN pg_partitioned_table p ON p.partrelid=parent_oid
    WHERE l.locktype='relation' AND l.database=database_oid AND l.granted
      AND l.relation IN (p.partrelid,p.partdefid)
      AND l.pid IS DISTINCT FROM own_pid;
    IF sample_number=1 THEN
      IF sample IS NULL THEN RETURN false; END IF;
      first_sample := sample;
      IF clock_timestamp() + observe_ms * interval '1 millisecond' >= deadline THEN RETURN true; END IF;
      PERFORM pg_sleep((observe_ms / 1000)::double precision);
    END IF;
  END LOOP;
  -- rule:long-holder-intersection
  RETURN coalesce(first_sample && sample,false);
-- rule:long-holder-cancel
EXCEPTION WHEN query_canceled OR OTHERS THEN
  RETURN true;
END
