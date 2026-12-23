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
-- NULL source version reads HEAD. A specified source version forces a full load.
CREATE OR REPLACE FUNCTION sources.load_ciel_mappings(
  p_mode text DEFAULT 'full',
  p_updated_since timestamptz DEFAULT NULL,
  p_limit integer DEFAULT 100,
  p_sleep_seconds numeric DEFAULT 0.2,
  p_source_version text DEFAULT NULL
)
RETURNS TABLE(mappings_upserted bigint, started_at timestamptz, finished_at timestamptz)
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
  v_mode text := lower(COALESCE(p_mode, 'full'));
  v_source_version text := NULLIF(btrim(p_source_version), '');
  v_since timestamptz;
  v_base text := 'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL/';
  v_detail jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(1667843411, 1);
  IF v_mode NOT IN ('full', 'delta') THEN RAISE EXCEPTION 'Mode must be full or delta'; END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_sleep_seconds IS NULL OR p_sleep_seconds < 0 THEN
    RAISE EXCEPTION 'p_limit must be positive; p_sleep_seconds must be nonnegative';
  END IF;
  IF v_source_version IS NOT NULL THEN
    v_mode := 'full';
    v_base := v_base || sources.ocl_urlencode(v_source_version) || '/';
    IF lower(v_source_version) = 'latest' THEN
      v_detail := sources.http_json(v_base);
      v_source_version := NULLIF(v_detail->>'version', '');
      IF v_source_version IS NULL OR v_source_version = 'HEAD' THEN
        RAISE EXCEPTION 'OCL latest did not resolve to a concrete source version';
      END IF;
      v_base := 'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL/'
                || sources.ocl_urlencode(v_source_version) || '/';
    END IF;
  END IF;
  v_url := v_base || 'mappings/?limit=' || LEAST(p_limit, 100)
           || '&page=1&verbose=true&includeRetired=true';
  IF v_mode = 'delta' THEN
    SELECT COALESCE(p_updated_since, max(updated_on), '1970-01-01'::timestamptz)
      INTO v_since FROM sources.ciel_mappings;
    -- Include the boundary timestamp.
    v_url := v_url || '&updatedSince=' || sources.ocl_urlencode(
      to_char((v_since - interval '1 second') AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US'));
  END IF;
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
               WHERE jsonb_typeof(x) <> 'object' OR NULLIF(x->>'url','') IS NULL) THEN
      RAISE EXCEPTION 'OCL mappings page has an invalid record or missing primary key';
    END IF;
    INSERT INTO sources.ciel_mappings (url, id, uuid, external_id, version, version_url, versioned_object_id, versioned_object_url, is_latest_version, update_comment, type, sort_weight, map_type, retired, source, owner, owner_type, from_concept_code, from_concept_name, from_concept_name_resolved, from_concept_url, to_concept_code, to_concept_name, to_concept_url, from_source_owner, from_source_owner_type, from_source_url, from_source_name, from_source_version, to_source_owner, to_source_owner_type, to_source_url, to_source_name, to_source_version, latest_source_version, created_on, created_by, updated_on, updated_by, version_created_on, version_updated_on, version_updated_by, public_can_view, checksums, attributes, extras, raw, pulled_at, retire_reason, to_concept_name_resolved, previous_version_url, source_versions, collection_versions, pulled_source_version)
    SELECT r.url, r.id, r.uuid, r.external_id, r.version, r.version_url, r.versioned_object_id, r.versioned_object_url, r.is_latest_version, r.update_comment, r.type, r.sort_weight, r.map_type, r.retired, r.source, r.owner, r.owner_type, r.from_concept_code, r.from_concept_name, r.from_concept_name_resolved, r.from_concept_url, r.to_concept_code, r.to_concept_name, r.to_concept_url, r.from_source_owner, r.from_source_owner_type, r.from_source_url, r.from_source_name, r.from_source_version, r.to_source_owner, r.to_source_owner_type, r.to_source_url, r.to_source_name, r.to_source_version, r.latest_source_version, r.created_on, r.created_by, r.updated_on, r.updated_by, r.version_created_on, r.version_updated_on, r.version_updated_by, r.public_can_view, r.checksums, r.attributes, r.extras, r.raw, r.pulled_at, r.retire_reason, r.to_concept_name_resolved, r.previous_version_url, r.source_versions, r.collection_versions, r.pulled_source_version
    FROM jsonb_array_elements(v_items) AS e(x)
    CROSS JOIN LATERAL jsonb_populate_record(
      NULL::sources.ciel_mappings, x || jsonb_build_object(
          'raw', x,
          'pulled_at', v_started_at,
          'created_on', COALESCE(NULLIF(x->>'created_on',''), NULLIF(x->>'created_at','')),
          'updated_on', COALESCE(NULLIF(x->>'updated_on',''), NULLIF(x->>'updated_at','')),
          'pulled_source_version', COALESCE(v_source_version, 'HEAD')
      )
    ) AS r
    ON CONFLICT (url) DO UPDATE SET
      id = EXCLUDED.id,
      uuid = EXCLUDED.uuid,
      external_id = EXCLUDED.external_id,
      version = EXCLUDED.version,
      version_url = EXCLUDED.version_url,
      versioned_object_id = EXCLUDED.versioned_object_id,
      versioned_object_url = EXCLUDED.versioned_object_url,
      is_latest_version = EXCLUDED.is_latest_version,
      update_comment = EXCLUDED.update_comment,
      type = EXCLUDED.type,
      sort_weight = EXCLUDED.sort_weight,
      map_type = EXCLUDED.map_type,
      retired = EXCLUDED.retired,
      source = EXCLUDED.source,
      owner = EXCLUDED.owner,
      owner_type = EXCLUDED.owner_type,
      from_concept_code = EXCLUDED.from_concept_code,
      from_concept_name = EXCLUDED.from_concept_name,
      from_concept_name_resolved = EXCLUDED.from_concept_name_resolved,
      from_concept_url = EXCLUDED.from_concept_url,
      to_concept_code = EXCLUDED.to_concept_code,
      to_concept_name = EXCLUDED.to_concept_name,
      to_concept_url = EXCLUDED.to_concept_url,
      from_source_owner = EXCLUDED.from_source_owner,
      from_source_owner_type = EXCLUDED.from_source_owner_type,
      from_source_url = EXCLUDED.from_source_url,
      from_source_name = EXCLUDED.from_source_name,
      from_source_version = EXCLUDED.from_source_version,
      to_source_owner = EXCLUDED.to_source_owner,
      to_source_owner_type = EXCLUDED.to_source_owner_type,
      to_source_url = EXCLUDED.to_source_url,
      to_source_name = EXCLUDED.to_source_name,
      to_source_version = EXCLUDED.to_source_version,
      latest_source_version = EXCLUDED.latest_source_version,
      created_on = EXCLUDED.created_on,
      created_by = EXCLUDED.created_by,
      updated_on = EXCLUDED.updated_on,
      updated_by = EXCLUDED.updated_by,
      version_created_on = EXCLUDED.version_created_on,
      version_updated_on = EXCLUDED.version_updated_on,
      version_updated_by = EXCLUDED.version_updated_by,
      public_can_view = EXCLUDED.public_can_view,
      checksums = EXCLUDED.checksums,
      attributes = EXCLUDED.attributes,
      extras = EXCLUDED.extras,
      raw = EXCLUDED.raw,
      pulled_at = EXCLUDED.pulled_at,
      retire_reason = EXCLUDED.retire_reason,
      to_concept_name_resolved = EXCLUDED.to_concept_name_resolved,
      previous_version_url = EXCLUDED.previous_version_url,
      source_versions = EXCLUDED.source_versions,
      collection_versions = EXCLUDED.collection_versions,
      pulled_source_version = EXCLUDED.pulled_source_version;
    v_count := v_count + jsonb_array_length(v_items);
    v_url := v_next;
    IF v_url IS NOT NULL THEN PERFORM pg_sleep(p_sleep_seconds); END IF;
  END LOOP;

  SELECT count(*) INTO v_distinct FROM sources.ciel_mappings WHERE pulled_at = v_started_at;
  IF v_distinct <> v_count THEN
    RAISE EXCEPTION 'OCL duplicate records across pages: % rows, % distinct records', v_count, v_distinct;
  END IF;
  mappings_upserted := v_count;
  started_at := v_started_at;
  finished_at := clock_timestamp();
  RETURN NEXT;
END $function$;