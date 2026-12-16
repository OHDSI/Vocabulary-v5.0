-- NULL reads HEAD, preserving the existing interface. 'latest' resolves once to
-- a concrete latest release; an explicit release is recommended for repeatability.
-- The whole call is transactional: any HTTP/schema/completeness error rolls back
-- all data changes, including TRUNCATE. Do not catch and suppress these errors.
CREATE OR REPLACE FUNCTION sources.load_ciel_all(
  p_token text,
  p_source_version text DEFAULT NULL,
  p_clear boolean DEFAULT true
)
RETURNS TABLE(step text, rows_processed bigint, started_at timestamptz, finished_at timestamptz)
LANGUAGE plpgsql
AS $function$
DECLARE
  v_old_token text := current_setting('ocl.token', true);
  v_source_version text := NULLIF(btrim(p_source_version), '');
  v_base text := 'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL/';
  v_source jsonb;
  v_result record;
  v_started timestamptz;
BEGIN
  PERFORM pg_advisory_xact_lock(1667843411, 1);
  IF NULLIF(btrim(p_token), '') IS NULL THEN RAISE EXCEPTION 'A nonempty OCL API token is required'; END IF;
  IF p_clear IS NULL THEN RAISE EXCEPTION 'p_clear must be true or false'; END IF;
  PERFORM set_config('ocl.token', btrim(p_token), true);

  -- Check authentication and source/version access before touching existing data.
  IF v_source_version IS NOT NULL THEN v_base := v_base || sources.ocl_urlencode(v_source_version) || '/'; END IF;
  v_source := sources.http_json(v_base);
  IF jsonb_typeof(v_source) IS DISTINCT FROM 'object' OR NULLIF(v_source->>'version', '') IS NULL THEN
    RAISE EXCEPTION 'OCL source metadata has no valid version';
  END IF;
  IF lower(v_source_version) = 'latest' THEN
    v_source_version := v_source->>'version';
    IF v_source_version = 'HEAD' THEN RAISE EXCEPTION 'OCL latest did not resolve to a release'; END IF;
  ELSIF v_source_version IS NOT NULL AND v_source->>'version' <> v_source_version THEN
    RAISE EXCEPTION 'OCL returned source version % instead of %', v_source->>'version', v_source_version;
  END IF;

  IF p_clear THEN
    TRUNCATE sources.ciel_concepts, sources.ciel_concept_names,
      sources.ciel_concept_descriptions, sources.ciel_concept_retired_history,
      sources.ciel_source_versions, sources.ciel_mappings;
  END IF;

  SELECT * INTO STRICT v_result FROM sources.load_ciel_source_versions(100, 0.2);
  IF v_result.versions_upserted = 0 THEN RAISE EXCEPTION 'OCL returned no source versions'; END IF;
  step := 'source_versions'; rows_processed := v_result.versions_upserted;
  started_at := v_result.started_at; finished_at := v_result.finished_at; RETURN NEXT;

  SELECT * INTO STRICT v_result FROM sources.load_ciel_concepts('full', NULL, 100, 0.2, v_source_version);
  IF v_result.concepts_upserted = 0 THEN RAISE EXCEPTION 'OCL returned no CIEL concepts'; END IF;
  step := 'concepts'; rows_processed := v_result.concepts_upserted;
  started_at := v_result.started_at; finished_at := v_result.finished_at; RETURN NEXT;
  step := 'names'; rows_processed := v_result.names_upserted; RETURN NEXT;
  step := 'descriptions';
  SELECT count(*) INTO rows_processed FROM sources.ciel_concept_descriptions AS d
  WHERE d.pulled_at = v_result.started_at;
  RETURN NEXT;

  -- Preserve OCL latest_source_version. pulled_source_version records the actual
  -- requested snapshot; HEAD must not be relabelled as an arbitrary release.
  SELECT * INTO STRICT v_result FROM sources.load_ciel_mappings('full', NULL, 100, 0.2, v_source_version);
  IF v_result.mappings_upserted = 0 THEN RAISE EXCEPTION 'OCL returned no CIEL mappings'; END IF;
  step := 'mappings'; rows_processed := v_result.mappings_upserted;
  started_at := v_result.started_at; finished_at := v_result.finished_at; RETURN NEXT;

  v_started := clock_timestamp();
  PERFORM sources.populate_retired_history_for_all();
  step := 'populate_retired_history_for_all';
  SELECT count(*) INTO rows_processed FROM sources.ciel_concept_retired_history;
  started_at := v_started; finished_at := clock_timestamp(); RETURN NEXT;

  PERFORM set_config('ocl.token', COALESCE(v_old_token, ''), true);
  RETURN;
EXCEPTION WHEN OTHERS THEN
  PERFORM set_config('ocl.token', COALESCE(v_old_token, ''), true);
  RAISE;
END $function$;
