/**************************************************************************
* Copyright 2016 Observational Health Data Sciences and Informatics (OHDSI)
*
* Licensed under the Apache License, Version 2.0 (the "License");
* you may not use this file except in compliance with the License.
* You may obtain a copy of the License at
*
* http://www.apache.org/licenses/LICENSE-2.0
*
* Unless required by applicable law or agreed to in writing, software
* distributed under the License is distributed on an "AS IS" BASIS,
* WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
* See the License for the specific language governing permissions and
* limitations under the License.
*
* Author: Denys Kaduk
* Date: 2025, 2026
**************************************************************************/
-- NULL selects HEAD; 'latest' resolves to a published release. Use an explicit release for reproducibility.
-- Source loading is transactional; errors roll back the complete load.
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

  IF v_source_version IS NOT NULL AND upper(v_source_version) <> 'HEAD' THEN
    IF lower(v_source->>'released') IS DISTINCT FROM 'true'
       OR lower(v_source->>'retired') IS DISTINCT FROM 'false'
    THEN RAISE EXCEPTION 'OCL version % is not an active published release', v_source_version;
    END IF;
    IF NOT p_clear THEN
      RAISE EXCEPTION 'A pinned OCL release requires a clean snapshot, not a non-clearing merge';
    END IF;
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

  -- Preserve OCL version metadata and record the requested snapshot.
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
