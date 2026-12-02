<%= case fragment do %>
<% :ddl -> %>
CREATE TABLE @schema@.ash_onetime_nonce_cleanup_bound (
  singleton boolean NOT NULL DEFAULT true
    -- rule:nonce-bound-singleton
    CHECK (singleton),
  cutoff timestamptz NOT NULL
  -- rule:nonce-bound-primary-key
  , PRIMARY KEY (singleton)
) USING heap
<% :create -> %>
      EXECUTE replace(<%= "#" <> "{maintenance_literal(" <> inspect(EEx.eval_file(__ENV__.file, fragment: :ddl)) <> ")}" %>,'@schema@',format('%I',install_schema));
      -- Nothing removed before installation can be replayed: the first cutoff is install time.
      -- rule:nonce-bound-install-cutoff
      EXECUTE format('INSERT INTO %I.ash_onetime_nonce_cleanup_bound(cutoff) VALUES (transaction_timestamp())',install_schema);
      -- Admission reads the bound as any runtime role; only the owner's routines write it.
      FOR grantee IN SELECT DISTINCT a.grantee FROM pg_class c,
        LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
        WHERE c.oid=format('%I.ash_onetime_nonce_cleanup_bound',install_schema)::regclass
          AND a.grantee<>c.relowner LOOP
        -- rule:nonce-bound-acl-revoke
        EXECUTE format('REVOKE ALL PRIVILEGES ON TABLE %I.ash_onetime_nonce_cleanup_bound FROM %s CASCADE',install_schema,
          CASE WHEN grantee=0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(grantee)) END);
      END LOOP;
      -- rule:nonce-bound-public-read
      EXECUTE format('GRANT SELECT ON TABLE %I.ash_onetime_nonce_cleanup_bound TO PUBLIC',install_schema);
<% :trigger -> %>
      EXECUTE format('CREATE TRIGGER ash_onetime_nonce_bound_guard BEFORE UPDATE OR DELETE ON %I.ash_onetime_nonce_cleanup_bound FOR EACH ROW EXECUTE FUNCTION %I.ash_onetime_guard_nonce_bound()',install_schema,routine_schema);
      -- rule:nonce-bound-always-guard
      EXECUTE format('ALTER TABLE %I.ash_onetime_nonce_cleanup_bound ENABLE ALWAYS TRIGGER ash_onetime_nonce_bound_guard',install_schema);
<% end %>
