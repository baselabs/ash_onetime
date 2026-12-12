defmodule <%= inspect(module) %> do
  @moduledoc false

  use Ecto.Migration

  @install_prefix <%= inspect(install_prefix) %>
  @claims "ash_onetime_idempotency_claims"
  @partition_tables [@claims, "ash_onetime_nonce_claims", "ash_onetime_response_payloads"]
  @restore "ash_onetime_logical_partitions_restore"

  def up do
    case partition_column_count() do
      0 -> add_logical_partitions()
      count when count == length(@partition_tables) -> :ok
      _partial -> refuse_partial_partitions()
    end
  end

  def down do
    %{rows: [[has_restore_table?]]} =
      repo().query!("SELECT pg_catalog.to_regclass($1) IS NOT NULL", [q(@restore)])

    if has_restore_table?, do: remove_logical_partitions()
  end

  defp partition_column_count do
    %{rows: [[count]]} = repo().query!("""
    SELECT count(*)
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = $1 AND c.relname = ANY($2::text[])
      AND c.relkind IN ('r', 'p')
      AND a.attname = 'logical_partition' AND NOT a.attisdropped
    """, [install_schema(), @partition_tables])

    count
  end

  defp refuse_partial_partitions do
    execute("DO " <> sql_literal("""
    BEGIN
      RAISE EXCEPTION 'logical_partition must exist on all or none of %',
        #{sql_literal(Enum.join(@partition_tables, ", "))} USING ERRCODE = '23514';
    END
    """))
  end

  defp add_logical_partitions do
    capture_previous_routines()

    Enum.each(@partition_tables, &add_partition_column/1)

    replace_collision_constraint(
      "ash_onetime_idempotency_claims",
      "ash_onetime_idempotency_claims_logical_collision_key"
    )

    replace_collision_constraint(
      "ash_onetime_nonce_claims",
      "ash_onetime_nonce_claims_logical_collision_key"
    )
  end

  defp remove_logical_partitions do
    lock_restore_journal()

    execute("DO " <> sql_literal("""
    BEGIN
      LOCK TABLE #{q("ash_onetime_idempotency_claims")}, #{q("ash_onetime_nonce_claims")},
        #{q("ash_onetime_response_payloads")} IN ACCESS EXCLUSIVE MODE;
      IF EXISTS (
        SELECT 1 FROM #{q("ash_onetime_idempotency_claims")}
        WHERE logical_partition <> 'global'
      ) OR EXISTS (
        SELECT 1 FROM #{q("ash_onetime_nonce_claims")}
        WHERE logical_partition <> 'global'
      ) OR EXISTS (
        SELECT 1 FROM #{q("ash_onetime_response_payloads")}
        WHERE logical_partition <> 'global'
      ) THEN
        -- rule:logical-downgrade-refusal
        RAISE EXCEPTION 'cannot remove logical partitions while non-global claims exist'
          USING ERRCODE = '23514';
      END IF;
    END
    """))

    restore_global_collision(
      "ash_onetime_idempotency_claims",
      "ash_onetime_idempotency_claims_logical_collision_key",
      "ash_onetime_idempotency_claims_collision_key"
    )

    restore_global_collision(
      "ash_onetime_nonce_claims",
      "ash_onetime_nonce_claims_logical_collision_key",
      "ash_onetime_nonce_claims_collision_key"
    )

    for table <- ~w(ash_onetime_response_payloads ash_onetime_nonce_claims ash_onetime_idempotency_claims) do
      restore_primary_key(table)
      execute("ALTER TABLE #{q(table)} DROP COLUMN logical_partition")
    end

    restore_previous_routines()
  end

  # Operation hold and external state replace these routines with definitions
  # that use the logical key. A full 1.0 rollback restores the original bodies.
  defp capture_previous_routines do
    execute("DO " <> sql_literal("""
    DECLARE
      grantee oid;
      identifier_quoting text := pg_catalog.current_setting('quote_all_identifiers');
      string_quoting text := pg_catalog.current_setting('standard_conforming_strings');
      caller_path text := pg_catalog.current_setting('search_path');
    BEGIN
      PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
      PERFORM pg_catalog.set_config('quote_all_identifiers', 'off', true);
      PERFORM pg_catalog.set_config('standard_conforming_strings', 'on', true);
      CREATE TABLE #{q(@restore)} AS
        SELECT pg_catalog.pg_get_functiondef(p.oid) AS definition
        FROM pg_catalog.pg_proc p
        JOIN pg_catalog.pg_class c ON c.relnamespace=p.pronamespace
        WHERE c.oid=#{sql_literal(q(@claims))}::regclass AND (
          (p.proname IN ('ash_onetime_guard_idempotency_delete','ash_onetime_guard_nonce_delete')
            AND p.pronargs=0 AND p.prorettype='pg_catalog.trigger'::regtype)
          OR (p.proname='ash_onetime_cleanup_idempotency' AND p.proargtypes='23'::oidvector
            AND p.prorettype='pg_catalog.int8'::regtype)
        );

      FOR grantee IN SELECT DISTINCT a.grantee FROM pg_catalog.pg_class c,
        LATERAL pg_catalog.aclexplode(coalesce(c.relacl,pg_catalog.acldefault('r',c.relowner))) a
        WHERE c.oid=#{sql_literal(q(@restore))}::regclass AND a.grantee<>c.relowner
      LOOP
        EXECUTE format('REVOKE ALL PRIVILEGES ON TABLE %s FROM %s CASCADE',
          #{sql_literal(q(@restore))},
          CASE WHEN grantee=0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END);
      END LOOP;
      PERFORM pg_catalog.set_config('quote_all_identifiers', identifier_quoting, true);
      PERFORM pg_catalog.set_config('standard_conforming_strings', string_quoting, true);
      PERFORM pg_catalog.set_config('search_path', caller_path, true);
    END
    """))
  end

  defp lock_restore_journal do
    execute("DO " <> sql_literal("""
    DECLARE
      journal oid := pg_catalog.to_regclass(#{sql_literal(q(@restore))});
      journal_owner oid;
      routine record;
      header text;
      body_source text;
      body_start text[];
      body_parts text[];
      identifier_quoting text := pg_catalog.current_setting('quote_all_identifiers');
      caller_path text := pg_catalog.current_setting('search_path');
    BEGIN
      PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
      PERFORM pg_catalog.set_config('quote_all_identifiers', 'off', true);

      -- Qualify the relation in the catalog before locking or reading it.
      SELECT c.relowner INTO journal_owner FROM pg_catalog.pg_class c
      WHERE c.oid = journal AND c.relkind = 'r' AND (
        pg_catalog.pg_get_userbyid(c.relowner) = current_user OR
        c.relowner = (SELECT relowner FROM pg_catalog.pg_class
          WHERE oid = #{sql_literal(q(@claims))}::pg_catalog.regclass)
      );
      IF NOT FOUND THEN RAISE check_violation; END IF;

      LOCK TABLE ONLY #{q(@restore)} IN ACCESS EXCLUSIVE MODE;
      IF journal IS DISTINCT FROM pg_catalog.to_regclass(#{sql_literal(q(@restore))})::oid OR NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
        WHERE c.oid = journal AND c.relkind = 'r' AND c.relowner = journal_owner
          AND NOT c.relrowsecurity
          AND a.attname = 'definition' AND NOT a.attisdropped
          AND a.atttypid = 'pg_catalog.text'::pg_catalog.regtype AND a.attgenerated = ''
          AND NOT EXISTS (
            SELECT 1 FROM pg_catalog.aclexplode(c.relacl) acl WHERE acl.grantee <> journal_owner
          ) AND NOT EXISTS (
            SELECT 1 FROM pg_catalog.aclexplode(a.attacl) acl WHERE acl.grantee <> journal_owner
          )
      ) THEN RAISE check_violation; END IF;

      IF (SELECT count(*) FROM ONLY #{q(@restore)}) <> 3 THEN RAISE check_violation; END IF;

      FOR routine IN SELECT * FROM (VALUES
        ('ash_onetime_guard_idempotency_delete', '', 'trigger'),
        ('ash_onetime_guard_nonce_delete', '', 'trigger'),
        ('ash_onetime_cleanup_idempotency', 'batch_size integer', 'bigint')
      ) AS expected(name, arguments, result)
      LOOP
        header := pg_catalog.format('CREATE OR REPLACE FUNCTION %I.%I(%s)%s RETURNS %s%s LANGUAGE plpgsql',
          #{sql_literal(install_schema())}, routine.name, routine.arguments, chr(10), routine.result, chr(10));

        SELECT pg_catalog.substr(definition, pg_catalog.length(header) + 1) INTO body_source
        FROM ONLY #{q(@restore)} WHERE pg_catalog.starts_with(definition COLLATE pg_catalog."C", header);
        IF NOT FOUND THEN RAISE check_violation; END IF;

        -- After the signature, allow the deparser's option tokens and quoted values up to AS.
        -- Separators and comment openers cannot occur in the unquoted options.
        body_start := pg_catalog.regexp_match(body_source COLLATE pg_catalog."C",
          $pattern$^((?:[[:alnum:][:space:]_.,+]|-(?!-)|"(?:[^"]|"")*"| '(?:[^']|'')*')*\\nAS )(\\$functionx*\\$)$pattern$);
        IF body_start IS NULL THEN RAISE check_violation; END IF;

        -- The first matching dollar tag ends the body. Only the deparser's final newline may follow.
        body_parts := pg_catalog.string_to_array(
          pg_catalog.substr(body_source, pg_catalog.length(body_start[1]) + 1) COLLATE pg_catalog."C",
          body_start[2]);
        IF pg_catalog.cardinality(body_parts) <> 3 OR body_parts[3] <> chr(10) THEN
          RAISE check_violation;
        END IF;
      END LOOP;

      PERFORM pg_catalog.set_config('quote_all_identifiers', identifier_quoting, true);
      PERFORM pg_catalog.set_config('search_path', caller_path, true);
    EXCEPTION
      WHEN check_violation OR undefined_table OR wrong_object_type OR insufficient_privilege THEN
        RAISE EXCEPTION 'logical-partition rollback journal is not trusted' USING ERRCODE = '23514';
    END
    """))
  end

  defp restore_previous_routines do
    execute("DO " <> sql_literal("""
    DECLARE
      previous record;
      string_quoting text := pg_catalog.current_setting('standard_conforming_strings');
    BEGIN
      PERFORM pg_catalog.set_config('standard_conforming_strings', 'on', true);
      FOR previous IN SELECT definition FROM ONLY #{q(@restore)} LOOP
        EXECUTE previous.definition;
      END LOOP;
      PERFORM pg_catalog.set_config('standard_conforming_strings', string_quoting, true);
      DROP TABLE #{q(@restore)};
    END
    """))
  end

  defp add_partition_column(table) do
    execute("""
    ALTER TABLE #{q(table)}
    ADD COLUMN logical_partition text NOT NULL DEFAULT 'global'
      -- rule:logical-column-check
      CHECK (octet_length(logical_partition) BETWEEN 1 AND 255)
    """)
  end

  defp replace_collision_constraint(table, new_name) do
    execute("DO " <> sql_literal("""
    DECLARE old_name text;
    BEGIN
      SELECT constraint_name INTO old_name
      FROM (
        SELECT c.conname AS constraint_name,
               array_agg(a.attname ORDER BY key_columns.ordinality) AS columns
        FROM pg_catalog.pg_constraint c
        CROSS JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS key_columns(attnum, ordinality)
        JOIN pg_catalog.pg_attribute a
          ON a.attrelid = c.conrelid AND a.attnum = key_columns.attnum
        WHERE c.conrelid = #{sql_literal(q(table))}::regclass AND c.contype = 'u'
        GROUP BY c.conname
      ) constraints
      WHERE columns = ARRAY['operation_hash','scope_hash','key_hash']::name[];

      IF old_name IS NULL THEN
        -- rule:logical-collision-required
        RAISE EXCEPTION 'legacy ash_onetime collision constraint is missing'
          USING ERRCODE = '23514';
      END IF;

      EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', #{sql_literal(q(table))}, old_name);
    END
    """))

    execute("""
    ALTER TABLE #{q(table)}
    ADD CONSTRAINT #{quote_identifier(new_name)}
      UNIQUE (logical_partition, operation_hash, scope_hash, key_hash)
    """)
  end

  defp restore_global_collision(table, current_name, restored_name) do
    execute("""
    ALTER TABLE #{q(table)} DROP CONSTRAINT #{quote_identifier(current_name)}
    """)

    execute("""
    ALTER TABLE #{q(table)}
    ADD CONSTRAINT #{quote_identifier(restored_name)}
      UNIQUE (operation_hash, scope_hash, key_hash)
    """)
  end

  # External state promotes the logical partition into the primary key. Restore
  # the legacy key before dropping its column when rolling all the way back.
  defp restore_primary_key(table) do
    execute("DO " <> sql_literal("""
    DECLARE
      key_name text;
      key_columns text;
      relation regclass := #{sql_literal(q(table))}::regclass;
    BEGIN
      SELECT c.conname, string_agg(format('%I', a.attname), ', ' ORDER BY k.ordinal)
        FILTER (WHERE a.attname <> 'logical_partition')
      INTO key_name, key_columns
      FROM pg_catalog.pg_constraint c
      CROSS JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS k(attnum, ordinal)
      JOIN pg_catalog.pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=k.attnum
      WHERE c.conrelid=relation AND c.contype='p'
      GROUP BY c.conname
      HAVING bool_or(a.attname='logical_partition');

      IF key_name IS NOT NULL THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I, ADD CONSTRAINT %I PRIMARY KEY (%s)',
          relation, key_name, key_name, key_columns);
      END IF;
    END
    """))
  end

  defp q(name), do: quote_identifier(install_schema()) <> "." <> quote_identifier(name)

  defp install_schema, do: @install_prefix || prefix() || claims_schema()

  defp claims_schema do
    %{rows: [[schema]]} = repo().query!("""
    SELECT n.nspname FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
    WHERE c.oid=$1::text::regclass
    """, [quote_identifier(@claims)])

    schema
  end

  defp sql_literal(value), do: "E'" <> (value |> String.replace("\\", "\\\\") |> String.replace("'", "''")) <> "'"

  defp quote_identifier(value), do: ~s("#{String.replace(value, "\"", "\"\"")}")
end
