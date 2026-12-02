-- Hardening of the C entry points: arguments that used to crash the
-- backend, read or write outside a caller-supplied graph, or accept a
-- token past its lifetime now end in an ordinary SQL error.
--
-- Every statement here ran to completion only by luck, or not at all,
-- before the fixes; a regression shows up as a lost connection.

SET search_path TO maludb_core, public;
\pset format unaligned

-- Run a statement and report how it ended, without the context lines
-- that would tie the expected output to line numbers.
CREATE FUNCTION pg_temp.outcome(p_sql text) RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE
    n bigint;
BEGIN
    EXECUTE format('SELECT count(*) FROM (%s) q', p_sql) INTO n;
    RETURN format('ok, %s row(s)', n);
EXCEPTION WHEN OTHERS THEN
    RETURN 'error: ' || SQLERRM;
END;
$fn$;

-- ---------------------------------------------------------------------
-- 1. NULL arguments to the two search functions that are not STRICT.
-- ---------------------------------------------------------------------
SELECT pg_temp.outcome($$SELECT * FROM exact_vector_search_c(1, NULL, 1, NULL)$$) AS exact_null_query;
SELECT pg_temp.outcome($$SELECT * FROM exact_vector_search_c(NULL, vector_from_real_array(ARRAY[1]::real[]), 1, NULL)$$) AS exact_null_compartment;
SELECT pg_temp.outcome($$SELECT * FROM exact_vector_search_c(1, vector_from_real_array(ARRAY[1]::real[]), NULL, NULL)$$) AS exact_null_limit;
SELECT pg_temp.outcome($$SELECT * FROM maludb_ann_search_c(NULL, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$) AS ann_null_graph;
SELECT pg_temp.outcome($$SELECT * FROM maludb_ann_search_c('\x00'::bytea, NULL, 1, 1, NULL)$$) AS ann_null_query;
SELECT pg_temp.outcome($$SELECT * FROM maludb_ann_search_c('\x00'::bytea, vector_from_real_array(ARRAY[1]::real[]), NULL, NULL, NULL)$$) AS ann_null_limit;

-- ---------------------------------------------------------------------
-- 2. Hand-made ANN graphs. Layout (little-endian): magic "ANN1", then
--    int32 metric, dim, m, ef_construct, n_nodes, entry_node, 4 spare
--    bytes; then n_nodes int64 ids, n_nodes*m int32 edges, n_nodes*dim
--    float32 embeddings.
-- ---------------------------------------------------------------------
CREATE FUNCTION pg_temp.ann_blob(p_n_nodes text, p_dim text, p_m text, p_body text)
RETURNS bytea LANGUAGE sql AS $fn$
    SELECT decode('414e4e31' || '01000000' || p_dim || p_m || '01000000'
                  || p_n_nodes || '00000000' || '00000000' || p_body, 'hex')
$fn$;

-- A well-formed one-node graph (id 42, no neighbour, embedding [1.0]).
SELECT chunk_id, rank_no
  FROM maludb_ann_search_c(
         pg_temp.ann_blob('01000000', '01000000', '01000000',
                          '2a00000000000000' || 'ffffffff' || '0000803f'),
         vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL);

-- The same graph with an edge to node 1,000,000, and to INT_MAX: the
-- edge is skipped, where it used to set a bit a megabyte past the
-- visited bitmap and read an embedding from wherever that pointed.
SELECT chunk_id, rank_no
  FROM maludb_ann_search_c(
         pg_temp.ann_blob('01000000', '01000000', '01000000',
                          '2a00000000000000' || '40420f00' || '0000803f'),
         vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL);
SELECT chunk_id, rank_no
  FROM maludb_ann_search_c(
         pg_temp.ann_blob('01000000', '01000000', '01000000',
                          '2a00000000000000' || 'ffffff7f' || '0000803f'),
         vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL);

-- A huge limit against a one-node graph is clamped, not allocated.
SELECT count(*) AS rows_for_huge_limit
  FROM maludb_ann_search_c(
         pg_temp.ann_blob('01000000', '01000000', '01000000',
                          '2a00000000000000' || 'ffffffff' || '0000803f'),
         vector_from_real_array(ARRAY[1]::real[]), 2147483647, 2147483647, NULL);

-- Negative counts in the header.
SELECT pg_temp.outcome(format($$SELECT * FROM maludb_ann_search_c(%L::bytea, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$,
       pg_temp.ann_blob('ffffffff', '01000000', '01000000', ''))) AS negative_n_nodes;
SELECT pg_temp.outcome(format($$SELECT * FROM maludb_ann_search_c(%L::bytea, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$,
       pg_temp.ann_blob('01000000', 'ffffffff', '01000000', '2a00000000000000ffffffff0000803f'))) AS negative_dim;
SELECT pg_temp.outcome(format($$SELECT * FROM maludb_ann_search_c(%L::bytea, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$,
       pg_temp.ann_blob('01000000', '01000000', 'ffffffff', '2a00000000000000ffffffff0000803f'))) AS negative_m;

-- Counts whose product wraps a 64-bit size back under the blob length
-- (n_nodes = m = dim = 2^30, so each section size is a multiple of 2^62).
SELECT pg_temp.outcome(format($$SELECT * FROM maludb_ann_search_c(%L::bytea, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$,
       pg_temp.ann_blob('00000040', '00000040', '00000040', '2a00000000000000ffffffff0000803f'))) AS wrapping_sizes;

-- A node count the blob does not hold.
SELECT pg_temp.outcome(format($$SELECT * FROM maludb_ann_search_c(%L::bytea, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$,
       pg_temp.ann_blob('02000000', '01000000', '01000000', '2a00000000000000ffffffff0000803f'))) AS truncated;

-- An unknown metric in the header.
SELECT pg_temp.outcome(format($$SELECT * FROM maludb_ann_search_c(%L::bytea, vector_from_real_array(ARRAY[1]::real[]), 1, 1, NULL)$$,
       decode('414e4e31' || '09000000' || '01000000' || '01000000' || '01000000'
              || '01000000' || '00000000' || '00000000'
              || '2a00000000000000ffffffff0000803f', 'hex'))) AS bad_metric;

-- ---------------------------------------------------------------------
-- 3. jwt_verify: the registered key is read back correctly (it used to
--    be read from memory SPI had already released), and exp / nbf are
--    enforced when the token carries them.
-- ---------------------------------------------------------------------
INSERT INTO malu$jwt_signing_key(kid, kty, alg, public_jwk)
VALUES ('hs256-hardening', 'oct', 'HS256',
        jsonb_build_object('k', translate(encode(convert_to('hardening-test-key', 'UTF8'), 'base64'), E'+/=\n', '-_')))
ON CONFLICT (kid) DO UPDATE SET public_jwk = EXCLUDED.public_jwk, enabled = true;

CREATE FUNCTION pg_temp.mint(p_payload text) RETURNS text
LANGUAGE sql AS $fn$
    WITH j AS (
        SELECT translate(encode(convert_to('{"alg":"HS256","kid":"hs256-hardening","typ":"JWT"}', 'UTF8'),
                                'base64'), E'+/=\n', '-_') AS h,
               translate(encode(convert_to(p_payload, 'UTF8'), 'base64'), E'+/=\n', '-_') AS p
    )
    SELECT h || '.' || p || '.' ||
           translate(encode(maludb_core.maludb_hmac_sha256(convert_to('hardening-test-key', 'UTF8'),
                                                           (h || '.' || p)::bytea),
                            'base64'), E'+/=\n', '-_')
      FROM j
$fn$;

CREATE FUNCTION pg_temp.verify(p_payload text) RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE
    v_account bigint;
BEGIN
    SELECT account_id INTO v_account FROM maludb_core.jwt_verify(pg_temp.mint(p_payload));
    RETURN format('accepted, account_id=%s', v_account);
EXCEPTION WHEN OTHERS THEN
    RETURN 'error: ' || SQLERRM;
END;
$fn$;

-- No lifetime claims: accepted, as before. Repeated, because a key read
-- from released memory tends to survive the first call.
SELECT pg_temp.verify('{"account_id":"7"}') AS no_exp
  FROM generate_series(1, 3);

-- exp in the future, nbf in the past: accepted.
SELECT pg_temp.verify(format('{"account_id":"7","exp":%s,"nbf":%s}',
                             extract(epoch FROM now())::bigint + 3600,
                             extract(epoch FROM now())::bigint - 3600)) AS valid_window;

-- exp in the past: refused.
SELECT pg_temp.verify(format('{"account_id":"7","exp":%s}',
                             extract(epoch FROM now())::bigint - 60)) AS expired;
SELECT pg_temp.verify('{"exp":1,"account_id":"7"}') AS expired_first_claim;

-- nbf in the future: refused.
SELECT pg_temp.verify(format('{"account_id":"7","nbf":%s}',
                             extract(epoch FROM now())::bigint + 3600)) AS not_yet_valid;

-- exp / nbf that are not numbers: refused, not ignored.
SELECT pg_temp.verify('{"account_id":"7","exp":"4102444800"}') AS exp_is_a_string;
SELECT pg_temp.verify('{"account_id":"7","exp":null}')         AS exp_is_null;
SELECT pg_temp.verify('{"account_id":"7","nbf":"0"}')          AS nbf_is_a_string;

-- An "exp" inside a nested object is not the token's exp.
SELECT pg_temp.verify('{"account_id":"7","meta":{"exp":1}}') AS nested_exp_ignored;

DELETE FROM malu$jwt_signing_key WHERE kid = 'hs256-hardening';
