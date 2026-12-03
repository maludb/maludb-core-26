\echo Use "ALTER EXTENSION maludb_core UPDATE TO '0.107.1'" to load this file. \quit

-- =====================================================================
-- maludb_core 0.107.1  --  security fixes from the 2026-12-02 code review
--
-- No table changes and no facade changes: tenant schemas do NOT need
-- enable_memory_schema re-run for this release.
--
--   1. malu$model_request / malu$model_response: the row policies were
--      still the 0.3.0 ones, `account_id IS NULL OR account_id = <mine>`.
--      Requests made for a tenant schema (extraction, the schema facades)
--      carry owner_schema and no account, so every role with table access
--      (maludb_llm_executor, _prompt_author, _auditor) read every tenant's
--      prompts and completions. A row that belongs to a tenant schema is
--      now visible only from that schema.
--   2. vector_search_by_tags applies the session principal's sensitivity
--      ceiling, as its sibling _memory_search_for_schema already did. It
--      returns chunk text.
--   3. semantic_search no longer answers `true` for the kinds it did not
--      check when a principal is bound: claims, facts, statements and
--      detail objects are tested against their own policies, and an
--      unknown kind is hidden.
--   4. jwt_verify runs with its owner's rights, so the roles it is granted
--      to (maludb_memory_executor) can use it: the key table's policy
--      shows them no rows. maludb_memory_auditor loses SELECT on
--      malu$jwt_signing_key -- it has BYPASSRLS and so read the HS256
--      secrets, enough to mint tokens -- and gets malu_jwt_signing_key_public
--      instead: every key, without the secret of a symmetric one.
--   5. enable_memory_schema refuses to drop objects a tenant built on the
--      facade views (it used to drop them with a NOTICE on every re-run).
--      SET maludb_core.enable_schema_drop_dependents = on restores the old
--      behaviour for one who means it.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. LLM request / response row policies.
--
-- owner_schema is NOT NULL DEFAULT current_schema(). The shared,
-- account-based flow runs with the extension schema first in the search
-- path, so its rows carry 'maludb_core' (or 'public'); those keep the
-- account rule alone. A row stamped with a tenant schema must also be read
-- from that schema.
-- ---------------------------------------------------------------------

DROP POLICY model_request_tenant ON maludb_core.malu$model_request;
CREATE POLICY model_request_tenant ON maludb_core.malu$model_request
    USING (
        (account_id IS NULL OR account_id = maludb_core.current_account_id())
        AND (owner_schema IN ('maludb_core', 'public') OR owner_schema = current_schema())
    )
    WITH CHECK (
        (account_id IS NULL OR account_id = maludb_core.current_account_id())
        AND (owner_schema IN ('maludb_core', 'public') OR owner_schema = current_schema())
    );

DROP POLICY model_response_via_request ON maludb_core.malu$model_response;
CREATE POLICY model_response_via_request ON maludb_core.malu$model_response
    USING (
        EXISTS (
            SELECT 1 FROM maludb_core.malu$model_request r
             WHERE r.request_id = malu$model_response.request_id
               AND (r.account_id IS NULL OR r.account_id = maludb_core.current_account_id())
               AND (r.owner_schema IN ('maludb_core', 'public') OR r.owner_schema = current_schema())
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1 FROM maludb_core.malu$model_request r
             WHERE r.request_id = malu$model_response.request_id
               AND (r.account_id IS NULL OR r.account_id = maludb_core.current_account_id())
               AND (r.owner_schema IN ('maludb_core', 'public') OR r.owner_schema = current_schema())
        )
    );

-- ---------------------------------------------------------------------
-- 2. vector_search_by_tags: the sensitivity ceiling.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION maludb_core.vector_search_by_tags(p_namespace text DEFAULT 'default'::text, p_subject text DEFAULT NULL::text, p_verb text DEFAULT NULL::text, p_query_embedding maludb_core.malu_vector DEFAULT NULL::maludb_core.malu_vector, p_limit integer DEFAULT 20, p_metric text DEFAULT NULL::text)
 RETURNS TABLE(chunk_id bigint, source_text text, distance double precision, similarity double precision, rank_no integer, compartment_id bigint, subject_name text, verb_name text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
AS $function$
#variable_conflict use_column
DECLARE
    v_schema      name := pg_catalog.current_schema();
    v_namespace   text := COALESCE(p_namespace, 'default');
    v_limit       integer := GREATEST(COALESCE(p_limit, 20), 0);
    v_search_path text := pg_catalog.current_setting('search_path');
    v_ceiling     integer;
BEGIN
    IF p_query_embedding IS NULL THEN
        RAISE EXCEPTION 'vector_search_by_tags: query embedding is required'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_subject IS NULL AND p_verb IS NULL THEN
        RAISE EXCEPTION 'vector_search_by_tags: subject or verb is required'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF v_limit = 0 THEN
        RETURN;
    END IF;

    PERFORM maludb_core._principal_assert_scope(v_schema, v_namespace, 'read', 'vector_search_by_tags');
    v_ceiling := maludb_core._principal_ceiling_for_schema(v_schema);

    PERFORM pg_catalog.set_config('search_path', 'pg_catalog, maludb_core, pg_temp', true);

    BEGIN
        RETURN QUERY
        WITH matching_compartments AS (
            SELECT c.compartment_id,
                   s.subject_name,
                   v.verb_name
              FROM maludb_core.malu$vector_compartment c
              JOIN maludb_core.malu$vector_subject s
                ON s.owner_schema = c.owner_schema
               AND s.namespace = c.namespace
               AND s.subject_id = c.subject_id
              JOIN maludb_core.malu$vector_verb v
                ON v.owner_schema = c.owner_schema
               AND v.namespace = c.namespace
               AND v.verb_id = c.verb_id
             WHERE c.owner_schema = v_schema
               AND c.namespace = v_namespace
               AND (p_subject IS NULL OR s.subject_name = p_subject)
               AND (p_verb IS NULL OR v.verb_name = p_verb)
        ),
        compartment_hits AS (
            SELECT h.chunk_id AS hit_chunk_id,
                   h.source_text AS hit_source_text,
                   h.distance AS hit_distance,
                   h.similarity AS hit_similarity,
                   mc.compartment_id AS hit_compartment_id,
                   mc.subject_name AS hit_subject_name,
                   mc.verb_name AS hit_verb_name
              FROM matching_compartments mc
              CROSS JOIN LATERAL maludb_core.exact_vector_search_sql(
                  mc.compartment_id,
                  p_query_embedding,
                  v_limit,
                  p_metric
              ) AS h
        ),
        ranked_hits AS (
            SELECT h.hit_chunk_id,
                   h.hit_source_text,
                   h.hit_distance,
                   h.hit_similarity,
                   ROW_NUMBER() OVER (
                       ORDER BY h.hit_distance ASC,
                                h.hit_compartment_id ASC,
                                h.hit_chunk_id ASC
                   )::integer AS global_rank_no,
                   h.hit_compartment_id,
                   h.hit_subject_name,
                   h.hit_verb_name
              FROM compartment_hits h
              -- 0.107.1: the session principal's sensitivity ceiling, as in
              -- _memory_search_for_schema. A chunk is as sensitive as the
              -- source package of its document; a chunk with neither counts
              -- as readable (it has nothing to be classified by). Applied
              -- before ranking, so a hidden chunk does not use up a rank.
              LEFT JOIN maludb_core.malu$vector_chunk vc ON vc.chunk_id = h.hit_chunk_id
              LEFT JOIN maludb_core.malu$document d
                ON d.document_id = vc.document_id AND d.owner_schema = v_schema
              LEFT JOIN maludb_core.malu$source_package sp
                ON sp.source_package_id = d.source_package_id AND sp.owner_schema = v_schema
             WHERE v_ceiling IS NULL OR sp.source_package_id IS NULL
                OR maludb_core._sensitivity_rank(sp.sensitivity) <= v_ceiling
        )
        SELECT r.hit_chunk_id,
               r.hit_source_text,
               r.hit_distance,
               r.hit_similarity,
               r.global_rank_no,
               r.hit_compartment_id,
               r.hit_subject_name,
               r.hit_verb_name
          FROM ranked_hits r
         WHERE r.global_rank_no <= v_limit
         ORDER BY r.global_rank_no;

        PERFORM pg_catalog.set_config('search_path', v_search_path, true);
    EXCEPTION WHEN OTHERS THEN
        PERFORM pg_catalog.set_config('search_path', v_search_path, true);
        RAISE;
    END;
END;
$function$;

-- ---------------------------------------------------------------------
-- 3. semantic_search: every kind is checked for a bound principal.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION maludb_core.semantic_search(p_query_embedding bytea, p_object_kinds text[] DEFAULT NULL::text[], p_k integer DEFAULT 10, p_embedding_space text DEFAULT NULL::text, p_metric text DEFAULT 'cosine'::text)
 RETURNS TABLE(object_kind text, object_id bigint, source_field text, sub_key text, score double precision, label text)
 LANGUAGE plpgsql
 STABLE
AS $function$
DECLARE
    v_dim    integer;
    v_metric text := lower(COALESCE(p_metric, 'cosine'));
BEGIN
    IF p_query_embedding IS NULL THEN
        RAISE EXCEPTION 'semantic_search: query embedding is required' USING ERRCODE='invalid_parameter_value';
    END IF;
    IF v_metric NOT IN ('cosine','l2','inner_product') THEN
        RAISE EXCEPTION 'semantic_search: metric must be cosine/l2/inner_product' USING ERRCODE='invalid_parameter_value';
    END IF;
    v_dim := octet_length(p_query_embedding) / 4;

    RETURN QUERY
        SELECT oe.object_kind, oe.object_id, oe.source_field, oe.sub_key,
               -- raw-float bytea is binary-compatible with malu_vector (CAST
               -- ... WITHOUT FUNCTION); the distance primitives are
               -- malu_vector-typed, so cast both operands at compare time.
               CASE v_metric
                   WHEN 'cosine'        THEN 1.0 - maludb_core.cosine_distance(oe.embedding::maludb_core.malu_vector, p_query_embedding::maludb_core.malu_vector)
                   WHEN 'inner_product' THEN maludb_core.vector_dot_product(oe.embedding::maludb_core.malu_vector, p_query_embedding::maludb_core.malu_vector)
                   ELSE                      - maludb_core.vector_l2_squared(oe.embedding::maludb_core.malu_vector, p_query_embedding::maludb_core.malu_vector)
               END AS score,
               maludb_core._svpor_endpoint_label(oe.object_kind, oe.object_id) AS label
          FROM maludb_core.malu$object_embedding oe
         WHERE oe.owner_schema = current_schema()
           AND oe.embedding_dim = v_dim
           AND (p_embedding_space IS NULL OR oe.embedding_space = p_embedding_space)
           AND (p_object_kinds IS NULL OR cardinality(p_object_kinds)=0 OR oe.object_kind = ANY(p_object_kinds))
           AND (maludb_core.current_principal_ref() IS NULL
                OR CASE oe.object_kind
                       WHEN 'subject'        THEN maludb_core._event_subject_visible(oe.owner_schema, oe.object_id)
                       WHEN 'document'       THEN EXISTS (SELECT 1 FROM maludb_core.malu$document x WHERE x.document_id = oe.object_id)
                       WHEN 'episode_object' THEN EXISTS (SELECT 1 FROM maludb_core.malu$episode_object x WHERE x.episode_id = oe.object_id)
                       WHEN 'memory'         THEN EXISTS (SELECT 1 FROM maludb_core.malu$memory x WHERE x.memory_id = oe.object_id)
                       WHEN 'source_package' THEN EXISTS (SELECT 1 FROM maludb_core.malu$source_package x WHERE x.source_package_id = oe.object_id)
                       -- 0.107.1: the kinds 0.107.0 put under the principal policy.
                       -- The function runs as the caller, so each EXISTS reads the
                       -- base table under its policies.
                       WHEN 'claim'          THEN EXISTS (SELECT 1 FROM maludb_core.malu$claim x WHERE x.claim_id = oe.object_id)
                       WHEN 'fact'           THEN EXISTS (SELECT 1 FROM maludb_core.malu$fact x WHERE x.fact_id = oe.object_id)
                       WHEN 'svpor_statement' THEN EXISTS (SELECT 1 FROM maludb_core.malu$svpor_statement x WHERE x.statement_id = oe.object_id)
                       -- a detail object is as readable as the memory and the
                       -- episode it belongs to
                       WHEN 'memory_detail_object' THEN EXISTS (
                           SELECT 1 FROM maludb_core.malu$memory_detail_object x
                            WHERE x.mdo_id = oe.object_id
                              AND (x.memory_id IS NULL OR EXISTS (
                                     SELECT 1 FROM maludb_core.malu$memory m WHERE m.memory_id = x.memory_id))
                              AND (x.episode_id IS NULL OR EXISTS (
                                     SELECT 1 FROM maludb_core.malu$episode_object e WHERE e.episode_id = x.episode_id)))
                       -- verbs are the tenant's shared vocabulary
                       WHEN 'verb'           THEN true
                       -- a kind this function does not know is not shown to a
                       -- bound principal
                       ELSE false
                   END)
         ORDER BY score DESC
         LIMIT GREATEST(COALESCE(p_k, 10), 1);
END;
$function$;

-- ---------------------------------------------------------------------
-- 4. JWT signing keys.
-- ---------------------------------------------------------------------

ALTER FUNCTION maludb_core.jwt_verify(text)
    SECURITY DEFINER
    SET search_path = pg_catalog, maludb_core, pg_temp;

REVOKE SELECT ON maludb_core.malu$jwt_signing_key FROM maludb_memory_auditor;

-- Owner-rights view (the table's policy shows no rows to anyone else).
CREATE VIEW maludb_core.malu_jwt_signing_key_public AS
SELECT key_id, kid, kty, alg,
       CASE WHEN kty = 'oct' THEN NULL ELSE public_jwk END AS public_jwk,
       (kty = 'oct') AS secret_withheld,
       enabled, created_at, rotated_at, note
  FROM maludb_core.malu$jwt_signing_key;

COMMENT ON VIEW maludb_core.malu_jwt_signing_key_public IS
    'JWT signing keys without the secret of a symmetric (oct / HS256) key. For auditors.';

REVOKE ALL ON maludb_core.malu_jwt_signing_key_public FROM PUBLIC;
GRANT SELECT ON maludb_core.malu_jwt_signing_key_public
    TO maludb_memory_admin, maludb_memory_auditor;

-- ---------------------------------------------------------------------
-- 5. enable_memory_schema: do not drop what the tenant built.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION maludb_core.enable_memory_schema(p_schema name DEFAULT "current_schema"())
 RETURNS TABLE(schema_name name, enabled_version text, object_count integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
DECLARE
    v_enabled_version text := maludb_core.maludb_core_version();
    v_count integer := 0;
    v_view  name;
    v_views name[] := ARRAY['maludb_subject','maludb_memory','maludb_skill','maludb_document','maludb_svpor_attribute','maludb_episode','maludb_episode_with_attributes','maludb_subject_type',
                            -- 0.106.0 appends columns to these; an older builder cannot REPLACE the longer view
                            'maludb_source_package','maludb_chat_session','maludb_memory_pool','maludb_pool_presence',
                            -- 0.107.0 likewise
                            'maludb_claim','maludb_fact','maludb_svpor_statement']::name[];
    v_foreign text;
BEGIN
    IF p_schema IS NULL THEN
        p_schema := current_schema();
    END IF;

    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);

    -- 0.107.1: the facade views below are dropped and rebuilt (an older
    -- builder cannot REPLACE a view that a later one has widened). DROP ...
    -- CASCADE also takes everything built on them. Objects this function
    -- made come back in the rebuild; anything else -- a view, a materialized
    -- view or a function the tenant wrote on top of a facade view -- used to
    -- vanish with a NOTICE. Refuse instead, and name them, unless the caller
    -- has said the loss is intended.
    WITH RECURSIVE doomed AS (
        SELECT c.oid
          FROM pg_catalog.pg_class c
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          JOIN maludb_core.malu$enabled_schema_object o
            ON o.schema_name = n.nspname AND o.object_name = c.relname AND o.object_kind = 'view'
         WHERE n.nspname = p_schema
           AND c.relkind = 'v'
           AND c.relname = ANY (v_views)
        UNION
        SELECT r.ev_class
          FROM doomed x
          JOIN pg_catalog.pg_depend dp
            ON dp.refclassid = 'pg_catalog.pg_class'::regclass AND dp.refobjid = x.oid
           AND dp.classid = 'pg_catalog.pg_rewrite'::regclass
          JOIN pg_catalog.pg_rewrite r ON r.oid = dp.objid
         WHERE r.ev_class <> x.oid
    ),
    dependents AS (
        -- views and materialized views
        SELECT pg_catalog.format('%s %I.%I',
                   CASE c.relkind WHEN 'm' THEN 'materialized view' ELSE 'view' END,
                   n.nspname, c.relname) AS what
          FROM doomed x
          JOIN pg_catalog.pg_class c ON c.oid = x.oid
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
         WHERE NOT EXISTS (
                   SELECT 1 FROM maludb_core.malu$enabled_schema_object o
                    WHERE o.schema_name = n.nspname AND o.object_name = c.relname
                      AND o.object_kind = 'view' AND n.nspname = p_schema)
        UNION
        -- functions whose stored body or signature depends on one of them
        SELECT pg_catalog.format('function %s', dp.objid::pg_catalog.regprocedure)
          FROM doomed x
          JOIN pg_catalog.pg_class c ON c.oid = x.oid
          JOIN pg_catalog.pg_depend dp
            ON dp.classid = 'pg_catalog.pg_proc'::regclass
           AND ((dp.refclassid = 'pg_catalog.pg_class'::regclass AND dp.refobjid = x.oid)
             OR (dp.refclassid = 'pg_catalog.pg_type'::regclass  AND dp.refobjid = c.reltype))
          JOIN pg_catalog.pg_proc p ON p.oid = dp.objid
          JOIN pg_catalog.pg_namespace pn ON pn.oid = p.pronamespace
         WHERE NOT EXISTS (
                   SELECT 1 FROM maludb_core.malu$enabled_schema_object o
                    WHERE o.schema_name = pn.nspname AND o.object_name = p.proname
                      AND o.object_kind = 'function' AND pn.nspname = p_schema)
    )
    SELECT pg_catalog.string_agg(what, ', ' ORDER BY what) INTO v_foreign FROM dependents;

    IF v_foreign IS NOT NULL
       AND COALESCE(pg_catalog.current_setting('maludb_core.enable_schema_drop_dependents', true), '') NOT IN ('on', 'true', '1') THEN
        RAISE EXCEPTION 'enable_memory_schema(%): refreshing the facade views would drop objects built on them: %', p_schema, v_foreign
            USING ERRCODE = 'dependent_objects_still_exist',
                  HINT = 'Save their definitions, drop them, run enable_memory_schema again and recreate them; or SET maludb_core.enable_schema_drop_dependents = on to let them be dropped.';
    END IF;

    FOREACH v_view IN ARRAY v_views
    LOOP
        IF EXISTS (
            SELECT 1 FROM maludb_core.malu$enabled_schema_object o
             WHERE o.schema_name = p_schema
               AND o.object_name = v_view
               AND o.object_kind = 'view'
        ) THEN
            EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', p_schema, v_view);
        END IF;
    END LOOP;

    INSERT INTO maludb_core.malu$enabled_schema(schema_name, enabled_version, enabled_by)
    VALUES (p_schema, v_enabled_version, session_user)
    ON CONFLICT ON CONSTRAINT malu$enabled_schema_pkey DO UPDATE
       SET enabled_version   = EXCLUDED.enabled_version,
           last_refreshed_at = now();

    v_count := v_count + maludb_core._enable_memory_schema_subject_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_core_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_ingest_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_pool_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_ai_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_075_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_076_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_078_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_080_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0802_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0803_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0810_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0820_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0830_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0840_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0850_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0860_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0870_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0880_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0890_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0900_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0910_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0920_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0940_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0950_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0960_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0970_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0980_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_0990_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01000_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01010_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01020_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01030_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01040_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01060_facade(p_schema);
    v_count := v_count + maludb_core._enable_memory_schema_01070_facade(p_schema);
    PERFORM maludb_core._grant_memory_schema_reader_access(p_schema);

    schema_name := p_schema;
    enabled_version := v_enabled_version;
    object_count := v_count;
    RETURN NEXT;
END;
$function$;

REVOKE ALL ON FUNCTION maludb_core.enable_memory_schema(name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION maludb_core.enable_memory_schema(name)
    TO maludb_memory_admin, maludb_memory_executor, maludb_user, maludb_admin;

-- ---------------------------------------------------------------------
-- 6. Version.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION maludb_core.maludb_core_version() RETURNS text
    LANGUAGE SQL IMMUTABLE PARALLEL SAFE
    AS $body$ SELECT '0.107.1'::text $body$;
