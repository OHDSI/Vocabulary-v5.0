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
CREATE OR REPLACE FUNCTION sources.load_ciel_source_versions(
  p_limit integer DEFAULT 100,
  p_sleep_seconds numeric DEFAULT 0.2
)
RETURNS TABLE(versions_upserted bigint, started_at timestamptz, finished_at timestamptz)
LANGUAGE plpgsql
AS $function$
DECLARE
  v_url text;
  v_next text;
  v_seen_urls text[] := ARRAY[]::text[];
  v_items jsonb;
  v_total bigint;
  v_count bigint := 0;
  v_distinct bigint;
  v_started_at timestamptz := clock_timestamp();
BEGIN
  PERFORM pg_advisory_xact_lock(1667843411, 1);
  IF p_limit IS NULL OR p_limit < 1 OR p_sleep_seconds IS NULL OR p_sleep_seconds < 0 THEN
    RAISE EXCEPTION 'p_limit must be positive; p_sleep_seconds must be nonnegative';
  END IF;
  -- Use the OCL list serializer for release and timestamp fields.
  v_url := 'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL/versions/?limit='
           || LEAST(p_limit, 100) || '&page=1&includeExternalExports=true';
  WHILE v_url IS NOT NULL LOOP
    IF v_url = ANY(v_seen_urls) THEN
      RAISE EXCEPTION 'OCL repeated a pagination URL: %', v_url;
    END IF;
    v_seen_urls := array_append(v_seen_urls, v_url);
    SELECT p.items, p.next_url, p.total_count
      INTO v_items, v_next, v_total
    FROM sources.ocl_get_page(v_url, v_count, v_total) AS p;
    IF jsonb_array_length(v_items) = 0 THEN EXIT; END IF;

    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) AS e(x)
      WHERE jsonb_typeof(x) <> 'object'
         OR COALESCE(NULLIF(x->>'version',''), NULLIF(x->>'id','')) IS NULL) THEN
      RAISE EXCEPTION 'OCL source version page has an invalid record or missing version';
    END IF;
    INSERT INTO sources.ciel_source_versions (version, id, uuid, url, version_url, is_latest_version, update_comment, type, source, owner, owner_type, owner_url, description, released_on, created_on, created_by, updated_on, updated_by, public_can_view, latest_source_version, checksums, attributes, extras, raw, pulled_at, short_code, name, canonical_url, source_type, released, retired, previous_version_url, match_algorithms, external_exports)
    SELECT r.version, r.id, r.uuid, r.url, r.version_url, r.is_latest_version, r.update_comment, r.type, r.source, r.owner, r.owner_type, r.owner_url, r.description, r.released_on, r.created_on, r.created_by, r.updated_on, r.updated_by, r.public_can_view, r.latest_source_version, r.checksums, r.attributes, r.extras, r.raw, r.pulled_at, r.short_code, r.name, r.canonical_url, r.source_type, r.released, r.retired, r.previous_version_url, r.match_algorithms, r.external_exports
    FROM jsonb_array_elements(v_items) AS e(x)
    CROSS JOIN LATERAL jsonb_populate_record(
      NULL::sources.ciel_source_versions, x || jsonb_build_object(
          'raw', x,
          'pulled_at', v_started_at,
          'created_on', COALESCE(NULLIF(x->>'created_on',''), NULLIF(x->>'created_at','')),
          'updated_on', COALESCE(NULLIF(x->>'updated_on',''), NULLIF(x->>'updated_at','')),
          'version', COALESCE(NULLIF(x->>'version',''), NULLIF(x->>'id',''))
      )
    ) AS r
    ON CONFLICT (version) DO UPDATE SET
      id = EXCLUDED.id,
      uuid = EXCLUDED.uuid,
      url = EXCLUDED.url,
      version_url = EXCLUDED.version_url,
      is_latest_version = EXCLUDED.is_latest_version,
      update_comment = EXCLUDED.update_comment,
      type = EXCLUDED.type,
      source = EXCLUDED.source,
      owner = EXCLUDED.owner,
      owner_type = EXCLUDED.owner_type,
      owner_url = EXCLUDED.owner_url,
      description = EXCLUDED.description,
      released_on = EXCLUDED.released_on,
      created_on = EXCLUDED.created_on,
      created_by = EXCLUDED.created_by,
      updated_on = EXCLUDED.updated_on,
      updated_by = EXCLUDED.updated_by,
      public_can_view = EXCLUDED.public_can_view,
      latest_source_version = EXCLUDED.latest_source_version,
      checksums = EXCLUDED.checksums,
      attributes = EXCLUDED.attributes,
      extras = EXCLUDED.extras,
      raw = EXCLUDED.raw,
      pulled_at = EXCLUDED.pulled_at,
      short_code = EXCLUDED.short_code,
      name = EXCLUDED.name,
      canonical_url = EXCLUDED.canonical_url,
      source_type = EXCLUDED.source_type,
      released = EXCLUDED.released,
      retired = EXCLUDED.retired,
      previous_version_url = EXCLUDED.previous_version_url,
      match_algorithms = EXCLUDED.match_algorithms,
      external_exports = EXCLUDED.external_exports;

    v_count := v_count + jsonb_array_length(v_items);
    v_url := v_next;
    IF v_url IS NOT NULL THEN PERFORM pg_sleep(p_sleep_seconds); END IF;
  END LOOP;

  SELECT count(*) INTO v_distinct FROM sources.ciel_source_versions WHERE pulled_at = v_started_at;
  IF v_distinct <> v_count THEN
    RAISE EXCEPTION 'OCL duplicate records across pages: % rows, % distinct records', v_count, v_distinct;
  END IF;

  versions_upserted := v_count;
  started_at := v_started_at;
  finished_at := clock_timestamp();
  RETURN NEXT;
END $function$;