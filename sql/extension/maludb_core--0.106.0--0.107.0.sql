\echo Use "ALTER EXTENSION maludb_core UPDATE TO '0.107.0'" to load this file. \quit

-- =====================================================================
-- maludb_core 0.107.0  --  principals and scopes reach claims, facts and
--                          SVPOR statements
--
-- 0.106.0 taught the engine who is asking and enforced it on source
-- packages, documents, memories, episodes, chat sessions and pools. Claims,
-- facts, SVPOR statements and their attributes kept their tenant-level
-- policies only, so a principal-bound session still read every claim and
-- every edge in its tenant (docs/principal-scoping.md admitted it). This
-- release closes that:
--
--   1. `principal_ref` + `scope` on malu$claim, malu$fact,
--      malu$svpor_statement and malu$svpor_attribute. NULL scope reads as
--      'default' -- every row written before this release -- exactly as
--      0.106.0 treats a memory; nothing is backfilled. The 0.106.0 stamp
--      trigger runs on all four.
--   2. The RESTRICTIVE policy `principal_scope` on all four. A claim and a
--      fact carry their own `sensitivity`. A statement has none: one with a
--      source package is as readable as that source; one without counts as
--      'internal'. An attribute counts as 'internal'.
--   3. `register_claim(..., p_scope)` / `register_fact(..., p_scope)`
--      (NULL = the session principal's home scope, through the trigger).
--      `maludb_memory_ingest_edge`, `maludb_memory_ingest_extraction` and
--      `maludb_graph_import` stamp the statements and attributes they create
--      with their namespace; a repeated assertion keeps the scope it has, as
--      a document keeps the namespace of its first edge. A document's tag
--      edges live in the document's scope, a reindex re-derives in the
--      document's scope, and `maludb_set_scope` moves a `claim`, a `fact` or
--      a `statement` (with its attributes).
--   4. `maludb_claim` / `maludb_fact` carry the principal predicate inside
--      the view, as `maludb_memory` does (the extension owns them);
--      `maludb_svpor_statement` / `maludb_svpor_attribute` are
--      security_invoker views and inherit the policy. All four expose
--      principal_ref and scope.
--   5. text_search, execute_retrieval and advanced_retrieve run as the
--      caller and so read the base tables under the policies -- verified by
--      the regress test, nothing to add. `maludb_note_search` filters on the
--      statement's scope besides the document's.
--
-- After upgrading, re-run `maludb_core.enable_memory_schema('<tenant>')`
-- for every tenant (194 -> 198 objects). The shared library is unchanged.
--
-- Regress: principal_scoping_claims.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Every claim, fact, statement and attribute says whose it is and which
--    scope it lives in. NULL scope reads as 'default'.
-- ---------------------------------------------------------------------

ALTER TABLE maludb_core.malu$claim           ADD COLUMN principal_ref text, ADD COLUMN scope text;
ALTER TABLE maludb_core.malu$fact            ADD COLUMN principal_ref text, ADD COLUMN scope text;
ALTER TABLE maludb_core.malu$svpor_statement ADD COLUMN principal_ref text, ADD COLUMN scope text;
ALTER TABLE maludb_core.malu$svpor_attribute ADD COLUMN principal_ref text, ADD COLUMN scope text;

CREATE INDEX malu$claim_scope_idx           ON maludb_core.malu$claim(owner_schema, scope)           WHERE scope IS NOT NULL;
CREATE INDEX malu$fact_scope_idx            ON maludb_core.malu$fact(owner_schema, scope)            WHERE scope IS NOT NULL;
CREATE INDEX malu$svpor_statement_scope_idx ON maludb_core.malu$svpor_statement(owner_schema, scope) WHERE scope IS NOT NULL;
CREATE INDEX malu$svpor_attribute_scope_idx ON maludb_core.malu$svpor_attribute(owner_schema, scope) WHERE scope IS NOT NULL;

-- Writes: the 0.106.0 stamp trigger -- a row is stamped with its author
-- whatever the caller claims, lands in the principal's home scope when it
-- names none, and a principal changes or deletes only what it may write.
CREATE TRIGGER malu$claim_principal_stamp BEFORE INSERT OR UPDATE OR DELETE
    ON maludb_core.malu$claim FOR EACH ROW EXECUTE FUNCTION maludb_core._principal_stamp_tg();
CREATE TRIGGER malu$fact_principal_stamp BEFORE INSERT OR UPDATE OR DELETE
    ON maludb_core.malu$fact FOR EACH ROW EXECUTE FUNCTION maludb_core._principal_stamp_tg();
CREATE TRIGGER malu$svpor_statement_principal_stamp BEFORE INSERT OR UPDATE OR DELETE
    ON maludb_core.malu$svpor_statement FOR EACH ROW EXECUTE FUNCTION maludb_core._principal_stamp_tg();
CREATE TRIGGER malu$svpor_attribute_principal_stamp BEFORE INSERT OR UPDATE OR DELETE
    ON maludb_core.malu$svpor_attribute FOR EACH ROW EXECUTE FUNCTION maludb_core._principal_stamp_tg();

-- Reads: the same RESTRICTIVE policy as 0.106.0, beside tenant_owner (which
-- is untouched). malu$fact_claim needs none of its own: its tenant_via_fact
-- policy looks the fact up under these policies.
CREATE POLICY principal_scope ON maludb_core.malu$claim AS RESTRICTIVE
    USING (maludb_core.current_principal_ref() IS NULL
           OR (COALESCE(scope, 'default') = ANY ((SELECT maludb_core.principal_scopes('read'))::text[])
               AND maludb_core._sensitivity_rank(sensitivity) <= (SELECT maludb_core.principal_sensitivity_ceiling())));
CREATE POLICY principal_scope ON maludb_core.malu$fact AS RESTRICTIVE
    USING (maludb_core.current_principal_ref() IS NULL
           OR (COALESCE(scope, 'default') = ANY ((SELECT maludb_core.principal_scopes('read'))::text[])
               AND maludb_core._sensitivity_rank(sensitivity) <= (SELECT maludb_core.principal_sensitivity_ceiling())));
-- A statement has no sensitivity of its own: with a source package it is as
-- readable as that source (the document rule); without one it is 'internal'.
CREATE POLICY principal_scope ON maludb_core.malu$svpor_statement AS RESTRICTIVE
    USING (maludb_core.current_principal_ref() IS NULL
           OR (COALESCE(scope, 'default') = ANY ((SELECT maludb_core.principal_scopes('read'))::text[])
               AND CASE WHEN source_package_id IS NULL
                        THEN maludb_core._sensitivity_rank('internal') <= (SELECT maludb_core.principal_sensitivity_ceiling())
                        ELSE EXISTS (SELECT 1 FROM maludb_core.malu$source_package sp
                                      WHERE sp.source_package_id = malu$svpor_statement.source_package_id)
                   END));
-- An attribute is 'internal'.
CREATE POLICY principal_scope ON maludb_core.malu$svpor_attribute AS RESTRICTIVE
    USING (maludb_core.current_principal_ref() IS NULL
           OR (COALESCE(scope, 'default') = ANY ((SELECT maludb_core.principal_scopes('read'))::text[])
               AND maludb_core._sensitivity_rank('internal') <= (SELECT maludb_core.principal_sensitivity_ceiling())));

-- The MC2DB invocation audit row carries the bound principal, its scopes
-- and the readonly flag. mc2dbd 0.2.0 probes for these columns and writes
-- them when present; nullable, no default, no policy change.
ALTER TABLE maludb_core.malu$mc2db_invocation
    ADD COLUMN principal_ref      text,
    ADD COLUMN principal_scopes   jsonb,
    ADD COLUMN principal_readonly boolean;

-- ---------------------------------------------------------------------
-- 2. register_claim / register_fact take a scope. The signature changes, so
--    the old functions go (two overloads differing only in a defaulted
--    trailing argument would make every call ambiguous); the REST routes
--    and any MC2DB registration that hold the old OID are re-pointed.
-- ---------------------------------------------------------------------

SELECT pg_catalog.set_config('maludb_core.upgrade_0107_old_register_claim',
    ('maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text)'::regprocedure)::oid::text, false);
SELECT pg_catalog.set_config('maludb_core.upgrade_0107_old_register_fact',
    ('maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text)'::regprocedure)::oid::text, false);

DROP FUNCTION maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text);
DROP FUNCTION maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text);

-- register_claim(..., p_scope): NULL = the trigger's choice (the principal's home scope, or none).
CREATE FUNCTION maludb_core.register_claim(
    p_subject           text  DEFAULT NULL,
    p_verb              text  DEFAULT NULL,
    p_predicate         text  DEFAULT NULL,
    p_object_value      text  DEFAULT NULL,
    p_relationship      text  DEFAULT NULL,
    p_statement_text    text  DEFAULT NULL,
    p_statement_jsonb   jsonb DEFAULT NULL,
    p_source_package_id bigint DEFAULT NULL,
    p_source_locator    jsonb DEFAULT NULL,
    p_sensitivity       text  DEFAULT 'internal',
    p_scope             text  DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql
AS $body$
DECLARE v_id bigint;
BEGIN
    INSERT INTO malu$claim
        (subject, verb, predicate, object_value, relationship,
         statement_text, statement_jsonb,
         source_package_id, source_locator, sensitivity, scope)
    VALUES (p_subject, p_verb, p_predicate, p_object_value, p_relationship,
            p_statement_text, p_statement_jsonb,
            p_source_package_id, p_source_locator, p_sensitivity,
            NULLIF(pg_catalog.btrim(COALESCE(p_scope, '')), ''))
    RETURNING claim_id INTO v_id;

    PERFORM emit_event(
        'register_claim',
        jsonb_build_object('claim_id',          v_id,
                           'source_package_id', p_source_package_id,
                           'subject',           p_subject,
                           'verb',              p_verb,
                           'predicate',         p_predicate,
                           'sensitivity',       p_sensitivity,
                           'scope',             p_scope),
        NULL, NULL, NULL,
        'claim', v_id, NULL);
    RETURN v_id;
END;
$body$;

CREATE FUNCTION maludb_core.register_fact(
    p_claim_ids         bigint[],
    p_subject           text  DEFAULT NULL,
    p_verb              text  DEFAULT NULL,
    p_predicate         text  DEFAULT NULL,
    p_object_value      text  DEFAULT NULL,
    p_relationship      text  DEFAULT NULL,
    p_statement_text    text  DEFAULT NULL,
    p_statement_jsonb   jsonb DEFAULT NULL,
    p_verification_scope  text DEFAULT NULL,
    p_verification_method text DEFAULT NULL,
    p_sensitivity       text  DEFAULT 'internal',
    p_scope             text  DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql
AS $body$
DECLARE
    v_id    bigint;
    v_claim bigint;
BEGIN
    INSERT INTO malu$fact
        (subject, verb, predicate, object_value, relationship,
         statement_text, statement_jsonb,
         verification_scope, verification_method, sensitivity, scope)
    VALUES (p_subject, p_verb, p_predicate, p_object_value, p_relationship,
            p_statement_text, p_statement_jsonb,
            p_verification_scope, p_verification_method, p_sensitivity,
            NULLIF(pg_catalog.btrim(COALESCE(p_scope, '')), ''))
    RETURNING fact_id INTO v_id;

    IF p_claim_ids IS NOT NULL THEN
        FOREACH v_claim IN ARRAY p_claim_ids LOOP
            INSERT INTO malu$fact_claim (fact_id, claim_id)
            VALUES (v_id, v_claim);
        END LOOP;
    END IF;

    PERFORM emit_event(
        'register_fact',
        jsonb_build_object('fact_id',             v_id,
                           'claim_ids',           COALESCE(to_jsonb(p_claim_ids), '[]'::jsonb),
                           'subject',             p_subject,
                           'verb',                p_verb,
                           'predicate',           p_predicate,
                           'verification_method', p_verification_method,
                           'sensitivity',         p_sensitivity,
                           'scope',               p_scope),
        NULL, NULL, NULL,
        'fact', v_id, NULL);
    RETURN v_id;
END;
$body$;

GRANT EXECUTE ON FUNCTION
    maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text,text),
    maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text,text)
TO maludb_memory_admin, maludb_memory_executor;

-- Rows that hold the old OIDs (regprocedure columns are not dependency-tracked).
UPDATE maludb_core.malu$rest_endpoint
   SET handler_function = 'maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text,text)'::regprocedure,
       arg_schema = CASE WHEN arg_schema @> '[{"name": "p_scope"}]'::jsonb THEN arg_schema
                         ELSE arg_schema || '[{"in": "body", "name": "p_scope", "type": "text", "default": null, "required": false}]'::jsonb END
 WHERE handler_function::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_claim')::oid;
UPDATE maludb_core.malu$rest_endpoint
   SET handler_function = 'maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text,text)'::regprocedure,
       arg_schema = CASE WHEN arg_schema @> '[{"name": "p_scope"}]'::jsonb THEN arg_schema
                         ELSE arg_schema || '[{"in": "body", "name": "p_scope", "type": "text", "default": null, "required": false}]'::jsonb END
 WHERE handler_function::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_fact')::oid;
UPDATE maludb_core.malu$mc2db_tool_sql_function
   SET function_signature = 'maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text,text)'::regprocedure
 WHERE function_signature::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_claim')::oid;
UPDATE maludb_core.malu$mc2db_tool_sql_function
   SET function_signature = 'maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text,text)'::regprocedure
 WHERE function_signature::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_fact')::oid;
UPDATE maludb_core.malu$mc2db_prompt
   SET function_signature = 'maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text,text)'::regprocedure
 WHERE function_signature::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_claim')::oid;
UPDATE maludb_core.malu$mc2db_prompt
   SET function_signature = 'maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text,text)'::regprocedure
 WHERE function_signature::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_fact')::oid;
UPDATE maludb_core.malu$mc2db_resource
   SET function_signature = 'maludb_core.register_claim(text,text,text,text,text,text,jsonb,bigint,jsonb,text,text)'::regprocedure
 WHERE function_signature::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_claim')::oid;
UPDATE maludb_core.malu$mc2db_resource
   SET function_signature = 'maludb_core.register_fact(bigint[],text,text,text,text,text,text,jsonb,text,text,text,text)'::regprocedure
 WHERE function_signature::oid = pg_catalog.current_setting('maludb_core.upgrade_0107_old_register_fact')::oid;

-- ---------------------------------------------------------------------
-- 3. The workers that write statements and attributes stamp them with the
--    namespace they were asked to write into. A repeated assertion keeps
--    the scope it has (a legacy NULL adopts the new one), as a document
--    keeps the namespace of its first edge.
-- ---------------------------------------------------------------------

-- maludb_core._memory_apply_attributes_for_schema(...): takes the scope its
-- caller is writing into. The 5-argument form goes (a defaulted sixth
-- argument beside it would make every call ambiguous).
DROP FUNCTION maludb_core._memory_apply_attributes_for_schema(name, text, bigint, jsonb, text);
CREATE FUNCTION maludb_core._memory_apply_attributes_for_schema(p_owner_schema name, p_target_kind text, p_target_id bigint, p_attributes jsonb, p_default_provenance text DEFAULT 'accepted'::text, p_scope text DEFAULT NULL::text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
DECLARE
    v_count integer := 0;
BEGIN
    IF p_attributes IS NULL OR jsonb_typeof(p_attributes) <> 'array' THEN
        RETURN 0;
    END IF;

    INSERT INTO maludb_core.malu$svpor_attribute
        (owner_schema, target_kind, target_id, attr_name,
         value_timestamp, value_range, value_numeric, value_text, value_jsonb,
         unit, provenance, confidence, valid_from, valid_to, metadata_jsonb,
         ref_source, ref_entity, ref_key, scope)
    SELECT p_owner_schema, p_target_kind, p_target_id,
           btrim(e ->> 'attr_name'),
           (e ->> 'value_timestamp')::timestamptz,
           (e ->> 'value_range')::tstzrange,
           (e ->> 'value_numeric')::numeric,
           e ->> 'value_text',
           e -> 'value_jsonb',
           e ->> 'unit',
           COALESCE(e ->> 'provenance', p_default_provenance),
           (e ->> 'confidence')::numeric,
           (e ->> 'valid_from')::timestamptz,
           (e ->> 'valid_to')::timestamptz,
           COALESCE(e -> 'metadata_jsonb', '{}'::jsonb),
           e ->> 'ref_source', e ->> 'ref_entity', e ->> 'ref_key',
           NULLIF(p_scope, 'default')
      FROM jsonb_array_elements(p_attributes) AS e
     WHERE COALESCE(btrim(e ->> 'attr_name'), '') <> ''
    ON CONFLICT (owner_schema, target_kind, target_id, attr_name)
    DO UPDATE SET
        value_timestamp = EXCLUDED.value_timestamp,
        value_range     = EXCLUDED.value_range,
        value_numeric   = EXCLUDED.value_numeric,
        value_text      = EXCLUDED.value_text,
        value_jsonb     = EXCLUDED.value_jsonb,
        unit            = EXCLUDED.unit,
        provenance      = EXCLUDED.provenance,
        confidence      = EXCLUDED.confidence,
        valid_from      = EXCLUDED.valid_from,
        valid_to        = EXCLUDED.valid_to,
        metadata_jsonb  = EXCLUDED.metadata_jsonb,
        ref_source      = EXCLUDED.ref_source,
        ref_entity      = EXCLUDED.ref_entity,
        ref_key         = EXCLUDED.ref_key,
        scope           = COALESCE(malu$svpor_attribute.scope, EXCLUDED.scope);

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$function$;
REVOKE ALL ON FUNCTION maludb_core._memory_apply_attributes_for_schema(name, text, bigint, jsonb, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION maludb_core._memory_apply_attributes_for_schema(name, text, bigint, jsonb, text, text)
    TO maludb_memory_admin, maludb_memory_executor;

-- maludb_core._memory_ingest_edge_for_schema(...): the statement and its attributes live in p_namespace
CREATE OR REPLACE FUNCTION maludb_core._memory_ingest_edge_for_schema(p_owner_schema name, p_source_kind text, p_source_id bigint, p_subject_text text, p_verb_text text, p_predicate jsonb DEFAULT '[]'::jsonb, p_embedding maludb_core.malu_vector DEFAULT NULL::maludb_core.malu_vector, p_embedding_model text DEFAULT NULL::text, p_subject_type text DEFAULT 'other'::text, p_source_span text DEFAULT NULL::text, p_confidence numeric DEFAULT NULL::numeric, p_provenance text DEFAULT 'suggested'::text, p_extraction_model text DEFAULT NULL::text, p_namespace text DEFAULT 'default'::text, p_document_id bigint DEFAULT NULL::bigint, p_valid_from timestamp with time zone DEFAULT NULL::timestamp with time zone, p_valid_to timestamp with time zone DEFAULT NULL::timestamp with time zone, p_distance_metric text DEFAULT 'cosine'::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
DECLARE
    v_source_kind   text := lower(btrim(COALESCE(p_source_kind, '')));
    v_prov          text := COALESCE(NULLIF(btrim(p_provenance), ''), 'suggested');
    v_subj          text := btrim(COALESCE(p_subject_text, ''));
    v_verb          text := btrim(COALESCE(p_verb_text, ''));
    v_subject_type  text := maludb_core._normalize_svpor_subject_type(
                                COALESCE(NULLIF(btrim(p_subject_type), ''), 'other'));
    v_subject_id    bigint;
    v_verb_id       bigint;
    v_statement_id  bigint;
    v_meta          jsonb;
    v_dim           integer;
    v_model         text;
    v_compartment_id bigint;
    v_chunk_id      bigint;
    v_span          text;
    v_scope         text := NULLIF(NULLIF(btrim(COALESCE(p_namespace, '')), ''), 'default');
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_owner_schema);
    PERFORM maludb_core._principal_assert_scope(p_owner_schema, p_namespace, 'write', 'memory_ingest_edge');

    -- the namespace of a document's first edge is the document's scope
    PERFORM maludb_core._document_adopt_scope(p_owner_schema, p_document_id, p_namespace);

    IF v_subj = '' OR v_verb = '' THEN
        RAISE EXCEPTION 'memory_ingest_edge: subject and verb text are required'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_source_id IS NULL OR v_source_kind = '' THEN
        RAISE EXCEPTION 'memory_ingest_edge: source_kind and source_id are required'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF v_prov NOT IN ('provided','suggested','accepted','rejected') THEN
        RAISE EXCEPTION 'memory_ingest_edge: bad provenance %', v_prov
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_predicate IS NOT NULL AND jsonb_typeof(p_predicate) <> 'array' THEN
        RAISE EXCEPTION 'memory_ingest_edge: p_predicate must be a JSON array of attribute objects'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- the source endpoint must already exist in this tenant.
    PERFORM maludb_core._svpor_statement_assert_endpoint(p_owner_schema, v_source_kind, p_source_id);

    -- resolve (canonical or alias, exact) or create the subject.
    SELECT subject_id INTO v_subject_id
      FROM maludb_core.malu$svpor_subject
     WHERE owner_schema = p_owner_schema
       AND (canonical_name = v_subj COLLATE "default" OR v_subj = ANY(aliases))
     ORDER BY (canonical_name = v_subj COLLATE "default") DESC
     LIMIT 1;
    IF v_subject_id IS NULL THEN
        INSERT INTO maludb_core.malu$svpor_subject(owner_schema, canonical_name, subject_type)
        VALUES (p_owner_schema, v_subj, v_subject_type)
        RETURNING subject_id INTO v_subject_id;
    END IF;

    -- resolve or create the verb.
    SELECT verb_id INTO v_verb_id
      FROM maludb_core.malu$svpor_verb
     WHERE owner_schema = p_owner_schema
       AND (canonical_name = v_verb COLLATE "default" OR v_verb = ANY(aliases))
     ORDER BY (canonical_name = v_verb COLLATE "default") DESC
     LIMIT 1;
    IF v_verb_id IS NULL THEN
        INSERT INTO maludb_core.malu$svpor_verb(owner_schema, canonical_name)
        VALUES (p_owner_schema, v_verb)
        RETURNING verb_id INTO v_verb_id;
    END IF;

    -- edge provenance metadata (source span + extracting model), nulls dropped.
    v_meta := jsonb_strip_nulls(jsonb_build_object(
        'source_span',      NULLIF(btrim(COALESCE(p_source_span, '')), ''),
        'extraction_model', NULLIF(btrim(COALESCE(p_extraction_model, '')), '')));

    -- upsert the SVO edge: source --verb--> subject (idempotent on identity).
    INSERT INTO maludb_core.malu$svpor_statement
        (owner_schema, subject_kind, subject_id, verb_id, object_kind, object_id,
         valid_from, valid_to, confidence, provenance, metadata_jsonb, scope)
    VALUES
        (p_owner_schema, v_source_kind, p_source_id, v_verb_id, 'subject', v_subject_id,
         p_valid_from, p_valid_to, p_confidence, v_prov, COALESCE(v_meta, '{}'::jsonb), v_scope)
    ON CONFLICT (owner_schema, subject_kind, subject_id, verb_id, object_kind, object_id)
    DO UPDATE SET
        confidence     = COALESCE(EXCLUDED.confidence, malu$svpor_statement.confidence),
        provenance     = EXCLUDED.provenance,
        valid_from     = COALESCE(EXCLUDED.valid_from, malu$svpor_statement.valid_from),
        valid_to       = COALESCE(EXCLUDED.valid_to,   malu$svpor_statement.valid_to),
        metadata_jsonb = malu$svpor_statement.metadata_jsonb || EXCLUDED.metadata_jsonb,
        scope          = COALESCE(malu$svpor_statement.scope, EXCLUDED.scope)
    RETURNING statement_id INTO v_statement_id;

    -- predicate -> typed edge attributes (upsert on attribute identity).
    IF p_predicate IS NOT NULL AND jsonb_typeof(p_predicate) = 'array' THEN
        INSERT INTO maludb_core.malu$svpor_attribute
            (owner_schema, target_kind, target_id, attr_name,
             value_timestamp, value_range, value_numeric, value_text, value_jsonb,
             unit, provenance, confidence, valid_from, valid_to, metadata_jsonb,
             ref_source, ref_entity, ref_key, scope)
        SELECT p_owner_schema, 'svpor_statement', v_statement_id,
               btrim(e ->> 'attr_name'),
               (e ->> 'value_timestamp')::timestamptz,
               (e ->> 'value_range')::tstzrange,
               (e ->> 'value_numeric')::numeric,
               e ->> 'value_text',
               e -> 'value_jsonb',
               e ->> 'unit',
               COALESCE(e ->> 'provenance', v_prov),
               (e ->> 'confidence')::numeric,
               (e ->> 'valid_from')::timestamptz,
               (e ->> 'valid_to')::timestamptz,
               COALESCE(e -> 'metadata_jsonb', '{}'::jsonb),
               e ->> 'ref_source', e ->> 'ref_entity', e ->> 'ref_key',
               v_scope
          FROM jsonb_array_elements(p_predicate) AS e
         WHERE COALESCE(btrim(e ->> 'attr_name'), '') <> ''
        ON CONFLICT (owner_schema, target_kind, target_id, attr_name)
        DO UPDATE SET
            value_timestamp = EXCLUDED.value_timestamp,
            value_range     = EXCLUDED.value_range,
            value_numeric   = EXCLUDED.value_numeric,
            value_text      = EXCLUDED.value_text,
            value_jsonb     = EXCLUDED.value_jsonb,
            unit            = EXCLUDED.unit,
            provenance      = EXCLUDED.provenance,
            confidence      = EXCLUDED.confidence,
            valid_from      = EXCLUDED.valid_from,
            valid_to        = EXCLUDED.valid_to,
            metadata_jsonb  = EXCLUDED.metadata_jsonb,
            ref_source      = EXCLUDED.ref_source,
            ref_entity      = EXCLUDED.ref_entity,
            ref_key         = EXCLUDED.ref_key,
            scope           = COALESCE(malu$svpor_attribute.scope, EXCLUDED.scope);
    END IF;

    -- embed the per-edge span into the graph-aligned compartment.
    IF p_embedding IS NOT NULL THEN
        v_dim   := maludb_core.vector_dims(p_embedding);
        v_model := COALESCE(NULLIF(btrim(COALESCE(p_embedding_model, '')), ''), 'unspecified');
        v_span  := COALESCE(NULLIF(btrim(COALESCE(p_source_span, '')), ''), '');

        v_compartment_id := maludb_core._vector_compartment_for_svpor(
            p_owner_schema, v_subject_id, v_verb_id, v_dim, v_model,
            p_namespace, p_distance_metric);

        v_chunk_id := maludb_core.register_vector_chunk(
            v_compartment_id, v_span, p_embedding, v_model);

        UPDATE maludb_core.malu$vector_chunk
           SET statement_id = v_statement_id,
               document_id  = p_document_id
         WHERE chunk_id = v_chunk_id;
    END IF;

    RETURN v_statement_id;
END;
$function$;


-- maludb_core._memory_ingest_extraction_for_schema(...): statements and attributes live in p_namespace
CREATE OR REPLACE FUNCTION maludb_core._memory_ingest_extraction_for_schema(p_owner_schema name, p_extraction jsonb, p_source_kind text DEFAULT 'document'::text, p_source_id bigint DEFAULT NULL::bigint, p_provenance text DEFAULT 'accepted'::text, p_namespace text DEFAULT 'default'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
DECLARE
    v_namespace    text := COALESCE(NULLIF(btrim(COALESCE(p_namespace, '')), ''), 'default');
    v_scope        text := NULLIF(v_namespace, 'default');
    v_prov         text := COALESCE(NULLIF(btrim(p_provenance), ''), 'accepted');
    v_src_kind     text := lower(btrim(COALESCE(p_source_kind, '')));
    v_src_id       bigint := p_source_id;
    v_doc          jsonb;
    v_ids          jsonb := '{}'::jsonb;   -- key -> id
    v_kinds        jsonb := '{}'::jsonb;   -- key -> kind
    v_skipped      jsonb := '[]'::jsonb;
    r              record;
    v_key          text;
    v_name         text;
    v_type         text;
    v_occ          timestamptz;
    v_occu         timestamptz;
    v_id           bigint;
    -- counters
    c_subj_c integer := 0; c_subj_r integer := 0;
    c_verb_c integer := 0; c_verb_r integer := 0;
    c_epi_c  integer := 0; c_epi_r  integer := 0;
    c_edges  integer := 0; c_rels   integer := 0;
    c_nattr  integer := 0; c_eattr  integer := 0;
    -- edge resolution
    v_sk text; v_si bigint; v_ok text; v_oi bigint; v_vid bigint; v_stmt bigint;
    v_ref text; v_okind text;
    v_span text; v_span_doc bigint;
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_owner_schema);
    PERFORM maludb_core._principal_assert_scope(p_owner_schema, v_namespace, 'write', 'memory_ingest_extraction');

    IF p_extraction IS NULL OR jsonb_typeof(p_extraction) <> 'object' THEN
        RAISE EXCEPTION 'memory_ingest_extraction: p_extraction must be a JSON object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF v_prov NOT IN ('provided','suggested','accepted','rejected') THEN
        RAISE EXCEPTION 'memory_ingest_extraction: bad provenance %', v_prov
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    -- BREAKING (0.94.0): fail fast so a stale extractor cannot silently
    -- drop its events.
    IF p_extraction ? 'episodes' THEN
        RAISE EXCEPTION 'memory_ingest_extraction: the episodes[] section was removed in 0.94.0; emit events as subjects[] entries with occurred_at/occurred_until (see docs/memory-extraction-json-contract.md)'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- ---- source anchor: create the document, or use the passed source -----
    v_doc := p_extraction -> 'document';
    IF v_doc IS NOT NULL AND jsonb_typeof(v_doc) = 'object' THEN
        v_src_id := maludb_core._upload_document_for_schema(
            p_owner_schema,
            v_doc ->> 'title',
            v_doc ->> 'content_text',
            COALESCE(NULLIF(v_doc ->> 'source_type', ''), 'document'),
            CASE WHEN jsonb_typeof(v_doc -> 'content_jsonb') = 'object' THEN v_doc -> 'content_jsonb' ELSE NULL END,
            v_doc ->> 'media_type',
            ARRAY[]::text[], ARRAY[]::text[], ARRAY[]::text[], ARRAY[]::text[],
            COALESCE(v_doc -> 'metadata', '{}'::jsonb),
            v_doc ->> 'document_type');
        v_src_kind := 'document';
    END IF;
    v_span_doc := CASE WHEN v_src_kind = 'document' THEN v_src_id ELSE NULL END;
    -- the source document lives in the namespace it was ingested into
    PERFORM maludb_core._document_adopt_scope(p_owner_schema, v_span_doc, v_namespace);

    -- ---- subjects (entities AND events) ------------------------------------
    FOR r IN SELECT val, (ord - 1) AS idx
               FROM jsonb_array_elements(COALESCE(p_extraction -> 'subjects', '[]'::jsonb)) WITH ORDINALITY AS t(val, ord)
    LOOP
        BEGIN
            v_key  := r.val ->> 'key';
            v_name := btrim(COALESCE(r.val ->> 'name', ''));
            v_type := NULLIF(btrim(COALESCE(r.val ->> 'type', '')), '');
            v_occ  := (r.val ->> 'occurred_at')::timestamptz;
            v_occu := (r.val ->> 'occurred_until')::timestamptz;
            IF COALESCE(btrim(v_key), '') = '' OR v_name = '' THEN
                v_skipped := v_skipped || jsonb_build_object('section','subjects','index',r.idx,'reason','missing key or name');
                CONTINUE;
            END IF;

            IF v_occ IS NOT NULL OR v_occu IS NOT NULL THEN
                -- Events resolve by EXACT canonical name (the extractor
                -- reusing the dated KNOWN_SUBJECTS name) or by the dedup
                -- triple (kind, title, occurred_at) -- NEVER by alias:
                -- recurring titles ("Daily standup") alias many distinct
                -- occurrences, and an alias hit would swallow new ones.
                SELECT subject_id INTO v_id
                  FROM maludb_core.malu$svpor_subject
                 WHERE owner_schema = p_owner_schema
                   AND canonical_name = v_name COLLATE "default";
                IF v_id IS NULL THEN
                    SELECT e.subject_id INTO v_id
                      FROM maludb_core.malu$episode_object e
                     WHERE e.owner_schema = p_owner_schema
                       AND e.episode_kind = COALESCE(v_type, 'event')
                       AND e.title = v_name COLLATE "default"
                       AND e.occurred_at IS NOT DISTINCT FROM v_occ
                       AND e.subject_id IS NOT NULL;
                    IF v_id IS NOT NULL THEN
                        c_epi_r := c_epi_r + 1;
                    END IF;
                END IF;
            ELSE
                SELECT subject_id INTO v_id
                  FROM maludb_core.malu$svpor_subject
                 WHERE owner_schema = p_owner_schema
                   AND (canonical_name = v_name COLLATE "default" OR v_name = ANY(aliases))
                 ORDER BY (canonical_name = v_name COLLATE "default") DESC
                 LIMIT 1;
            END IF;

            IF v_id IS NULL THEN
                IF v_occ IS NOT NULL OR v_occu IS NOT NULL THEN
                    -- event: the sidecar insert mints the subject identity
                    INSERT INTO maludb_core.malu$episode_object
                        (owner_schema, episode_kind, title, summary, occurred_at, occurred_until, scope)
                    VALUES (p_owner_schema, COALESCE(v_type, 'event'), v_name,
                            r.val ->> 'description', v_occ, v_occu,
                            NULLIF(v_namespace, 'default'))
                    RETURNING subject_id INTO v_id;
                    c_epi_c := c_epi_c + 1;
                ELSE
                    INSERT INTO maludb_core.malu$svpor_subject (owner_schema, canonical_name, subject_type, aliases)
                    VALUES (p_owner_schema, v_name,
                            maludb_core._normalize_svpor_subject_type(COALESCE(v_type, 'other')),
                            CASE WHEN jsonb_typeof(r.val -> 'aliases') = 'array'
                                 THEN ARRAY(SELECT jsonb_array_elements_text(r.val -> 'aliases')) ELSE ARRAY[]::text[] END)
                    RETURNING subject_id INTO v_id;
                END IF;
                c_subj_c := c_subj_c + 1;
                IF (v_occ IS NOT NULL OR v_occu IS NOT NULL)
                   AND jsonb_typeof(r.val -> 'aliases') = 'array' THEN
                    UPDATE maludb_core.malu$svpor_subject s
                       SET aliases = (SELECT array_agg(DISTINCT a)
                                        FROM unnest(s.aliases || ARRAY(SELECT jsonb_array_elements_text(r.val -> 'aliases'))) a)
                     WHERE s.owner_schema = p_owner_schema AND s.subject_id = v_id;
                END IF;
            ELSE
                IF jsonb_typeof(r.val -> 'aliases') = 'array' THEN
                    UPDATE maludb_core.malu$svpor_subject s
                       SET aliases = (SELECT array_agg(DISTINCT a)
                                        FROM unnest(s.aliases || ARRAY(SELECT jsonb_array_elements_text(r.val -> 'aliases'))) a)
                     WHERE s.owner_schema = p_owner_schema AND s.subject_id = v_id;
                END IF;
                c_subj_r := c_subj_r + 1;
            END IF;

            c_nattr := c_nattr + maludb_core._memory_apply_attributes_for_schema(
                           p_owner_schema, 'subject', v_id, r.val -> 'attributes', v_prov, v_scope);

            -- external ref pointer (sugar) -> a single reference attribute
            IF jsonb_typeof(r.val -> 'ref') = 'object' THEN
                c_nattr := c_nattr + maludb_core._memory_apply_attributes_for_schema(
                    p_owner_schema, 'subject', v_id,
                    jsonb_build_array(jsonb_build_object(
                        'attr_name', 'external_ref',
                        'value_text', COALESCE(r.val -> 'ref' ->> 'key', v_name),
                        'ref_source', r.val -> 'ref' ->> 'source',
                        'ref_entity', r.val -> 'ref' ->> 'entity',
                        'ref_key',    r.val -> 'ref' ->> 'key')),
                    v_prov, v_scope);
            END IF;

            v_ids   := jsonb_set(v_ids,   ARRAY[v_key], to_jsonb(v_id));
            v_kinds := jsonb_set(v_kinds, ARRAY[v_key], to_jsonb('subject'::text));
        EXCEPTION WHEN OTHERS THEN
            v_skipped := v_skipped || jsonb_build_object('section','subjects','index',r.idx,'reason',left(SQLERRM,300));
        END;
    END LOOP;

    -- ---- verbs (explicit registration; edges also auto-create) ------------
    FOR r IN SELECT val, (ord - 1) AS idx
               FROM jsonb_array_elements(COALESCE(p_extraction -> 'verbs', '[]'::jsonb)) WITH ORDINALITY AS t(val, ord)
    LOOP
        BEGIN
            v_name := btrim(COALESCE(r.val ->> 'name', ''));
            IF v_name = '' THEN
                v_skipped := v_skipped || jsonb_build_object('section','verbs','index',r.idx,'reason','missing name');
                CONTINUE;
            END IF;
            SELECT verb_id INTO v_id FROM maludb_core.malu$svpor_verb
             WHERE owner_schema = p_owner_schema AND canonical_name = v_name COLLATE "default";
            IF v_id IS NULL THEN
                INSERT INTO maludb_core.malu$svpor_verb (owner_schema, canonical_name, verb_type, aliases, description)
                VALUES (p_owner_schema, v_name,
                        maludb_core._normalize_svpor_verb_type(NULLIF(btrim(r.val ->> 'type'), ''), v_name),
                        CASE WHEN jsonb_typeof(r.val -> 'aliases') = 'array'
                             THEN ARRAY(SELECT jsonb_array_elements_text(r.val -> 'aliases')) ELSE ARRAY[]::text[] END,
                        r.val ->> 'description')
                RETURNING verb_id INTO v_id;
                c_verb_c := c_verb_c + 1;
            ELSE
                c_verb_r := c_verb_r + 1;
            END IF;
        EXCEPTION WHEN OTHERS THEN
            v_skipped := v_skipped || jsonb_build_object('section','verbs','index',r.idx,'reason',left(SQLERRM,300));
        END;
    END LOOP;

    -- ---- edges (verb-typed SVO statements) --------------------------------
    FOR r IN SELECT val, (ord - 1) AS idx
               FROM jsonb_array_elements(COALESCE(p_extraction -> 'edges', '[]'::jsonb)) WITH ORDINALITY AS t(val, ord)
    LOOP
        BEGIN
            -- subject endpoint
            v_ref := COALESCE(r.val ->> 'subject', '$source');
            IF v_ref = '$source' THEN
                v_sk := v_src_kind; v_si := v_src_id;
            ELSIF v_ids ? v_ref THEN
                v_sk := v_kinds ->> v_ref; v_si := (v_ids ->> v_ref)::bigint;
            ELSE
                v_sk := NULL; v_si := NULL;
            END IF;

            -- object endpoint (default $source)
            v_ref := COALESCE(r.val ->> 'object', '$source');
            IF v_ref = '$source' THEN
                v_ok := v_src_kind; v_oi := v_src_id;
            ELSIF v_ids ? v_ref THEN
                v_ok := v_kinds ->> v_ref; v_oi := (v_ids ->> v_ref)::bigint;
            ELSE
                v_ok := NULL; v_oi := NULL;
            END IF;

            IF v_si IS NULL OR v_oi IS NULL THEN
                v_skipped := v_skipped || jsonb_build_object('section','edges','index',r.idx,
                    'reason','unresolved endpoint (unknown key or no source anchor)');
                CONTINUE;
            END IF;

            v_name := btrim(COALESCE(r.val ->> 'verb', ''));
            IF v_name = '' THEN
                v_skipped := v_skipped || jsonb_build_object('section','edges','index',r.idx,'reason','missing verb');
                CONTINUE;
            END IF;
            SELECT verb_id INTO v_vid FROM maludb_core.malu$svpor_verb
             WHERE owner_schema = p_owner_schema AND (canonical_name = v_name COLLATE "default" OR v_name = ANY(aliases))
             ORDER BY (canonical_name = v_name COLLATE "default") DESC LIMIT 1;
            IF v_vid IS NULL THEN
                INSERT INTO maludb_core.malu$svpor_verb (owner_schema, canonical_name)
                VALUES (p_owner_schema, v_name) RETURNING verb_id INTO v_vid;
                c_verb_c := c_verb_c + 1;
            END IF;

            v_span := NULLIF(btrim(COALESCE(r.val ->> 'source_span', '')), '');

            INSERT INTO maludb_core.malu$svpor_statement
                (owner_schema, subject_kind, subject_id, verb_id, object_kind, object_id, scope,
                 valid_from, valid_to, confidence, provenance, metadata_jsonb)
            VALUES
                (p_owner_schema, v_sk, v_si, v_vid, v_ok, v_oi, v_scope,
                 (r.val ->> 'valid_from')::timestamptz, (r.val ->> 'valid_to')::timestamptz,
                 (r.val ->> 'confidence')::numeric, v_prov,
                 jsonb_strip_nulls(jsonb_build_object('source_span', v_span))
                 || CASE WHEN v_span IS NOT NULL
                         THEN jsonb_build_object('source_spans',
                                  maludb_core._statement_spans_accrete(NULL, v_span, v_span_doc))
                         ELSE '{}'::jsonb END)
            ON CONFLICT (owner_schema, subject_kind, subject_id, verb_id, object_kind, object_id)
            DO UPDATE SET
                scope          = COALESCE(malu$svpor_statement.scope, EXCLUDED.scope),
                confidence     = COALESCE(EXCLUDED.confidence, malu$svpor_statement.confidence),
                provenance     = EXCLUDED.provenance,
                valid_from     = COALESCE(EXCLUDED.valid_from, malu$svpor_statement.valid_from),
                valid_to       = COALESCE(EXCLUDED.valid_to,   malu$svpor_statement.valid_to),
                metadata_jsonb = (malu$svpor_statement.metadata_jsonb || EXCLUDED.metadata_jsonb)
                    || CASE WHEN v_span IS NOT NULL
                            THEN jsonb_build_object('source_spans',
                                     maludb_core._statement_spans_accrete(
                                         malu$svpor_statement.metadata_jsonb -> 'source_spans',
                                         v_span, v_span_doc))
                            ELSE '{}'::jsonb END
            RETURNING statement_id INTO v_stmt;

            c_edges := c_edges + 1;
            c_eattr := c_eattr + maludb_core._memory_apply_attributes_for_schema(
                           p_owner_schema, 'svpor_statement', v_stmt, r.val -> 'attributes', v_prov, v_scope);
        EXCEPTION WHEN OTHERS THEN
            v_skipped := v_skipped || jsonb_build_object('section','edges','index',r.idx,'reason',left(SQLERRM,300));
        END;
    END LOOP;

    -- ---- relationships (subject<->subject directed/temporal layer) --------
    FOR r IN SELECT val, (ord - 1) AS idx
               FROM jsonb_array_elements(COALESCE(p_extraction -> 'relationships', '[]'::jsonb)) WITH ORDINALITY AS t(val, ord)
    LOOP
        BEGIN
            v_ref  := r.val ->> 'from';
            v_okind:= r.val ->> 'to';
            v_name := btrim(COALESCE(r.val ->> 'relationship_type', ''));
            IF NOT (v_ids ? COALESCE(v_ref,'')) OR NOT (v_ids ? COALESCE(v_okind,'')) OR v_name = '' THEN
                v_skipped := v_skipped || jsonb_build_object('section','relationships','index',r.idx,'reason','unknown from/to key or missing relationship_type');
                CONTINUE;
            END IF;
            IF (v_kinds ->> v_ref) <> 'subject' OR (v_kinds ->> v_okind) <> 'subject' THEN
                v_skipped := v_skipped || jsonb_build_object('section','relationships','index',r.idx,'reason','relationship endpoints must be subjects');
                CONTINUE;
            END IF;
            v_si := (v_ids ->> v_ref)::bigint;
            v_oi := (v_ids ->> v_okind)::bigint;

            -- The directed subject-relationship edge stores relationship_type as
            -- free text in the live schema (no per-schema relationship_type FK);
            -- labels are NOT NULL, so resolve them from the subjects.
            INSERT INTO maludb_core.malu$svpor_subject_relationship_edge
                (owner_schema, from_subject_id, to_subject_id, from_subject_label, to_subject_label,
                 relationship_type, valid_from, valid_to)
            VALUES (p_owner_schema, v_si, v_oi,
                    (SELECT canonical_name FROM maludb_core.malu$svpor_subject WHERE owner_schema=p_owner_schema AND subject_id=v_si),
                    (SELECT canonical_name FROM maludb_core.malu$svpor_subject WHERE owner_schema=p_owner_schema AND subject_id=v_oi),
                    v_name, (r.val ->> 'valid_from')::timestamptz, (r.val ->> 'valid_to')::timestamptz);
            c_rels := c_rels + 1;
        EXCEPTION WHEN OTHERS THEN
            v_skipped := v_skipped || jsonb_build_object('section','relationships','index',r.idx,'reason',left(SQLERRM,300));
        END;
    END LOOP;

    RETURN jsonb_build_object(
        'source',   jsonb_strip_nulls(jsonb_build_object('kind', v_src_kind, 'id', v_src_id)),
        'created',  jsonb_build_object('subjects', c_subj_c, 'verbs', c_verb_c, 'episodes', c_epi_c,
                                       'edges', c_edges, 'relationships', c_rels,
                                       'node_attributes', c_nattr, 'edge_attributes', c_eattr),
        'resolved', jsonb_build_object('subjects', c_subj_r, 'verbs', c_verb_r, 'episodes', c_epi_r),
        'ids',      v_ids,
        'skipped',  v_skipped);
END;
$function$;
REVOKE ALL ON FUNCTION maludb_core._memory_ingest_extraction_for_schema(name, jsonb, text, bigint, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION maludb_core._memory_ingest_extraction_for_schema(name, jsonb, text, bigint, text, text)
    TO maludb_memory_admin, maludb_memory_executor;

-- maludb_core._document_graph_link(...): a document's tag edges live in the document's scope
CREATE OR REPLACE FUNCTION maludb_core._document_graph_link(p_owner_schema name, p_document_id bigint, p_tag_kind text, p_tag_value text, p_provenance text DEFAULT 'provided'::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
DECLARE
    v_value        text := pg_catalog.btrim(COALESCE(p_tag_value, ''));
    v_subject_type text;
    v_verb         text;
    v_subject_id   bigint;
    v_verb_id      bigint;
    v_prov         text := COALESCE(NULLIF(pg_catalog.btrim(p_provenance), ''), 'provided');
BEGIN
    IF v_value = '' THEN
        RETURN NULL;
    END IF;

    CASE p_tag_kind
        WHEN 'project'     THEN v_subject_type := 'project'; v_verb := 'concerns';
        WHEN 'stakeholder' THEN v_subject_type := 'person';  v_verb := 'involves';
        WHEN 'subject'     THEN v_subject_type := 'concept'; v_verb := 'mentions';
        ELSE
            RETURN NULL;   -- only subject-like tag kinds become graph edges
    END CASE;

    -- resolve or create the subject (do not override an existing type)
    SELECT subject_id INTO v_subject_id
      FROM maludb_core.malu$svpor_subject
     WHERE owner_schema = p_owner_schema AND canonical_name = v_value COLLATE "default";
    IF v_subject_id IS NULL THEN
        INSERT INTO maludb_core.malu$svpor_subject(owner_schema, canonical_name, subject_type)
        VALUES (p_owner_schema, v_value, v_subject_type)
        RETURNING subject_id INTO v_subject_id;
    END IF;

    -- resolve or create the verb
    SELECT verb_id INTO v_verb_id
      FROM maludb_core.malu$svpor_verb
     WHERE owner_schema = p_owner_schema AND canonical_name = v_verb COLLATE "default";
    IF v_verb_id IS NULL THEN
        INSERT INTO maludb_core.malu$svpor_verb(owner_schema, canonical_name)
        VALUES (p_owner_schema, v_verb)
        RETURNING verb_id INTO v_verb_id;
    END IF;

    -- the edge: document --verb--> subject (idempotent on the SVO identity),
    -- in the document's scope
    INSERT INTO maludb_core.malu$svpor_statement
        (owner_schema, subject_kind, subject_id, verb_id, object_kind, object_id, provenance, scope)
    VALUES
        (p_owner_schema, 'document', p_document_id, v_verb_id, 'subject', v_subject_id, v_prov,
         (SELECT d.scope FROM maludb_core.malu$document d
           WHERE d.owner_schema = p_owner_schema AND d.document_id = p_document_id))
    ON CONFLICT (owner_schema, subject_kind, subject_id, verb_id, object_kind, object_id) DO NOTHING;

    -- record the resolved object on the soft tag
    UPDATE maludb_core.malu$document_tag
       SET tag_object_type = 'subject', tag_object_id = v_subject_id
     WHERE owner_schema = p_owner_schema
       AND document_id = p_document_id
       AND tag_kind = p_tag_kind COLLATE "default"
       AND tag_value = v_value COLLATE "default"
       AND tag_object_id IS DISTINCT FROM v_subject_id;

    RETURN v_subject_id;
END;
$function$;

-- maludb_core._document_reindex_apply_for_schema(...): the re-derived footprint lives in the document's scope
CREATE OR REPLACE FUNCTION maludb_core._document_reindex_apply_for_schema(p_schema name, p_document_id bigint, p_extraction jsonb, p_model text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
DECLARE
    v_model       text := NULLIF(btrim(COALESCE(p_model, '')), '');
    v_source_type text;
    v_namespace   text;
    v_clean       jsonb;
    v_report      jsonb;
    d_stmts       integer := 0;
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);

    SELECT source_type, COALESCE(scope, 'default') INTO v_source_type, v_namespace
      FROM maludb_core.malu$document
     WHERE owner_schema = p_schema AND document_id = p_document_id
     FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'document_reindex_apply: document % not found in schema %', p_document_id, p_schema
            USING ERRCODE = 'P0002';
    END IF;

    -- Replace the prior footprint: statements with this document as an
    -- endpoint (the "$source --verb--> subject" edges the extractor emits).
    -- Shared subjects/verbs are NOT deleted -- they merge on re-ingest.
    WITH d AS (
        DELETE FROM maludb_core.malu$svpor_statement
         WHERE owner_schema = p_schema
           AND ((subject_kind = 'document' AND subject_id = p_document_id)
                OR (object_kind = 'document' AND object_id = p_document_id))
        RETURNING 1)
    SELECT count(*) INTO d_stmts FROM d;

    -- Re-ingest everything but the document section. p_source_kind is the
    -- $source ANCHOR endpoint kind, which is always 'document' (the
    -- malu$document row; note-vs-document is its source_type, not the
    -- statement endpoint kind) -- this is what note_search walks. p_source_id
    -- pins "$source" to this document, so no duplicate document is created.
    v_clean  := COALESCE(p_extraction, '{}'::jsonb) - 'document';
    v_report := maludb_core._memory_ingest_extraction_for_schema(
                    p_owner_schema => p_schema,
                    p_extraction   => v_clean,
                    p_source_kind  => 'document',
                    p_source_id    => p_document_id,
                    p_provenance   => 'accepted',
                    p_namespace    => v_namespace);

    UPDATE maludb_core.malu$document
       SET last_indexed       = now(),
           last_indexed_model = v_model,
           updated_at         = now()
     WHERE owner_schema = p_schema AND document_id = p_document_id;

    RETURN jsonb_build_object(
        'document_id',        p_document_id,
        'source_type',        v_source_type,
        'last_indexed_model', v_model,
        'statements_replaced', d_stmts,
        'ingest',             v_report);
END;
$function$;

-- maludb_core._graph_import_for_schema(...): the statements it mints live in the namespace
CREATE OR REPLACE FUNCTION maludb_core._graph_import_for_schema(
    p_schema    name,
    p_namespace text,
    p_graph     jsonb,
    p_options   jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, maludb_core, pg_temp
AS $body$
DECLARE
    v_ns          text := btrim(COALESCE(p_namespace, ''));
    v_nodes       jsonb := COALESCE(p_graph -> 'nodes', '[]'::jsonb);
    v_links       jsonb := COALESCE(p_graph -> 'links', p_graph -> 'edges', '[]'::jsonb);
    v_provenance  text := left(COALESCE(NULLIF(btrim(COALESCE(p_options ->> 'provenance', '')), ''), 'graphify'), 200);
    v_algorithm   text := COALESCE(NULLIF(btrim(COALESCE(p_options ->> 'algorithm', '')), ''), 'louvain');
    v_resolve_ext boolean := COALESCE((p_options ->> 'resolve_external')::boolean, false);
    v_typemap     jsonb := '{}'::jsonb;
    v_declared    text;
    v_slug        text;
    v_subjects    jsonb;
    v_external    jsonb;
    v_edges       jsonb;
    v_communities jsonb;
    v_report      jsonb;
    v_comm_report jsonb := NULL;
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);

    IF v_ns !~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' THEN
        RAISE EXCEPTION 'graph_import: namespace must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ (got %)', p_namespace
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF jsonb_typeof(v_nodes) <> 'array' OR jsonb_array_length(v_nodes) = 0 THEN
        RAISE EXCEPTION 'graph_import: graph.nodes must be a non-empty array'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF jsonb_typeof(v_links) <> 'array' THEN
        RAISE EXCEPTION 'graph_import: graph.links must be an array'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF jsonb_array_length(v_nodes) > 50000 THEN
        RAISE EXCEPTION 'graph_import: graph.nodes exceeds the 50000 node cap'
            USING ERRCODE = 'program_limit_exceeded';
    END IF;
    IF jsonb_array_length(v_links) > 200000 THEN
        RAISE EXCEPTION 'graph_import: graph.links exceeds the 200000 link cap'
            USING ERRCODE = 'program_limit_exceeded';
    END IF;

    -- ---- 1. resolve node types (register or fall back to 'concept') ----
    PERFORM maludb_core.register_subject_type_if_absent('graph_namespace');
    FOR v_declared IN
        SELECT DISTINCT COALESCE(NULLIF(btrim(n ->> 'file_type'), ''), NULLIF(btrim(n ->> 'type'), ''), 'concept')
          FROM jsonb_array_elements(v_nodes) n
    LOOP
        v_slug := regexp_replace(lower(left(v_declared, 60)), '[^a-z0-9_]', '_', 'g');
        IF v_slug ~ '^[a-z][a-z0-9_]{0,59}$' THEN
            PERFORM maludb_core.register_subject_type_if_absent(v_slug);
            v_typemap := v_typemap || jsonb_build_object(v_declared, v_slug);
        ELSE
            v_typemap := v_typemap || jsonb_build_object(v_declared, 'concept');
        END IF;
    END LOOP;

    -- ---- 2. nodes -> subjects (graphify_* + caller attributes) ----------
    SELECT jsonb_agg(subj) INTO v_subjects
      FROM (
        SELECT jsonb_strip_nulls(jsonb_build_object(
                   'key',  left(btrim(n ->> 'id'), 512),
                   'name', v_ns || '/' || left(btrim(n ->> 'id'), 512),
                   'type', v_typemap ->> COALESCE(NULLIF(btrim(n ->> 'file_type'), ''), NULLIF(btrim(n ->> 'type'), ''), 'concept'),
                   'aliases', CASE
                       WHEN NULLIF(btrim(COALESCE(n ->> 'label', '')), '') IS NOT NULL
                        AND btrim(n ->> 'label') <> btrim(n ->> 'id')
                       THEN jsonb_build_array(left(btrim(n ->> 'label'), 256))
                   END,
                   'attributes', NULLIF(
                       COALESCE((
                           SELECT jsonb_agg(jsonb_build_object(
                                      'attr_name', 'graphify_' || attr,
                                      'value_text', left(btrim(n ->> attr), 2000)))
                             FROM unnest(ARRAY['label','source_file','source_location','community','file_type']) attr
                            WHERE NULLIF(btrim(COALESCE(n ->> attr, '')), '') IS NOT NULL
                       ), '[]'::jsonb)
                       || CASE WHEN jsonb_typeof(n -> 'attributes') = 'array'
                               THEN n -> 'attributes' ELSE '[]'::jsonb END,
                       '[]'::jsonb)
               )) AS subj
          FROM jsonb_array_elements(v_nodes) n
         WHERE NULLIF(btrim(COALESCE(n ->> 'id', '')), '') IS NOT NULL
      ) s;

    -- namespace root subject makes imported namespaces discoverable
    v_subjects := jsonb_build_array(jsonb_build_object(
                      'key', '$namespace', 'name', v_ns, 'type', 'graph_namespace',
                      'attributes', jsonb_build_array(jsonb_build_object(
                          'attr_name', 'provenance', 'value_text', v_provenance))))
                  || COALESCE(v_subjects, '[]'::jsonb);

    -- ---- 2b. resolve_external: link endpoints naming an EXISTING subject
    -- (typically in another namespace) join the payload as resolve-only
    -- entries, so the ingest's same-payload key resolution finds them.
    IF v_resolve_ext THEN
        SELECT jsonb_agg(jsonb_build_object('key', s.canonical_name, 'name', s.canonical_name, 'type', 'concept'))
          INTO v_external
          FROM (
            SELECT DISTINCT endpoint
              FROM jsonb_array_elements(v_links) l,
                   LATERAL unnest(ARRAY[left(btrim(l ->> 'source'), 512), left(btrim(l ->> 'target'), 512)]) endpoint
             WHERE NULLIF(endpoint, '') IS NOT NULL
               AND NOT EXISTS (
                   SELECT 1 FROM jsonb_array_elements(v_nodes) n
                    WHERE left(btrim(n ->> 'id'), 512) = endpoint)
          ) ext
          JOIN maludb_core.malu$svpor_subject s
            ON s.owner_schema = p_schema AND s.canonical_name = ext.endpoint;
        v_subjects := v_subjects || COALESCE(v_external, '[]'::jsonb);
    END IF;

    -- ---- 3. links -> SVO edges -----------------------------------------
    SELECT jsonb_agg(edge) INTO v_edges
      FROM (
        SELECT jsonb_strip_nulls(jsonb_build_object(
                   'subject', left(btrim(l ->> 'source'), 512),
                   'verb',    COALESCE(NULLIF(btrim(left(COALESCE(l ->> 'relation', ''), 120)), ''), 'related_to'),
                   'object',  left(btrim(l ->> 'target'), 512),
                   'confidence', CASE upper(btrim(COALESCE(l ->> 'confidence', '')))
                       WHEN 'EXTRACTED' THEN 1.0
                       WHEN 'INFERRED'  THEN 0.7
                       WHEN 'AMBIGUOUS' THEN 0.4
                       ELSE CASE WHEN jsonb_typeof(l -> 'confidence') = 'number'
                                 THEN LEAST(GREATEST((l ->> 'confidence')::numeric, 0), 1)
                            END
                   END
               )) AS edge
          FROM jsonb_array_elements(v_links) l
         WHERE NULLIF(btrim(COALESCE(l ->> 'source', '')), '') IS NOT NULL
           AND NULLIF(btrim(COALESCE(l ->> 'target', '')), '') IS NOT NULL
      ) e;

    -- ---- 4. one ingest call materializes everything ---------------------
    v_report := maludb_core._memory_ingest_extraction_for_schema(
                    p_owner_schema => p_schema,
                    p_extraction   => jsonb_build_object(
                        'subjects', v_subjects,
                        'edges',    COALESCE(v_edges, '[]'::jsonb)),
                    p_source_kind  => 'document',
                    p_source_id    => NULL,
                    p_provenance   => 'accepted',
                    p_namespace    => v_ns);

    -- ---- 5. communities (replace semantics per namespace) ----------------
    SELECT jsonb_agg(jsonb_build_object('key', comm, 'members', members) ORDER BY comm) INTO v_communities
      FROM (
        SELECT (n ->> 'community')::integer AS comm,
               jsonb_agg(v_ns || '/' || left(btrim(n ->> 'id'), 512)) AS members
          FROM jsonb_array_elements(v_nodes) n
         WHERE NULLIF(btrim(COALESCE(n ->> 'id', '')), '') IS NOT NULL
           AND COALESCE(n ->> 'community', '') ~ '^-?[0-9]+$'
         GROUP BY 1
      ) c;
    IF v_communities IS NOT NULL THEN
        v_comm_report := maludb_core._community_replace_for_schema(
                             p_schema, v_ns, v_algorithm, v_communities);
    END IF;

    RETURN jsonb_build_object(
        'namespace',   v_ns,
        'nodes',       jsonb_build_object(
                           'received', jsonb_array_length(v_nodes),
                           'created',  v_report -> 'created' ->> 'subjects',
                           'resolved', v_report -> 'resolved' ->> 'subjects'),
        'edges',       jsonb_build_object(
                           'received', jsonb_array_length(v_links),
                           'created',  v_report -> 'created' ->> 'edges'),
        'verbs_created', v_report -> 'created' ->> 'verbs',
        'communities', v_comm_report,
        'skipped',     COALESCE(v_report -> 'skipped', '[]'::jsonb));
END;
$body$;

-- maludb_core._note_search_for_schema(...): an edge out of the principal's scopes does not match
CREATE OR REPLACE FUNCTION maludb_core._note_search_for_schema(p_schema name, p_subject_like text[] DEFAULT NULL::text[], p_verb_like text DEFAULT NULL::text, p_verb_exact text DEFAULT NULL::text, p_source_type text DEFAULT 'note'::text, p_all_sources boolean DEFAULT false, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0)
 RETURNS TABLE(document_id bigint, title text, source_type text, snippet text, created_at timestamp with time zone, match_count integer, matched_edges jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'maludb_core', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
    v_scopes  text[];
    v_ceiling integer;
    v_subject_like text[];
    v_verb_like    text := NULLIF(btrim(COALESCE(p_verb_like, '')), '');
    v_verb_exact   text := NULLIF(btrim(COALESCE(p_verb_exact, '')), '');
    v_source_type  text := COALESCE(NULLIF(btrim(COALESCE(p_source_type, '')), ''), 'note');
    v_limit        integer := LEAST(GREATEST(COALESCE(p_limit, 20), 1), 200);
    v_offset       integer := GREATEST(COALESCE(p_offset, 0), 0);
    v_has_subject  boolean;
    v_has_verb     boolean;
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);
    v_scopes  := maludb_core._principal_scopes_for_schema(p_schema, 'read');
    v_ceiling := maludb_core._principal_ceiling_for_schema(p_schema);

    SELECT array_agg(pat) INTO v_subject_like
      FROM (SELECT NULLIF(btrim(p), '') AS pat
              FROM unnest(COALESCE(p_subject_like, ARRAY[]::text[])) AS p) t
     WHERE pat IS NOT NULL;
    v_has_subject := v_subject_like IS NOT NULL AND cardinality(v_subject_like) > 0;
    v_has_verb    := v_verb_exact IS NOT NULL OR v_verb_like IS NOT NULL;

    IF NOT v_has_subject AND NOT v_has_verb THEN
        RAISE EXCEPTION 'note_search: at least one of subject_like, verb_like, verb_exact is required'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    RETURN QUERY
    WITH matched_verbs AS (
        -- exact wins over like: when both are supplied only the exact
        -- branch runs (documented contract).
        SELECT v.verb_id
          FROM maludb_core.malu$svpor_verb v
         WHERE v.owner_schema = p_schema
           AND CASE
               WHEN v_verb_exact IS NOT NULL THEN
                    lower(v.canonical_name) = lower(v_verb_exact)
                 OR EXISTS (SELECT 1 FROM unnest(v.aliases) a
                             WHERE lower(a) = lower(v_verb_exact))
               ELSE
                    v.canonical_name ILIKE '%' || v_verb_like || '%'
                 OR v_verb_like ILIKE '%' || v.canonical_name || '%'
                 OR EXISTS (SELECT 1 FROM unnest(v.aliases) a
                             WHERE a ILIKE '%' || v_verb_like || '%'
                                OR v_verb_like ILIKE '%' || a || '%')
               END
    ),
    matched_subjects AS (
        SELECT s.subject_id
          FROM maludb_core.malu$svpor_subject s
         WHERE s.owner_schema = p_schema
           AND EXISTS (SELECT 1 FROM unnest(v_subject_like) pat
                        WHERE s.canonical_name ILIKE '%' || pat || '%'
                           OR EXISTS (SELECT 1 FROM unnest(s.aliases) a
                                       WHERE a ILIKE '%' || pat || '%'))
    ),
    stmts AS (
        SELECT st.statement_id
          FROM maludb_core.malu$svpor_statement st
         WHERE st.owner_schema = p_schema
           AND (v_scopes IS NULL OR COALESCE(st.scope, 'default') = ANY (v_scopes))
           AND (NOT v_has_verb
                OR st.verb_id IN (SELECT mv.verb_id FROM matched_verbs mv))
           AND (NOT v_has_subject
                OR (st.subject_kind = 'subject'
                    AND st.subject_id IN (SELECT ms.subject_id FROM matched_subjects ms))
                OR (st.object_kind = 'subject'
                    AND st.object_id IN (SELECT ms.subject_id FROM matched_subjects ms)))
    ),
    doc_links AS (
        -- both statement->document rails; a statement linked over both
        -- collapses to one row (min() prefers 'statement_endpoint').
        SELECT l.doc_id, l.statement_id, min(l.match_via) AS match_via
          FROM (
            SELECT vc.document_id AS doc_id, s.statement_id,
                   'vector_chunk'::text AS match_via
              FROM stmts s
              JOIN maludb_core.malu$vector_chunk vc ON vc.statement_id = s.statement_id
             WHERE vc.document_id IS NOT NULL
            UNION ALL
            SELECT CASE WHEN st.subject_kind = 'document' THEN st.subject_id
                        ELSE st.object_id END,
                   st.statement_id,
                   'statement_endpoint'::text
              FROM stmts s
              JOIN maludb_core.malu$svpor_statement st ON st.statement_id = s.statement_id
             WHERE st.owner_schema = p_schema
               AND (st.subject_kind = 'document' OR st.object_kind = 'document')
          ) l
         GROUP BY l.doc_id, l.statement_id
    ),
    edge_detail AS (
        SELECT dl.doc_id, dl.statement_id, dl.match_via,
               st.confidence,
               CASE st.subject_kind
                    WHEN 'subject'  THEN subj_s.canonical_name
                    WHEN 'document' THEN 'document:' || st.subject_id
                    ELSE st.subject_kind || ':' || st.subject_id END AS subject_name,
               vb.canonical_name AS verb_name,
               CASE st.object_kind
                    WHEN 'subject'  THEN obj_s.canonical_name
                    WHEN 'document' THEN 'document:' || st.object_id
                    ELSE st.object_kind || ':' || st.object_id END AS object_name,
               CASE WHEN NOT v_has_subject THEN NULL
                    WHEN st.subject_kind = 'subject'
                     AND st.subject_id IN (SELECT ms.subject_id FROM matched_subjects ms)
                    THEN 'subject' ELSE 'object' END AS matched_endpoint
          FROM doc_links dl
          JOIN maludb_core.malu$svpor_statement st
            ON st.statement_id = dl.statement_id AND st.owner_schema = p_schema
          JOIN maludb_core.malu$svpor_verb vb
            ON vb.verb_id = st.verb_id AND vb.owner_schema = p_schema
          LEFT JOIN maludb_core.malu$svpor_subject subj_s
            ON st.subject_kind = 'subject' AND subj_s.subject_id = st.subject_id
           AND subj_s.owner_schema = p_schema
          LEFT JOIN maludb_core.malu$svpor_subject obj_s
            ON st.object_kind = 'subject' AND obj_s.subject_id = st.object_id
           AND obj_s.owner_schema = p_schema
    )
    SELECT d.document_id,
           d.title,
           d.source_type,
           left(sp.content_text, 240) AS snippet,
           d.created_at,
           count(DISTINCT ed.statement_id)::integer AS match_count,
           jsonb_agg(DISTINCT jsonb_strip_nulls(jsonb_build_object(
               'statement_id',     ed.statement_id,
               'subject_name',     ed.subject_name,
               'verb_name',        ed.verb_name,
               'object_name',      ed.object_name,
               'confidence',       ed.confidence,
               'match_via',        ed.match_via,
               'matched_endpoint', ed.matched_endpoint))) AS matched_edges
      FROM edge_detail ed
      JOIN maludb_core.malu$document d
        ON d.document_id = ed.doc_id AND d.owner_schema = p_schema
      LEFT JOIN maludb_core.malu$source_package sp
        ON sp.source_package_id = d.source_package_id AND sp.owner_schema = p_schema
     WHERE (p_all_sources OR d.source_type = v_source_type COLLATE "default")
       AND (v_scopes IS NULL
            OR (COALESCE(d.scope, 'default') = ANY (v_scopes)
                AND (sp.source_package_id IS NULL
                     OR maludb_core._sensitivity_rank(sp.sensitivity) <= v_ceiling)))
     GROUP BY d.document_id, d.title, d.source_type, sp.content_text, d.created_at
     ORDER BY d.created_at DESC, d.document_id DESC
     LIMIT v_limit OFFSET v_offset;
END;
$function$;


-- maludb_core._set_scope_for_schema(...): a claim, a fact or a statement (with its attributes) moves too
CREATE OR REPLACE FUNCTION maludb_core._set_scope_for_schema(
    p_schema name, p_object_kind text, p_object_id bigint, p_scope text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, maludb_core, pg_temp
AS $body$
DECLARE
    v_kind  text := lower(btrim(COALESCE(p_object_kind, '')));
    v_scope text := NULLIF(btrim(COALESCE(p_scope, '')), '');
    v_n     integer := 0;
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);
    -- the stamp trigger on each table refuses a principal without write on
    -- the old scope or the new one
    CASE v_kind
        WHEN 'document' THEN
            UPDATE maludb_core.malu$source_package sp SET scope = v_scope
              FROM maludb_core.malu$document d
             WHERE d.owner_schema = p_schema AND d.document_id = p_object_id
               AND sp.owner_schema = p_schema AND sp.source_package_id = d.source_package_id;
            UPDATE maludb_core.malu$document d SET scope = v_scope
             WHERE d.owner_schema = p_schema AND d.document_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'source_package' THEN
            UPDATE maludb_core.malu$source_package sp SET scope = v_scope
             WHERE sp.owner_schema = p_schema AND sp.source_package_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'memory' THEN
            UPDATE maludb_core.malu$memory m SET scope = v_scope
             WHERE m.owner_schema = p_schema AND m.memory_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'episode_object', 'episode' THEN
            UPDATE maludb_core.malu$episode_object e SET scope = v_scope
             WHERE e.owner_schema = p_schema AND e.episode_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'chat_session' THEN
            UPDATE maludb_core.malu$chat_session c SET scope = v_scope
             WHERE c.owner_schema = p_schema AND c.chat_session_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'pool' THEN
            UPDATE maludb_core.malu$active_memory_pool p SET scope = v_scope
             WHERE p.owner_schema = p_schema AND p.pool_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'claim' THEN
            UPDATE maludb_core.malu$claim c SET scope = v_scope
             WHERE c.owner_schema = p_schema AND c.claim_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'fact' THEN
            UPDATE maludb_core.malu$fact f SET scope = v_scope
             WHERE f.owner_schema = p_schema AND f.fact_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        WHEN 'statement', 'svpor_statement' THEN
            -- a statement's attributes move with it
            UPDATE maludb_core.malu$svpor_attribute a SET scope = v_scope
             WHERE a.owner_schema = p_schema AND a.target_kind = 'svpor_statement' AND a.target_id = p_object_id;
            UPDATE maludb_core.malu$svpor_statement s SET scope = v_scope
             WHERE s.owner_schema = p_schema AND s.statement_id = p_object_id;
            GET DIAGNOSTICS v_n = ROW_COUNT;
        ELSE
            RAISE EXCEPTION 'set_scope: unknown object kind %', p_object_kind
                USING ERRCODE = 'invalid_parameter_value';
    END CASE;
    RETURN v_n > 0;
END;
$body$;

-- ---------------------------------------------------------------------
-- 4. Tenant facades. enable_memory_schema() must be re-run for every tenant
--    after the upgrade; until then a tenant keeps its 0.106.0 views, which
--    go on working (and, being views over the policed tables, already hide
--    what the policies hide -- except maludb_claim / maludb_fact, which the
--    extension owns and which filter only once rebuilt).
-- ---------------------------------------------------------------------

CREATE FUNCTION maludb_core._enable_memory_schema_01070_facade(p_schema name)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, maludb_core, pg_temp
AS $body$
DECLARE
    v_count integer := 0;
BEGIN
    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);

    -- ---- the same columns as before, then principal_ref and scope ----

    -- owned by the extension, so the predicate lives in the view (as maludb_memory)
    PERFORM maludb_core._memory_schema_assert_object_slot(p_schema, 'maludb_claim', 'view');
    EXECUTE format($sql$
        CREATE OR REPLACE VIEW %I.maludb_claim AS
        SELECT claim_id, subject, verb, predicate, object_value, relationship,
               statement_text, statement_jsonb, source_package_id, source_locator,
               asserted_at, retracted_at, retraction_reason, sensitivity, created_at,
               principal_ref, scope
          FROM maludb_core.malu$claim
         WHERE owner_schema = %L
           AND (maludb_core.current_principal_ref() IS NULL
                OR (COALESCE(scope, 'default') = ANY ((SELECT maludb_core._principal_scopes_for_schema(%L::name, 'read'))::text[])
                    AND maludb_core._sensitivity_rank(sensitivity) <= (SELECT maludb_core._principal_ceiling_for_schema(%L::name))))
        WITH LOCAL CHECK OPTION
    $sql$, p_schema, p_schema, p_schema, p_schema);
    PERFORM maludb_core._memory_schema_record_object(p_schema, 'maludb_claim', 'view', 'Claims the session may read, with their scope.');
    v_count := v_count + 1;

    PERFORM maludb_core._memory_schema_assert_object_slot(p_schema, 'maludb_fact', 'view');
    EXECUTE format($sql$
        CREATE OR REPLACE VIEW %I.maludb_fact AS
        SELECT fact_id, subject, verb, predicate, object_value, relationship,
               statement_text, statement_jsonb, verification_scope, verification_method,
               verified_at, supersedes_fact_id, superseded_at, sensitivity, lifecycle_state, created_at,
               principal_ref, scope
          FROM maludb_core.malu$fact
         WHERE owner_schema = %L
           AND (maludb_core.current_principal_ref() IS NULL
                OR (COALESCE(scope, 'default') = ANY ((SELECT maludb_core._principal_scopes_for_schema(%L::name, 'read'))::text[])
                    AND maludb_core._sensitivity_rank(sensitivity) <= (SELECT maludb_core._principal_ceiling_for_schema(%L::name))))
        WITH LOCAL CHECK OPTION
    $sql$, p_schema, p_schema, p_schema, p_schema);
    PERFORM maludb_core._memory_schema_record_object(p_schema, 'maludb_fact', 'view', 'Facts the session may read, with their scope.');
    v_count := v_count + 1;

    -- security_invoker views: the row policy does the filtering
    PERFORM maludb_core._memory_schema_assert_object_slot(p_schema, 'maludb_svpor_statement', 'view');
    EXECUTE format($sql$
        CREATE OR REPLACE VIEW %I.maludb_svpor_statement WITH (security_invoker = true) AS
        SELECT statement_id, subject_kind, subject_id, verb_id, object_kind, object_id,
               predicate_id, valid_from, valid_to, confidence, provenance,
               source_package_id, metadata_jsonb, created_at,
               principal_ref, scope
          FROM maludb_core.malu$svpor_statement
         WHERE owner_schema = %L
        WITH LOCAL CHECK OPTION
    $sql$, p_schema, p_schema);
    PERFORM maludb_core._memory_schema_record_object(p_schema, 'maludb_svpor_statement', 'view', 'SVPOR statements the session may read, with their scope.');
    v_count := v_count + 1;

    PERFORM maludb_core._memory_schema_assert_object_slot(p_schema, 'maludb_svpor_attribute', 'view');
    EXECUTE format($sql$
        CREATE OR REPLACE VIEW %I.maludb_svpor_attribute WITH (security_invoker = true) AS
        SELECT attribute_id, target_kind, target_id, attr_name,
               value_timestamp, value_range, value_numeric, value_text, value_jsonb,
               unit, provenance, confidence, valid_from, valid_to, metadata_jsonb, created_at,
               ref_source, ref_entity, ref_key,
               principal_ref, scope
          FROM maludb_core.malu$svpor_attribute
         WHERE owner_schema = %L
        WITH LOCAL CHECK OPTION
    $sql$, p_schema, p_schema);
    PERFORM maludb_core._memory_schema_record_object(p_schema, 'maludb_svpor_attribute', 'view', 'SVPOR attributes the session may read, with their scope.');
    v_count := v_count + 1;

    RETURN v_count;
END;
$body$;

REVOKE ALL ON FUNCTION maludb_core._enable_memory_schema_01070_facade(name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION maludb_core._enable_memory_schema_01070_facade(name)
    TO maludb_memory_admin, maludb_memory_executor, maludb_user, maludb_admin;

CREATE OR REPLACE FUNCTION maludb_core.enable_memory_schema(p_schema name DEFAULT current_schema())
RETURNS TABLE(schema_name name, enabled_version text, object_count integer)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, maludb_core, pg_temp
AS $body$
DECLARE
    v_enabled_version text := maludb_core.maludb_core_version();
    v_count integer := 0;
    v_view  name;
BEGIN
    IF p_schema IS NULL THEN
        p_schema := current_schema();
    END IF;

    PERFORM maludb_core._memory_schema_assert_manageable(p_schema);

    FOREACH v_view IN ARRAY ARRAY['maludb_subject','maludb_memory','maludb_skill','maludb_document','maludb_svpor_attribute','maludb_episode','maludb_episode_with_attributes','maludb_subject_type',
                                 -- 0.106.0 appends columns to these; an older builder cannot REPLACE the longer view
                                 'maludb_source_package','maludb_chat_session','maludb_memory_pool','maludb_pool_presence',
                                 -- 0.107.0 likewise
                                 'maludb_claim','maludb_fact','maludb_svpor_statement']::name[]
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
$body$;

REVOKE ALL ON FUNCTION maludb_core.enable_memory_schema(name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION maludb_core.enable_memory_schema(name)
    TO maludb_memory_admin, maludb_memory_executor, maludb_user, maludb_admin;

-- ---------------------------------------------------------------------
-- 5. Version.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION maludb_core.maludb_core_version() RETURNS text
    LANGUAGE SQL IMMUTABLE PARALLEL SAFE
    AS $body$ SELECT '0.107.0'::text $body$;
