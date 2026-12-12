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
    BEGIN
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
    END
    """))
  end

  defp restore_previous_routines do
    execute("DO " <> sql_literal("""
    DECLARE previous record;
    BEGIN
      LOCK TABLE #{q(@restore)} IN ACCESS EXCLUSIVE MODE;
      FOR previous IN SELECT definition FROM #{q(@restore)} LOOP
        EXECUTE previous.definition;
      END LOOP;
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
