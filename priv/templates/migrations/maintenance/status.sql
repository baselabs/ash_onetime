DECLARE
  previous_setting text := current_setting('ash_onetime.maintenance',true);
  checks jsonb;
  policy_error text;
  trust_error text;
  steps jsonb;
  installed timestamptz;
  cleanup_age bigint;
  idempotency_count bigint;
  idempotency_age bigint;
  nonce_count bigint;
  nonce_age bigint;
  cleanup_backlog jsonb;
  reap_age bigint;
  reap_eligible_age bigint;
  reap_after bigint := coalesce(nullif(current_setting('ash_onetime.reap_after',true),''),'86400')::bigint;
  external_backlog jsonb;
  held_count bigint;
  held_age bigint;
  nonce_bound timestamptz;
  default_count bigint;
  default_rows jsonb;
  default_oid oid;
  database_date date := (transaction_timestamp() AT TIME ZONE 'UTC')::date;
  current_month date := date_trunc('month',database_date::timestamp)::date;
  coverage_until date := current_month;
  part record;
  bounds text[];
  prune_refusals jsonb;
  manifest jsonb;
  definitions_ok boolean;
BEGIN
  IF (SELECT relowner FROM pg_class WHERE oid=@payload@::regclass)<>@owner@ THEN
    RETURN jsonb_build_object('checks',jsonb_build_object('policy',false,'acl',false,'trust',false,'definers',false),
      'trust_error','payload parent owner changed','cleanup_backlog',NULL,'default_rows',NULL);
  END IF;
  PERFORM @routines@.ash_onetime_maintenance_lock(false::boolean,5000::integer);
  policy_error := @routines@.ash_onetime_maintenance_policy_error();
  BEGIN
    PERFORM @routines@.ash_onetime_maintenance_trust();
  EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS trust_error=MESSAGE_TEXT;
  END;
  IF trust_error IS NOT NULL THEN
    RETURN jsonb_build_object('checks',jsonb_build_object('policy',policy_error IS NULL,'acl',false,'trust',false,'definers',false),
      'policy_error',policy_error,'trust_error',trust_error,'cleanup_backlog',NULL,'default_rows',NULL);
  END IF;
  SELECT installed_at,last_counts->'routines' INTO installed,manifest
  FROM @schema@.ash_onetime_maintenance_runs WHERE step='install';
  SELECT jsonb_object_agg(step,jsonb_build_object('last_success_at',last_success_at,
    'installed_at',installed,'last_counts',last_counts,'last_refusals',last_refusals,'updated_at',updated_at))
  INTO steps FROM @schema@.ash_onetime_maintenance_runs WHERE step<>'install';
  SELECT NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(manifest) m
    LEFT JOIN pg_namespace n ON n.nspname=m->>'schema'
    LEFT JOIN pg_proc p ON p.pronamespace=n.oid AND p.proname=m->>'name' AND p.proargtypes::text=m->>'arguments'
    WHERE p.oid IS NULL OR p.proowner<>(SELECT relowner FROM pg_class WHERE oid=@payload@::regclass) OR p.prosecdef IS DISTINCT FROM (m->>'definer')::boolean
      OR to_jsonb(p.proconfig) IS DISTINCT FROM m->'config'
      OR encode(sha256(convert_to(p.prosrc,'UTF8')),'hex') IS DISTINCT FROM m->>'digest'
      OR (to_jsonb(p)-ARRAY['oid','pronamespace','proowner','proacl','prosrc','prosupport','proargdefaults','prosqlbody','pronargdefaults']) IS DISTINCT FROM m->'identity'
      OR p.prosupport<>0
      OR jsonb_build_object('support',p.prosupport,'default_count',p.pronargdefaults,'defaults',@routines@.ash_onetime_maintenance_normalize(p.proargdefaults::text,0::oid),'sqlbody',@routines@.ash_onetime_maintenance_normalize(p.prosqlbody::text,0::oid)) IS DISTINCT FROM m->'executable'
  ) INTO definitions_ok;
  checks := jsonb_build_object('policy',policy_error IS NULL,'acl',@routines@.ash_onetime_maintenance_acl(),
    'trust',trust_error IS NULL,'definers',definitions_ok);
  SELECT coalesce(last_refusals,'{}') INTO prune_refusals FROM @schema@.ash_onetime_maintenance_runs WHERE step='prune';
  checks := checks || jsonb_build_object('prune',NOT EXISTS(SELECT 1 FROM jsonb_object_keys(coalesce(prune_refusals,'{}')) k WHERE k<>'lock_unavailable'));
  -- Read application rows only after establishing that no owner-executed
  -- expression can be supplied by a consumer, and that RLS is not blinding us.
  IF policy_error IS NULL AND trust_error IS NULL AND definitions_ok THEN
    PERFORM set_config('ash_onetime.maintenance','on',true);
    -- The ordered samples contain the oldest eligible row. Keep the strict
    -- cutoff used by cleanup_eligible so the retention indexes bound the scans.
    SELECT count(*), extract(epoch FROM (transaction_timestamp()-min(retain_until)))::bigint
      INTO idempotency_count,idempotency_age FROM (
      SELECT retain_until FROM @schema@.ash_onetime_idempotency_claims
      -- rule:status-retention-cutoff
      WHERE state='complete' AND hold_reference IS NULL AND retain_until<transaction_timestamp()
      ORDER BY retain_until LIMIT 10001
    ) eligible;
    SELECT count(*), extract(epoch FROM (transaction_timestamp()-min(retain_until)))::bigint
      INTO nonce_count,nonce_age FROM (
      SELECT retain_until FROM @schema@.ash_onetime_nonce_claims
      -- rule:status-nonce-retention-cutoff
      WHERE retain_until<transaction_timestamp()
      ORDER BY retain_until LIMIT 10001
    ) eligible;
    cleanup_age := greatest(idempotency_age,nonce_age);
    SELECT cutoff INTO nonce_bound FROM @schema@.ash_onetime_nonce_cleanup_bound;
    cleanup_backlog := jsonb_build_object(
      'idempotency',jsonb_build_object('count',least(idempotency_count,10000),
        -- rule:status-idempotency-cap
        'capped',idempotency_count>10000,'oldest_age_seconds',idempotency_age),
      'nonce',jsonb_build_object('count',least(nonce_count,10000),
        -- rule:status-nonce-cap
        'capped',nonce_count>10000,'oldest_age_seconds',nonce_age));
    SELECT extract(epoch FROM (transaction_timestamp()-min(inserted_at)))::bigint,
      extract(epoch FROM (transaction_timestamp()-min(greatest(
        retain_until,inserted_at+make_interval(secs=>reap_after::double precision)))))::bigint
    INTO reap_age,reap_eligible_age
    FROM @schema@.ash_onetime_idempotency_claims WHERE state='processing' AND effect_local
      AND inserted_at<transaction_timestamp()-make_interval(secs=>reap_after::double precision)
      AND retain_until<transaction_timestamp();
    SELECT count(*),extract(epoch FROM (transaction_timestamp()-min(admitted_at)))::bigint INTO held_count,held_age
    FROM @schema@.ash_onetime_idempotency_claims WHERE hold_reference IS NOT NULL;
    SELECT jsonb_build_object('unresolved',count(*) FILTER (WHERE state='unresolved'),
      'held',count(*) FILTER (WHERE state='held'),'absent_proven',count(*) FILTER (WHERE state='absent_proven'),
      'unknown',count(*) FILTER (WHERE state='unknown'),
      'oldest_age_seconds',jsonb_build_object(
        'unresolved',extract(epoch FROM (transaction_timestamp()-min(admitted_at) FILTER (WHERE state='unresolved')))::bigint,
        'held',extract(epoch FROM (transaction_timestamp()-min(admitted_at) FILTER (WHERE state='held')))::bigint,
        'absent_proven',extract(epoch FROM (transaction_timestamp()-min(admitted_at) FILTER (WHERE state='absent_proven')))::bigint,
        'unknown',extract(epoch FROM (transaction_timestamp()-min(admitted_at) FILTER (WHERE state='unknown')))::bigint))
    INTO external_backlog FROM (
      SELECT c.admitted_at,CASE WHEN c.effect_attempt=0 THEN 'unknown' ELSE coalesce(o.outcome,'unresolved') END AS state
      FROM @schema@.ash_onetime_idempotency_claims c
      LEFT JOIN @schema@.ash_onetime_effect_outcomes o ON o.claim_id=c.id AND o.attempt=c.effect_attempt
        AND (to_jsonb(o)->>'operation_hash' IS NULL OR (to_jsonb(o)->>'operation_hash')::bytea=c.operation_hash)
        AND (to_jsonb(o)->>'logical_partition' IS NULL OR to_jsonb(o)->>'logical_partition'=c.logical_partition)
      WHERE c.state='processing' AND NOT c.effect_local
    ) external;
    SELECT partdefid INTO default_oid FROM pg_partitioned_table WHERE partrelid=@payload@::regclass;
    default_count := 0;
    IF default_oid<>0 THEN
      EXECUTE format('SELECT count(*) FROM (SELECT 1 FROM %s LIMIT 10001) sample',
                     default_oid::regclass) INTO default_count;
    END IF;
    -- rule:status-default-cap
    default_rows := jsonb_build_object('count',least(default_count,10000),'capped',default_count>10000);
  END IF;
  FOR part IN SELECT pg_get_expr(c.relpartbound,c.oid) AS boundary
    FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid
    WHERE i.inhparent=@payload@::regclass AND c.oid<>coalesce(default_oid,0)
    ORDER BY pg_get_expr(c.relpartbound,c.oid)
  LOOP
    bounds := regexp_match(part.boundary,'^FOR VALUES FROM [(]''([0-9]{4}-[0-9]{2}-[0-9]{2})''[)] TO [(]''([0-9]{4}-[0-9]{2}-[0-9]{2})''[)]$');
    -- rule:status-contiguous-coverage
    IF bounds IS NOT NULL AND bounds[1]::date<=coverage_until AND bounds[2]::date>coverage_until THEN
      coverage_until := bounds[2]::date;
    END IF;
  END LOOP;
  PERFORM set_config('ash_onetime.maintenance',coalesce(previous_setting,''),true);
  RETURN jsonb_build_object('table_schema',@schema_name@,'routine_schema',@routine_schema_name@,'installed_at',installed,'steps',steps,'checks',checks,
    'policy_error',policy_error,'trust_error',trust_error,'oldest_cleanup_age_seconds',cleanup_age,
    'oldest_reapable_age_seconds',reap_age,'oldest_reap_eligible_age_seconds',reap_eligible_age,
    'database_date',database_date,'coverage_until',coverage_until,
    'partition_horizon_days',greatest(coverage_until-database_date,0),
    'default_has_rows',default_count>0,'default_rows',default_rows,'cleanup_backlog',cleanup_backlog,
    'permanent_prune_refusals',coalesce(prune_refusals,'{}')-'lock_unavailable',
    'external_backlog',external_backlog,'nonce_cleanup_bound',nonce_bound,
    'held_backlog',jsonb_build_object('held_count',held_count,'oldest_age_seconds',held_age));
END
