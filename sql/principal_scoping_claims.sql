\set ECHO all
\set VERBOSITY terse
\pset format unaligned
SET client_min_messages = WARNING;

CREATE EXTENSION IF NOT EXISTS maludb_core CASCADE;
SET search_path TO maludb_core, public;

-- =====================================================================
-- principal_scoping_claims -- 0.107.0
--
-- The 0.106.0 principal / scope model reaches claims, facts, SVPOR
-- statements and their attributes:
--   * a principal with scope dept:3 sees a dept:3 claim, fact, statement and
--     attribute, and not a dept:9 one -- through the tenant views, through
--     text_search / execute_retrieval (which run as the caller) and through
--     maludb_note_search (a SECURITY DEFINER worker that filters itself);
--   * a row written before 0.107.0 (NULL scope) reads as 'default': a
--     principal granted 'default' sees it, one without does not;
--   * the sensitivity ceiling hides a restricted claim;
--   * register_claim / register_fact take p_scope; without it a principal's
--     claim lands in its home scope, stamped with its name;
--   * memory_ingest_edge, memory_ingest_extraction and graph_import stamp
--     the statements and attributes they create with their namespace;
--   * maludb_set_scope moves a claim, a fact or a statement;
--   * an unknown principal reads nothing; no principal = unrestricted.
-- =====================================================================

DO $body$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'mbpc_user') THEN
        RAISE EXCEPTION 'Refusing to start principal_scoping_claims test: role mbpc_user already exists';
    END IF;
END;
$body$;

CREATE ROLE mbpc_user NOLOGIN;
GRANT maludb_memory_executor TO mbpc_user;
GRANT USAGE ON SCHEMA maludb_core TO mbpc_user;
GRANT mbpc_user TO CURRENT_USER;
CREATE SCHEMA mbpc AUTHORIZATION mbpc_user;

SET ROLE mbpc_user;
SET search_path TO mbpc, maludb_core, public;
SELECT object_count FROM maludb_core.enable_memory_schema('mbpc');

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- 1. The tenant itself (no principal) sets the scene.
-- ---------------------------------------------------------------------
SELECT maludb_principal_upsert('agent:44', 'agent', 'Sasha', 'agent:44') > 0 AS sasha;
SELECT maludb_principal_upsert('member:1', 'human', 'Owner', 'member:1', 'restricted') > 0 AS owner;
SELECT maludb_principal_grant_scope('agent:44', 'dept:3', 'write') > 0 AS sasha_writes_dept3;
SELECT maludb_principal_grant_scope('member:1', 'dept:3', 'write') > 0 AS owner_writes_dept3;
SELECT maludb_principal_grant_scope('member:1', 'default', 'write') > 0 AS owner_writes_default;

-- claims and facts: an explicit scope, or none (NULL = 'default', as before 0.107.0)
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_object_value => 'Accounting',
                      p_statement_text => 'Northwind pays Accounting by wire.', p_scope => 'dept:3') AS claim_d3 \gset
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_object_value => 'Sales',
                      p_statement_text => 'Northwind pays Sales a commission.', p_scope => 'dept:9') AS claim_d9 \gset
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_object_value => 'rebate',
                      p_statement_text => 'Northwind pays a private rebate.', p_sensitivity => 'restricted', p_scope => 'dept:3') AS claim_d3r \gset
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_object_value => 'on time',
                      p_statement_text => 'Northwind pays on time.') AS claim_legacy \gset
SELECT register_fact(ARRAY[:claim_d3], p_subject => 'Northwind', p_verb => 'pays', p_predicate => 'Accounting',
                     p_statement_text => 'Verified: Northwind pays Accounting by wire.', p_scope => 'dept:3') AS fact_d3 \gset
SELECT register_fact(ARRAY[:claim_d9], p_subject => 'Northwind', p_verb => 'pays', p_predicate => 'Sales',
                     p_statement_text => 'Verified: Northwind pays Sales a commission.', p_scope => 'dept:9') AS fact_d9 \gset
SELECT register_fact(ARRAY[:claim_legacy], p_subject => 'Northwind', p_verb => 'pays', p_predicate => 'on time',
                     p_statement_text => 'Verified: Northwind pays on time.') AS fact_legacy \gset

SELECT statement_text, scope, principal_ref, sensitivity FROM maludb_claim ORDER BY claim_id;
SELECT statement_text, scope, principal_ref FROM maludb_fact ORDER BY fact_id;

-- statements: an embedded edge per namespace, each with one attribute
CREATE FUNCTION mbpc.remember(p_title text, p_text text, p_subject text, p_namespace text, p_vec text) RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE
    v_doc bigint;
BEGIN
    v_doc := mbpc.maludb_upload_document(p_title, p_text, 'note');
    RETURN mbpc.maludb_memory_ingest_edge(
        p_source_kind => 'document', p_source_id => v_doc,
        p_subject_text => p_subject, p_verb_text => 'pays',
        p_predicate => '[{"attr_name": "method", "value_text": "wire"}]'::jsonb,
        p_embedding => p_vec::maludb_core.malu_vector, p_embedding_model => 'test-model',
        p_source_span => p_text, p_namespace => p_namespace, p_document_id => v_doc);
END;
$fn$;

SELECT mbpc.remember('dept3 note',  'Northwind pays Accounting by wire.',  'Accounting', 'dept:3',  '[0.9, 0.1, 0]') AS stmt_d3 \gset
SELECT mbpc.remember('dept9 note',  'Northwind pays Sales a commission.', 'Sales',      'dept:9',  '[0.7, 0.3, 0]') AS stmt_d9 \gset
SELECT mbpc.remember('legacy note', 'Northwind pays on time.',            'Treasury',   'default', '[0.6, 0.4, 0]') AS stmt_legacy \gset

-- one-call extraction in dept:3: its statements and their attributes land there
SELECT maludb_memory_ingest_extraction($json$
{
  "document": {"title": "Quarter close", "content_text": "Accounting closed Q3 with Northwind paid in full."},
  "subjects": [{"key": "nw", "name": "Northwind", "type": "concept"}],
  "edges": [{"subject": "$source", "verb": "settles", "object": "nw",
             "attributes": [{"attr_name": "quarter", "value_text": "Q3"}]}]
}
$json$::jsonb, p_namespace => 'dept:3') -> 'created' ->> 'edges' AS extraction_edges;

-- a graph import in a namespace of its own
SELECT maludb_graph_import('repo-x', $json$
{
  "nodes": [{"id": "a.rs::f", "label": "f()", "file_type": "code"}, {"id": "a.rs::g", "label": "g()", "file_type": "code"}],
  "links": [{"source": "a.rs::f", "target": "a.rs::g", "relation": "calls", "confidence": "EXTRACTED"}]
}
$json$::jsonb, '{"provenance": "regress"}'::jsonb) -> 'edges' AS graph_edges;

-- what the tenant wrote, with its scope
SELECT s.statement_id IN (:stmt_d3, :stmt_d9, :stmt_legacy) AS from_remember, s.subject_kind, v.canonical_name AS verb, s.scope, s.principal_ref
  FROM maludb_svpor_statement s JOIN maludb_verb v USING (verb_id)
 ORDER BY s.statement_id;
SELECT a.target_id = :stmt_d3 AS on_d3, a.target_id = :stmt_d9 AS on_d9, a.attr_name, a.scope
  FROM maludb_svpor_attribute a
 WHERE a.target_kind = 'svpor_statement'
 ORDER BY a.target_id, a.attr_name;

-- unrestricted: everything
SELECT (SELECT count(*) FROM maludb_claim) AS claims, (SELECT count(*) FROM maludb_fact) AS facts,
       (SELECT count(*) FROM maludb_svpor_statement) AS statements,
       (SELECT count(*) FROM maludb_svpor_attribute WHERE target_kind = 'svpor_statement') AS attributes;
SELECT object_type, snippet FROM maludb_core.text_search('Northwind pays', ARRAY['claim', 'fact']) ORDER BY 1, object_id;

-- ---------------------------------------------------------------------
-- 2. Sasha: dept:3 (write) and her own scope; ceiling 'internal'.
-- ---------------------------------------------------------------------
SET maludb_core.principal_ref = 'agent:44';
SELECT maludb_principal_whoami() -> 'read_scopes' AS sasha_reads;

SELECT statement_text, scope FROM maludb_claim ORDER BY claim_id;      -- no dept:9, no legacy, no restricted
SELECT statement_text, scope FROM maludb_fact ORDER BY fact_id;
SELECT count(*) AS fact_claims FROM maludb_core.malu$fact_claim;         -- the junction follows the fact
SELECT s.statement_id = :stmt_d3 AS is_d3, v.canonical_name AS verb, s.scope
  FROM maludb_svpor_statement s JOIN maludb_verb v USING (verb_id) ORDER BY s.statement_id;
SELECT a.target_id = :stmt_d3 AS on_d3, a.attr_name, a.scope
  FROM maludb_svpor_attribute a WHERE a.target_kind = 'svpor_statement' ORDER BY a.target_id, a.attr_name;

-- the retrieval entry points run as the caller: the policies apply
SELECT object_type, snippet FROM maludb_core.text_search('Northwind pays', ARRAY['claim', 'fact']) ORDER BY 1, object_id;
SELECT object_type, snippet FROM maludb_core.execute_retrieval(
           ROW('Northwind pays', ARRAY['claim', 'fact'], NULL, NULL, NULL, NULL)::maludb_core.malu$retrieval_envelope_t)
 ORDER BY 1, object_id;
-- note_search: the dept:9 and legacy edges do not match
SELECT title FROM maludb_note_search(p_verb_exact => 'pays', p_all_sources => true) ORDER BY 1;

-- her own claim lands in her home scope, stamped with her name whatever she claims
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_statement_text => 'Northwind pays late in August.') AS claim_own \gset
SELECT statement_text, scope, principal_ref FROM maludb_claim WHERE claim_id = :claim_own;
INSERT INTO maludb_claim (subject, verb, statement_text, principal_ref) VALUES ('Northwind', 'pays', 'Northwind pays in euros.', 'member:1');
SELECT statement_text, scope, principal_ref FROM maludb_claim WHERE statement_text = 'Northwind pays in euros.';
-- write access on dept:3 is enough for a claim, a fact and an edge there
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_statement_text => 'Northwind pays Accounting quarterly.', p_scope => 'dept:3') AS claim_sasha_d3 \gset
SELECT register_fact(ARRAY[:claim_sasha_d3], p_subject => 'Northwind', p_verb => 'pays', p_predicate => 'quarterly',
                     p_statement_text => 'Verified quarterly.', p_scope => 'dept:3') > 0 AS fact_sasha_d3;
SELECT mbpc.remember('sasha dept3 note', 'Northwind pays Accounting quarterly.', 'Accounting', 'dept:3', '[0.3, 0.7, 0]') AS stmt_sasha_d3 \gset
SELECT scope, principal_ref FROM maludb_svpor_statement WHERE statement_id = :stmt_sasha_d3;
SELECT scope, principal_ref FROM maludb_svpor_attribute WHERE target_kind = 'svpor_statement' AND target_id = :stmt_sasha_d3;
-- re-asserting the tenant's dept:3 edge keeps its scope and its author
SELECT mbpc.maludb_memory_ingest_edge(p_source_kind => 'document',
           p_source_id => (SELECT subject_id FROM maludb_svpor_statement WHERE statement_id = :stmt_d3),
           p_subject_text => 'Accounting', p_verb_text => 'pays', p_namespace => 'dept:3', p_confidence => 0.9) = :stmt_d3 AS same_edge;
SELECT scope, principal_ref, confidence FROM maludb_svpor_statement WHERE statement_id = :stmt_d3;

\set ON_ERROR_STOP off
-- a scope she does not hold
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_statement_text => 'sneaky', p_scope => 'dept:9');
SELECT register_fact(NULL, p_subject => 'Northwind', p_verb => 'pays', p_predicate => 'sneaky', p_statement_text => 'sneaky', p_scope => 'default');
SELECT mbpc.remember('sneaky', 'Northwind pays Sasha.', 'Sales', 'dept:9', '[0.5, 0.5, 0]');
SELECT maludb_memory_ingest_extraction('{"document": {"title": "x", "content_text": "y"}}'::jsonb, p_namespace => 'dept:9');
SELECT maludb_graph_import('repo-x', '{"nodes": [{"id": "n", "label": "n"}], "links": []}'::jsonb);
SELECT maludb_set_scope('claim', :claim_d3, 'dept:9');
-- rows she cannot see she cannot touch either
WITH u AS (UPDATE maludb_claim SET retracted_at = now() WHERE claim_id = :claim_d9 RETURNING 1) SELECT count(*) AS retracted FROM u;
WITH d AS (DELETE FROM maludb_svpor_statement WHERE statement_id = :stmt_legacy RETURNING 1) SELECT count(*) AS deleted FROM d;
\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- 3. The owner: a higher ceiling, and 'default' -- legacy rows read as 'default'.
-- ---------------------------------------------------------------------
SET maludb_core.principal_ref = 'member:1';
SELECT statement_text, scope FROM maludb_claim ORDER BY claim_id;      -- dept:3 incl. restricted, legacy; no dept:9, no agent:44
SELECT statement_text, scope FROM maludb_fact ORDER BY fact_id;
SELECT s.statement_id IN (:stmt_d3, :stmt_legacy, :stmt_sasha_d3) AS known, v.canonical_name AS verb, s.scope
  FROM maludb_svpor_statement s JOIN maludb_verb v USING (verb_id) ORDER BY s.statement_id;
SELECT object_type, snippet FROM maludb_core.text_search('Northwind pays', ARRAY['claim', 'fact']) ORDER BY 1, object_id;

-- moving things: a claim, a fact, a statement (with its attributes)
SELECT maludb_set_scope('claim', :claim_legacy, 'dept:3') AS claim_moved,
       maludb_set_scope('fact', :fact_legacy, 'dept:3') AS fact_moved,
       maludb_set_scope('statement', :stmt_legacy, 'dept:3') AS statement_moved;
SELECT scope FROM maludb_svpor_attribute WHERE target_kind = 'svpor_statement' AND target_id = :stmt_legacy;
SET maludb_core.principal_ref = 'agent:44';
SELECT statement_text, scope FROM maludb_claim WHERE claim_id = :claim_legacy;
SELECT statement_text, scope FROM maludb_fact WHERE fact_id = :fact_legacy;
SELECT scope FROM maludb_svpor_statement WHERE statement_id = :stmt_legacy;

-- ---------------------------------------------------------------------
-- 4. An unknown principal reads nothing; no principal reads everything.
-- ---------------------------------------------------------------------
SET maludb_core.principal_ref = 'agent:404';
SELECT (SELECT count(*) FROM maludb_claim) AS claims, (SELECT count(*) FROM maludb_fact) AS facts,
       (SELECT count(*) FROM maludb_svpor_statement) AS statements,
       (SELECT count(*) FROM maludb_svpor_attribute) AS attributes,
       (SELECT count(*) FROM maludb_core.text_search('Northwind pays', ARRAY['claim', 'fact'])) AS hits;
RESET maludb_core.principal_ref;
SELECT (SELECT count(*) FROM maludb_claim) AS claims, (SELECT count(*) FROM maludb_fact) AS facts,
       (SELECT count(*) FROM maludb_svpor_statement) AS statements,
       (SELECT count(*) FROM maludb_svpor_attribute WHERE target_kind = 'svpor_statement') AS attributes;

-- ---------------------------------------------------------------------
-- Teardown.
-- ---------------------------------------------------------------------
RESET ROLE;
SET search_path TO maludb_core, public;
DO $body$
DECLARE
    v_table text;
BEGIN
    DELETE FROM maludb_core."malu$vector_chunk"
     WHERE compartment_id IN (SELECT compartment_id FROM maludb_core."malu$vector_compartment" WHERE owner_schema = 'mbpc');
    DELETE FROM maludb_core."malu$fact_claim"
     WHERE fact_id IN (SELECT fact_id FROM maludb_core."malu$fact" WHERE owner_schema = 'mbpc');
    FOREACH v_table IN ARRAY ARRAY[
        'malu$vector_compartment', 'malu$vector_subject', 'malu$vector_verb',
        'malu$object_embedding', 'malu$embedding_dirty', 'malu$semantic_edge',
        'malu$community_membership', 'malu$community',
        'malu$svpor_attribute', 'malu$svpor_statement',
        'malu$fact', 'malu$claim',
        'malu$document', 'malu$episode_object', 'malu$source_package',
        'malu$svpor_subject', 'malu$svpor_verb',
        'malu$principal_scope', 'malu$principal',
        'malu$enabled_schema_object', 'malu$enabled_schema']
    LOOP
        EXECUTE format('DELETE FROM maludb_core.%I WHERE %s = $1', v_table,
                       CASE WHEN v_table LIKE 'malu$enabled%' THEN 'schema_name' ELSE 'owner_schema' END)
        USING 'mbpc'::name;
    END LOOP;
END;
$body$;
DROP SCHEMA IF EXISTS mbpc CASCADE;
DROP OWNED BY mbpc_user;
DROP ROLE mbpc_user;
