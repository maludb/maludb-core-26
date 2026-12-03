\set ECHO all
\set VERBOSITY terse
\pset format unaligned
SET client_min_messages = WARNING;

CREATE EXTENSION IF NOT EXISTS maludb_core CASCADE;
SET search_path TO maludb_core, public;

-- =====================================================================
-- security_01071 -- 0.107.1
--
--   1. vector_search_by_tags applies the principal's sensitivity ceiling;
--   2. semantic_search checks claims (and the other kinds 0.107.0 scoped)
--      for a bound principal, instead of answering `true`;
--   3. a tenant's LLM requests and responses are not readable from another
--      tenant's schema, whatever the account;
--   4. jwt_verify works for the roles it is granted to; an auditor reads
--      the key list without the secret of a symmetric key;
--   5. enable_memory_schema refuses to drop what a tenant built on the
--      facade views.
-- =====================================================================

DO $body$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname IN ('s71_user', 's71_other', 's71_auditor')) THEN
        RAISE EXCEPTION 'Refusing to start security_01071 test: its roles already exist';
    END IF;
END;
$body$;

CREATE ROLE s71_user NOLOGIN;
CREATE ROLE s71_other NOLOGIN;
CREATE ROLE s71_auditor NOLOGIN;
GRANT maludb_memory_executor, maludb_llm_executor TO s71_user, s71_other;
GRANT maludb_memory_auditor TO s71_auditor;
GRANT USAGE ON SCHEMA maludb_core TO s71_user, s71_other, s71_auditor;
GRANT s71_user, s71_other, s71_auditor TO CURRENT_USER;
CREATE SCHEMA s71 AUTHORIZATION s71_user;
CREATE SCHEMA s71o AUTHORIZATION s71_other;

SET ROLE s71_user;
SET search_path TO s71, maludb_core, public;
SELECT object_count > 0 AS enabled FROM maludb_core.enable_memory_schema('s71');

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- 1. vector_search_by_tags and the sensitivity ceiling.
-- ---------------------------------------------------------------------
SELECT maludb_principal_upsert('agent:44', 'agent', 'Sasha', 'agent:44') > 0 AS sasha;
SELECT maludb_principal_grant_scope('agent:44', 'dept:3', 'read') > 0 AS sasha_reads_dept3;

CREATE FUNCTION s71.remember(p_title text, p_text text, p_namespace text, p_vec text) RETURNS bigint
LANGUAGE plpgsql AS $fn$
DECLARE
    v_doc bigint;
BEGIN
    v_doc := s71.maludb_upload_document(p_title, p_text, 'note');
    PERFORM s71.maludb_memory_ingest_edge(
        p_source_kind => 'document', p_source_id => v_doc,
        p_subject_text => 'Northwind', p_verb_text => 'pays',
        p_embedding => p_vec::maludb_core.malu_vector, p_embedding_model => 'test-model',
        p_source_span => p_text, p_namespace => p_namespace, p_document_id => v_doc);
    RETURN v_doc;
END;
$fn$;

SELECT s71.remember('dept3 fact',   'Northwind pays Accounting by wire.', 'dept:3', '[0.9, 0.1, 0]') > 0 AS doc_plain;
SELECT s71.remember('dept3 secret', 'Northwind pays a private rebate.',   'dept:3', '[1, 0, 0]') AS doc_secret \gset
UPDATE maludb_source_package SET sensitivity = 'restricted'
 WHERE source_package_id = (SELECT source_package_id FROM maludb_document WHERE document_id = :doc_secret);

-- the tenant itself: both, the secret one ranked first
SELECT source_text, rank_no FROM maludb_vector_search('dept:3', 'Northwind', NULL, '[1, 0, 0]'::malu_vector) ORDER BY rank_no;
-- Sasha (ceiling 'internal'): the restricted source is left out, and the
-- one she may read is ranked first
SET maludb_core.principal_ref = 'agent:44';
SELECT source_text, rank_no FROM maludb_vector_search('dept:3', 'Northwind', NULL, '[1, 0, 0]'::malu_vector) ORDER BY rank_no;
SELECT source_text FROM maludb_memory_search('[1, 0, 0]'::malu_vector, 'Northwind', NULL, 'dept:3') ORDER BY rank_no;
RESET maludb_core.principal_ref;

-- ---------------------------------------------------------------------
-- 2. semantic_search and claims.
-- ---------------------------------------------------------------------
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_object_value => 'Accounting',
                      p_statement_text => 'Northwind pays Accounting by wire.', p_scope => 'dept:3') AS claim_d3 \gset
SELECT register_claim(p_subject => 'Northwind', p_verb => 'pays', p_object_value => 'Sales',
                      p_statement_text => 'Northwind pays Sales a commission.', p_scope => 'dept:9') AS claim_d9 \gset
SELECT maludb_register_object_embedding('claim', :claim_d3, '\x0000803f0000000000000000'::bytea, 3, 'test-space') > 0 AS d3_embedded;
SELECT maludb_register_object_embedding('claim', :claim_d9, '\x0000803f0000000000000000'::bytea, 3, 'test-space') > 0 AS d9_embedded;

SELECT count(*) AS tenant_sees FROM maludb_semantic_search('\x0000803f0000000000000000'::bytea, ARRAY['claim'], 10, 'test-space');
SET maludb_core.principal_ref = 'agent:44';
SELECT count(*) AS sasha_sees, bool_and(object_id = :claim_d3) AS only_dept3
  FROM maludb_semantic_search('\x0000803f0000000000000000'::bytea, ARRAY['claim'], 10, 'test-space');
-- an unknown principal sees none
SET maludb_core.principal_ref = 'agent:404';
SELECT count(*) AS stranger_sees FROM maludb_semantic_search('\x0000803f0000000000000000'::bytea, ARRAY['claim'], 10, 'test-space');
RESET maludb_core.principal_ref;

-- ---------------------------------------------------------------------
-- 3. LLM requests and responses across tenants. Three requests without an
--    account -- one for each tenant schema and one in the shared space --
--    written past the foreign keys (no provider or alias is needed to test
--    a row policy).
-- ---------------------------------------------------------------------
RESET ROLE;
SET search_path TO maludb_core, public;
SET session_replication_role = replica;
INSERT INTO malu$model_request (alias_id, rendered_prompt, prompt_hash, owner_schema)
VALUES (-71, 's71 test: tenant s71 prompt',   's71-a', 's71'),
       (-71, 's71 test: tenant s71o prompt',  's71-b', 's71o'),
       (-71, 's71 test: shared prompt',       's71-c', 'maludb_core');
INSERT INTO malu$model_response (request_id, status, adapter_name)
SELECT request_id, 'succeeded', 's71-test' FROM malu$model_request WHERE alias_id = -71;
SET session_replication_role = DEFAULT;

SET ROLE s71_user;
SET search_path TO s71, maludb_core, public;
SELECT rendered_prompt FROM maludb_core.malu$model_request WHERE alias_id = -71 ORDER BY 1;
SELECT count(*) AS responses FROM maludb_core.malu$model_response WHERE adapter_name = 's71-test';
-- pointing the search path at the other tenant's schema does not help: the
-- role has no right to use it, so current_schema() skips it
SET search_path TO s71o, s71, maludb_core, public;
SELECT rendered_prompt FROM maludb_core.malu$model_request WHERE alias_id = -71 ORDER BY 1;

RESET ROLE;
SET ROLE s71_other;
SET search_path TO s71o, maludb_core, public;
SELECT rendered_prompt FROM maludb_core.malu$model_request WHERE alias_id = -71 ORDER BY 1;
SELECT count(*) AS responses FROM maludb_core.malu$model_response WHERE adapter_name = 's71-test';
\set ON_ERROR_STOP off
-- nor can a tenant write a request into another tenant's schema
INSERT INTO maludb_core.malu$model_request (alias_id, rendered_prompt, prompt_hash, owner_schema)
VALUES (-71, 's71 test: forged', 's71-d', 's71');
\set ON_ERROR_STOP on

RESET ROLE;
SET search_path TO maludb_core, public;
SET session_replication_role = replica;
DELETE FROM malu$model_response WHERE adapter_name = 's71-test';
DELETE FROM malu$model_request WHERE alias_id = -71;
SET session_replication_role = DEFAULT;

-- ---------------------------------------------------------------------
-- 4. JWT signing keys.
-- ---------------------------------------------------------------------
INSERT INTO malu$jwt_signing_key(kid, kty, alg, public_jwk)
VALUES ('hs256-s71', 'oct', 'HS256',
        jsonb_build_object('k', translate(encode(convert_to('s71-test-key', 'UTF8'), 'base64'), E'+/=\n', '-_')));

WITH j AS (
    SELECT translate(encode(convert_to('{"alg":"HS256","kid":"hs256-s71","typ":"JWT"}', 'UTF8'), 'base64'), E'+/=\n', '-_') AS h,
           translate(encode(convert_to('{"account_id":"71","role_name":"agent"}', 'UTF8'), 'base64'), E'+/=\n', '-_') AS p
)
SELECT h || '.' || p || '.' ||
       translate(encode(maludb_hmac_sha256(convert_to('s71-test-key', 'UTF8'), (h || '.' || p)::bytea), 'base64'), E'+/=\n', '-_') AS jwt
  FROM j \gset

-- an executor verifies a token (it could not: the key table shows it no rows)
SET ROLE s71_user;
SELECT account_id, role_name FROM maludb_core.jwt_verify(:'jwt');
\set ON_ERROR_STOP off
SELECT count(*) FROM maludb_core.malu$jwt_signing_key;
SELECT count(*) FROM maludb_core.malu_jwt_signing_key_public;
\set ON_ERROR_STOP on
RESET ROLE;

-- an auditor: the list, not the secret
SET ROLE s71_auditor;
SELECT kid, kty, alg, public_jwk IS NULL AS no_secret, secret_withheld, enabled
  FROM maludb_core.malu_jwt_signing_key_public WHERE kid = 'hs256-s71';
\set ON_ERROR_STOP off
SELECT public_jwk FROM maludb_core.malu$jwt_signing_key WHERE kid = 'hs256-s71';
\set ON_ERROR_STOP on
RESET ROLE;
DELETE FROM malu$jwt_signing_key WHERE kid = 'hs256-s71';

-- ---------------------------------------------------------------------
-- 5. enable_memory_schema and what the tenant built on the facades.
-- ---------------------------------------------------------------------
SET ROLE s71_user;
SET search_path TO s71, maludb_core, public;
-- a plain re-run is still fine
SELECT object_count > 0 AS refreshed FROM maludb_core.enable_memory_schema('s71');

CREATE VIEW s71.my_report AS SELECT document_id, title FROM s71.maludb_document;
CREATE VIEW s71.my_report_summary AS SELECT count(*) AS n FROM s71.my_report;
CREATE MATERIALIZED VIEW s71.my_snapshot AS SELECT subject_id FROM s71.maludb_subject;

\set ON_ERROR_STOP off
SELECT object_count FROM maludb_core.enable_memory_schema('s71');
\set ON_ERROR_STOP on
-- refused: all three are still there, and so are the facades
SELECT count(*) AS still_there FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = 's71' AND c.relname IN ('my_report', 'my_report_summary', 'my_snapshot');
SELECT n FROM s71.my_report_summary;

-- said out loud, the old behaviour
SET maludb_core.enable_schema_drop_dependents = on;
SELECT object_count > 0 AS refreshed_dropping FROM maludb_core.enable_memory_schema('s71');
RESET maludb_core.enable_schema_drop_dependents;
SELECT count(*) AS left_over FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = 's71' AND c.relname IN ('my_report', 'my_report_summary', 'my_snapshot');

-- a view on a facade that is NOT rebuilt by dropping is never in the way
CREATE VIEW s71.my_verbs AS SELECT * FROM s71.maludb_verb;
SELECT object_count > 0 AS refreshed_with_harmless_view FROM maludb_core.enable_memory_schema('s71');
SELECT count(*) >= 0 AS my_verbs_survives FROM s71.my_verbs;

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
     WHERE compartment_id IN (SELECT compartment_id FROM maludb_core."malu$vector_compartment" WHERE owner_schema = 's71');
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
        USING 's71'::name;
    END LOOP;
END;
$body$;
DROP SCHEMA IF EXISTS s71 CASCADE;
DROP SCHEMA IF EXISTS s71o CASCADE;
DROP OWNED BY s71_user;
DROP OWNED BY s71_other;
DROP OWNED BY s71_auditor;
DROP ROLE s71_user;
DROP ROLE s71_other;
DROP ROLE s71_auditor;
