EXTENSION   = maludb_core
DATA        = sql/extension/maludb_core--0.102.0.sql \
              sql/extension/maludb_core--0.102.0--0.103.0.sql \
              sql/extension/maludb_core--0.103.0--0.104.0.sql \
              sql/extension/maludb_core--0.104.0--0.105.0.sql \
              sql/extension/maludb_core--0.105.0--0.105.1.sql \
              sql/extension/maludb_core--0.105.1--0.105.2.sql \
              sql/extension/maludb_core--0.105.2--0.105.3.sql \
              sql/extension/maludb_core--0.105.3--0.106.0.sql \
              sql/extension/maludb_core--0.106.0--0.107.0.sql \
              sql/extension/maludb_core--0.107.0--0.107.1.sql \
              sql/extension/maludb_core--0.107.1.sql
MODULE_big  = maludb_core
OBJS        = src/maludb_core.o src/maludb_vector.o src/maludb_search.o src/maludb_type.o src/maludb_topk.o src/maludb_ann.o src/maludb_atomic.o src/maludb_auth.o src/maludb_secret.o
SHLIB_LINK  = -lcrypto -lcurl
REGRESS     = load catalog vector_demo stage_boundary provider request session prompt_render end_to_end mc2db_catalog prompt_response_refinements r10_tools vector_search llm_rls prompt_variable bound_prompt prompt_approval response_accessors response_cache idempotency budget malu_vector_type parallel_vector_search local_ann memory_object_model verbatim_archive mdo_addressing object_grant payload_schema atomic_writes ingestion governance_audit bitemporal temporal_supersession svpor_organization maut_scoring lifecycle_salience graph_traversal text_search retrieval_planner query_hints authz_aware_retrieval workflow_extraction skill_runtime active_memory_pool episode_replay local_node_sync model_registry_blue_green adapter_capability advanced_mc2db_tools mc2db_invocation_rls auth_token secret_store rest_endpoint queue cron_schedule source_archive realtime_event pool_presence vector_filter embed_pipeline retrieval_envelope metrics_scrape log_drain backup_manifest preview_env c_hmac_jwt c_secret_resolver c_hardening vector_bench page_index_catalog page_index_promote page_index_descent chat_index_catalog chat_index_append schema_memory_enablement schema_memory_ingestion schema_memory_pool_search skill_discovery skill_discovery_fork role_onboarding document_note_svpor_hints svpor_identifier_types svpor_relationship_search_phrases llm_chat_logs svpor_classifier_md svpor_subject_relationships api_helpers episode_subject semantic_entity agent_skill_distribution note_search skill_reindex document_reindex graph_path_unified graph_communities graph_import datamodel_refresh dump_registration fk_index_coverage collation_index_use principal_scoping principal_scoping_claims vector_forget skill_review_load pool_presence_facade security_01071
PG_CPPFLAGS = -std=gnu11

PG_CONFIG  ?= /usr/lib/postgresql/18/bin/pg_config
PGXS       := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# ---------------------------------------------------------------------
# R1.0-9 packaging targets (run from repo root)
#
# These wrap the scripts in scripts/ so the install path is one
# command from a clean clone:
#
#   sudo make bootstrap       — full Ubuntu 26.04 install
#   make validate             — post-install acceptance check
#   sudo make install-everything — extension + listener + services
# ---------------------------------------------------------------------

.PHONY: bootstrap validate install-everything install-listener install-services

bootstrap:
	@scripts/maludb-bootstrap

validate:
	@scripts/maludb-validate

install-listener:
	@$(MAKE) -C mc2dbd PG_CONFIG=$(PG_CONFIG) install

install-services:
	@install -d /etc/maludb /var/log/maludb
	@install -m 0644 systemd/maludb-modeld.service /etc/systemd/system/maludb-modeld.service
	@install -m 0644 mc2dbd/systemd/maludb-mc2dbd.service /etc/systemd/system/maludb-mc2dbd.service
	@install -m 0755 scripts/maludb_modeld /usr/local/sbin/maludb_modeld
	@systemctl daemon-reload
	@echo "systemd units installed; enable with 'systemctl enable --now maludb-mc2dbd'"

# Install extension + listener + services in one invocation. Bootstrap
# wraps this plus PGDG / apt / role / DB setup. install-everything is
# the right target when those are already in place (e.g. CI on a
# pre-warmed image).
install-everything: install install-listener install-services
