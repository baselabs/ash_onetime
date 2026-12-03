DECLARE
  deadline timestamptz;
  candidate record;
  parent_oid oid := @payload@::regclass;
  default_oid oid;
  child_name text;
  bounds text[];
  occupied boolean;
  remaining integer;
  observe_ms numeric := lock_budget_ms / 2.0;
  gate_clear boolean := false;
  guarded boolean := false;
  halt boolean := false;
  budget_wait boolean;
  probe_only boolean;
  dropped integer := 0;
  kept integer := 0;
  refusals jsonb := '{}';
  reason text;
  previous_rls text := current_setting('row_security');
  previous_setting text := current_setting('ash_onetime.maintenance',true);
  report jsonb;
BEGIN
  IF partition_limit IS NULL OR partition_limit < 1 OR partition_limit > 128
    OR lock_budget_ms IS NULL OR lock_budget_ms < 1 OR lock_budget_ms > 5000 THEN
    -- rule:prune-arguments
    RAISE EXCEPTION 'invalid prune bounds' USING ERRCODE='22023';
  END IF;
  -- Take the nonblocking pruner key before relation locks or observation.
  -- rule:rls-prune-single-pruner
  IF NOT pg_try_advisory_xact_lock(1095716946,parent_oid::integer) THEN
    RETURN jsonb_build_object('dropped',0,'kept',0,'refusals','{}'::jsonb,'blocked',false);
  END IF;
  -- rule:prune-probe-isolation
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'unsupported_isolation: maintenance requires READ COMMITTED' USING ERRCODE='25001';
  END IF;
  -- Report an ownership refusal before the catalog audit rejects the changed
  -- shape. The refusal only reads catalogs and leaves the runs ledger alone.
  IF EXISTS (
    SELECT 1 FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid
    JOIN pg_partitioned_table p ON p.partrelid=i.inhparent
    WHERE i.inhparent=parent_oid AND c.oid<>p.partdefid
      AND c.relkind='r' AND c.relispartition AND c.relowner<>@owner@
  ) THEN
    RETURN jsonb_build_object('dropped',0,'kept',1,
      'refusals',jsonb_build_object('not_owner',1),'blocked',true);
  END IF;
  PERFORM @routines@.ash_onetime_maintenance_trust();
  PERFORM set_config('ash_onetime.maintenance','on',true);

  FOR candidate IN
    SELECT c.oid,c.relname,n.nspname,pg_get_expr(c.relpartbound,c.oid) AS boundary
    FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE i.inhparent=parent_oid AND pg_get_expr(c.relpartbound,c.oid)<>'DEFAULT'
    ORDER BY pg_get_expr(c.relpartbound,c.oid),c.oid
  LOOP
    bounds := regexp_match(candidate.boundary, '^FOR VALUES FROM [(]''([0-9]{4}-[0-9]{2}-[0-9]{2})''[)] TO [(]''([0-9]{4}-[0-9]{2}-[0-9]{2})''[)]$');
    -- rule:payload-partition
    CONTINUE WHEN (transaction_timestamp() AT TIME ZONE 'UTC')::date <= bounds[2]::date;
    EXIT WHEN dropped+kept >= partition_limit OR (gate_clear AND clock_timestamp() >= deadline);
    child_name := format('%I.%I',candidate.nspname,candidate.relname);

    FOR phase IN 1..2 LOOP
      -- rule:prune-child-probe
      probe_only := phase=1;
      IF NOT probe_only THEN
        IF NOT gate_clear THEN
          -- The pass budget starts at the gate. The trust pass, the plan and the
          -- NOWAIT probes above queue no parent lock request, so their time never
          -- spends it.
          -- rule:prune-lock-budget-start
          deadline := clock_timestamp() + lock_budget_ms * interval '1 millisecond';
          -- rule:prune-long-holder
          IF @routines@.ash_onetime_maintenance_long_holder(parent_oid,observe_ms,deadline) THEN
            reason := 'lock_unavailable';
            halt := true;
            EXIT;
          END IF;
          gate_clear := true;
          deadline := least(deadline,clock_timestamp() + (lock_budget_ms-observe_ms) * interval '1 millisecond');
        END IF;
        remaining := ceil(extract(epoch FROM (deadline-clock_timestamp()))*1000)::integer;
        IF remaining<=0 THEN
          reason := 'lock_unavailable';
          halt := true;
          EXIT;
        END IF;
      END IF;

      reason := NULL;
      -- The root locks and the parent lock wait within the pass budget. A wait
      -- that ends without the parent lock spends that budget and ends the pass.
      budget_wait := NOT probe_only;
      BEGIN
        IF NOT probe_only THEN
          IF NOT guarded THEN
            PERFORM @routines@.ash_onetime_maintenance_lock(false::boolean,remaining);
          END IF;
          -- rule:rls-prune-pass-budget
          remaining := floor(extract(epoch FROM (deadline-clock_timestamp()))*1000)::integer;
          IF remaining>0 THEN
            -- rule:rls-prune-lock-timeout
            PERFORM set_config('lock_timeout',remaining::text,true);
            -- rule:rls-prune-parent-lock
            LOCK TABLE ONLY @schema@.ash_onetime_response_payloads IN ACCESS EXCLUSIVE MODE;
            budget_wait := false;
          ELSE
            reason := 'lock_unavailable';
          END IF;
        END IF;

        -- Check the same physical heap, bounds and owner before and after
        -- locking its name. The probe can keep a child on its own authority.
        FOR check_number IN 1..2 LOOP
          EXIT WHEN reason IS NOT NULL;
          SELECT CASE
            WHEN c.relowner<>@owner@ THEN 'not_owner'
            WHEN c.relkind<>'r' OR NOT c.relispartition OR
                 NOT EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhrelid=c.oid AND i.inhparent=parent_oid) OR
                 pg_get_expr(c.relpartbound,c.oid) IS DISTINCT FROM candidate.boundary THEN 'not_plain_child'
          END INTO reason
          FROM pg_class c WHERE c.oid=candidate.oid AND c.oid=to_regclass(child_name);
          IF NOT FOUND THEN reason := 'missing'; END IF;

          IF check_number=1 AND reason IS NULL THEN
            -- rule:rls-prune-row-security
            PERFORM set_config('row_security','off',true);
            -- rule:prune-child-nowait
            EXECUTE format('LOCK TABLE ONLY %s IN ACCESS EXCLUSIVE MODE NOWAIT',child_name);
          END IF;
        END LOOP;

        IF reason IS NULL THEN
          IF NOT probe_only THEN
            SELECT partdefid INTO default_oid FROM pg_partitioned_table WHERE partrelid=parent_oid;
            IF default_oid<>0 THEN
              -- rule:prune-default-nowait
              EXECUTE format('LOCK TABLE ONLY %s IN ACCESS EXCLUSIVE MODE NOWAIT',default_oid::regclass);
            END IF;
            IF NOT guarded THEN
              PERFORM @routines@.ash_onetime_maintenance_trust();
            END IF;
          END IF;
          -- rule:rls-prune-unforce
          EXECUTE format('ALTER TABLE %s NO FORCE ROW LEVEL SECURITY',child_name);
          -- rule:rls-prune-force-gate
          IF (SELECT relforcerowsecurity FROM pg_class WHERE oid=candidate.oid) THEN
            reason := 'force_reapplied';
          ELSE
            -- rule:payload-partition-count
            EXECUTE format('SELECT EXISTS(SELECT 1 FROM ONLY %s)',child_name) INTO occupied;
            IF occupied THEN
              reason := 'occupied';
            ELSIF probe_only THEN
              -- rule:prune-empty-probe-rollback
              reason := 'probe_empty';
            END IF;
          END IF;
        END IF;
        -- rule:rls-partition-kept
        IF reason IS NOT NULL THEN RAISE EXCEPTION '%',reason USING ERRCODE='AOP01'; END IF;
        EXECUTE format('DROP TABLE %s',child_name);
        guarded := true;
        dropped := dropped+1;
      EXCEPTION
        WHEN SQLSTATE 'AOP01' THEN GET STACKED DIAGNOSTICS reason=MESSAGE_TEXT;
        WHEN lock_not_available THEN
          -- rule:prune-busy-probe-retry
          IF probe_only THEN reason := 'probe_busy'; ELSE reason := 'lock_unavailable'; END IF;
        WHEN undefined_table THEN reason := 'missing';
        -- rule:rls-error-to-kept
        WHEN OTHERS THEN reason := 'ddl_blocked';
      END;
      IF budget_wait AND reason='lock_unavailable' THEN halt := true; END IF;
      EXIT WHEN reason NOT IN ('probe_empty','probe_busy') OR reason IS NULL;
    END LOOP;

    IF reason IS NOT NULL THEN
      kept := kept+1;
      IF reason<>'occupied' THEN
        refusals := jsonb_set(refusals,ARRAY[reason],to_jsonb(coalesce((refusals->>reason)::integer,0)+1));
      END IF;
    END IF;
    PERFORM set_config('row_security',previous_rls,true);
    EXIT WHEN halt;
  END LOOP;
  IF NOT guarded THEN
    -- A pass that never reached the gate starts its budget at the ledger lock.
    deadline := coalesce(deadline,clock_timestamp() + lock_budget_ms * interval '1 millisecond');
    PERFORM set_config('lock_timeout',
      greatest(1,floor(extract(epoch FROM (deadline-clock_timestamp()))*1000)::integer)::text,true);
    LOCK TABLE ONLY @schema@.ash_onetime_maintenance_runs IN SHARE UPDATE EXCLUSIVE MODE;
    PERFORM @routines@.ash_onetime_maintenance_trust();
  END IF;
  report := jsonb_build_object('dropped',dropped,'kept',kept,'refusals',refusals,
    'blocked', EXISTS(SELECT 1 FROM jsonb_object_keys(refusals) k WHERE k<>'lock_unavailable'));
  INSERT INTO @schema@.ash_onetime_maintenance_runs(step,last_success_at,last_counts,last_refusals,updated_at)
  VALUES ('prune',clock_timestamp(),report,refusals,clock_timestamp())
  ON CONFLICT(step) DO UPDATE SET last_success_at=EXCLUDED.last_success_at,
    last_counts=EXCLUDED.last_counts,last_refusals=EXCLUDED.last_refusals,updated_at=EXCLUDED.updated_at;
  PERFORM set_config('ash_onetime.maintenance',coalesce(previous_setting,''),true);
  PERFORM set_config('row_security',previous_rls,true);
  RETURN report;
END
