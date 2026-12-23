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
CREATE OR REPLACE FUNCTION sources.load_ciel_concepts(
  p_mode text DEFAULT 'full',
  p_updated_since timestamptz DEFAULT NULL,
  p_limit integer DEFAULT 100,
  p_sleep_seconds numeric DEFAULT 0.2,
  p_source_version text DEFAULT NULL
)
RETURNS TABLE(concepts_upserted bigint, names_upserted bigint, started_at timestamptz, finished_at timestamptz)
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
  v_expected_unique bigint;
  v_names bigint := 0;
  v_add bigint;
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
  v_url := v_base || 'concepts/?limit=' || LEAST(p_limit, 100)
           || '&page=1&verbose=true&includeRetired=true';
  IF v_mode = 'delta' THEN
    SELECT COALESCE(p_updated_since, max(updated_on), '1970-01-01'::timestamptz)
      INTO v_since FROM sources.ciel_concepts;
    -- Include the boundary timestamp.
    v_url := v_url || '&updatedSince=' || sources.ocl_urlencode(
      to_char((v_since - interval '1 second') AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US'));
  END IF;
  -- Stage API rows and select one revision per concept.
  CREATE TEMP TABLE IF NOT EXISTS ciel_concept_api_rows (
    api_row bigint PRIMARY KEY,
    payload jsonb NOT NULL
  ) ON COMMIT DROP;
  TRUNCATE pg_temp.ciel_concept_api_rows;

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
               WHERE jsonb_typeof(x) <> 'object' OR NULLIF(x->>'id','') IS NULL) THEN
      RAISE EXCEPTION 'OCL concepts page has an invalid record or missing primary key';
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) AS e(x)
      WHERE jsonb_typeof(x->'names') IS DISTINCT FROM 'array'
         OR (x->'descriptions' IS NOT NULL AND x->'descriptions' <> 'null'::jsonb
             AND jsonb_typeof(x->'descriptions') <> 'array')) THEN
      RAISE EXCEPTION 'Verbose concepts must include names[]; descriptions must be an array or null';
    END IF;
    INSERT INTO pg_temp.ciel_concept_api_rows (api_row, payload)
    SELECT v_count + e.ordinality, e.x
    FROM jsonb_array_elements(v_items) WITH ORDINALITY AS e(x, ordinality);
    v_count := v_count + jsonb_array_length(v_items);
    v_url := v_next;
    IF v_url IS NOT NULL THEN PERFORM pg_sleep(p_sleep_seconds); END IF;
  END LOOP;

  SELECT count(DISTINCT payload->>'id') INTO v_expected_unique
  FROM pg_temp.ciel_concept_api_rows;

  -- Select the revision within the requested snapshot; use is_latest_version for HEAD.
  -- Normalize names and descriptions from the selected revision.
  FOR v_items IN
    WITH winners AS (
      SELECT DISTINCT ON (payload->>'id') payload
      FROM pg_temp.ciel_concept_api_rows
      ORDER BY payload->>'id',
        CASE WHEN v_source_version IS NULL OR upper(v_source_version) = 'HEAD'
          THEN COALESCE((payload->>'is_latest_version')::boolean, false)
          ELSE false END DESC,
        COALESCE(NULLIF(payload->>'version_created_on', '')::timestamptz,
                 NULLIF(payload->>'created_on', '')::timestamptz,
                 NULLIF(payload->>'created_at', '')::timestamptz) DESC NULLS LAST,
        COALESCE(NULLIF(payload->>'version_updated_on', '')::timestamptz,
                 NULLIF(payload->>'updated_on', '')::timestamptz,
                 NULLIF(payload->>'updated_at', '')::timestamptz) DESC NULLS LAST,
        CASE WHEN payload->>'version' ~ '^[0-9]+$'
          THEN (payload->>'version')::numeric END DESC NULLS LAST,
        payload->>'version' DESC NULLS LAST,
        payload::text DESC
    ), numbered AS (
      SELECT payload, row_number() OVER (ORDER BY payload->>'id') AS rn FROM winners
    )
    SELECT jsonb_agg(payload ORDER BY rn)
    FROM numbered GROUP BY (rn - 1) / 100 ORDER BY (rn - 1) / 100
  LOOP
    INSERT INTO sources.ciel_concepts (id, uuid, external_id, concept_class, datatype, retired, source, owner, owner_type, owner_url, url, display_name, display_locale, version, version_url, versions_url, versioned_object_id, versioned_object_url, is_latest_version, update_comment, type, created_on, created_by, updated_on, updated_by, public_can_view, latest_source_version, checksums, attributes, extras, names, descriptions, property, raw, pulled_at, retire_reason, source_url, owner_name, version_created_on, version_created_by, version_updated_on, version_updated_by, previous_version_url, source_versions, collection_versions, pulled_source_version)
    SELECT r.id, r.uuid, r.external_id, r.concept_class, r.datatype, r.retired, r.source, r.owner, r.owner_type, r.owner_url, r.url, r.display_name, r.display_locale, r.version, r.version_url, r.versions_url, r.versioned_object_id, r.versioned_object_url, r.is_latest_version, r.update_comment, r.type, r.created_on, r.created_by, r.updated_on, r.updated_by, r.public_can_view, r.latest_source_version, r.checksums, r.attributes, r.extras, r.names, r.descriptions, r.property, r.raw, r.pulled_at, r.retire_reason, r.source_url, r.owner_name, r.version_created_on, r.version_created_by, r.version_updated_on, r.version_updated_by, r.previous_version_url, r.source_versions, r.collection_versions, r.pulled_source_version
    FROM jsonb_array_elements(v_items) AS e(x)
    CROSS JOIN LATERAL jsonb_populate_record(
      NULL::sources.ciel_concepts, x || jsonb_build_object(
          'raw', x,
          'pulled_at', v_started_at,
          'created_on', COALESCE(NULLIF(x->>'created_on',''), NULLIF(x->>'created_at','')),
          'updated_on', COALESCE(NULLIF(x->>'updated_on',''), NULLIF(x->>'updated_at','')),
          'pulled_source_version', COALESCE(v_source_version, 'HEAD')
      )
    ) AS r
    ON CONFLICT (id) DO UPDATE SET
      uuid = EXCLUDED.uuid,
      external_id = EXCLUDED.external_id,
      concept_class = EXCLUDED.concept_class,
      datatype = EXCLUDED.datatype,
      retired = EXCLUDED.retired,
      source = EXCLUDED.source,
      owner = EXCLUDED.owner,
      owner_type = EXCLUDED.owner_type,
      owner_url = EXCLUDED.owner_url,
      url = EXCLUDED.url,
      display_name = EXCLUDED.display_name,
      display_locale = EXCLUDED.display_locale,
      version = EXCLUDED.version,
      version_url = EXCLUDED.version_url,
      versions_url = EXCLUDED.versions_url,
      versioned_object_id = EXCLUDED.versioned_object_id,
      versioned_object_url = EXCLUDED.versioned_object_url,
      is_latest_version = EXCLUDED.is_latest_version,
      update_comment = EXCLUDED.update_comment,
      type = EXCLUDED.type,
      created_on = EXCLUDED.created_on,
      created_by = EXCLUDED.created_by,
      updated_on = EXCLUDED.updated_on,
      updated_by = EXCLUDED.updated_by,
      public_can_view = EXCLUDED.public_can_view,
      latest_source_version = EXCLUDED.latest_source_version,
      checksums = EXCLUDED.checksums,
      attributes = EXCLUDED.attributes,
      extras = EXCLUDED.extras,
      names = EXCLUDED.names,
      descriptions = EXCLUDED.descriptions,
      property = EXCLUDED.property,
      raw = EXCLUDED.raw,
      pulled_at = EXCLUDED.pulled_at,
      retire_reason = EXCLUDED.retire_reason,
      source_url = EXCLUDED.source_url,
      owner_name = EXCLUDED.owner_name,
      version_created_on = EXCLUDED.version_created_on,
      version_created_by = EXCLUDED.version_created_by,
      version_updated_on = EXCLUDED.version_updated_on,
      version_updated_by = EXCLUDED.version_updated_by,
      previous_version_url = EXCLUDED.previous_version_url,
      source_versions = EXCLUDED.source_versions,
      collection_versions = EXCLUDED.collection_versions,
      pulled_source_version = EXCLUDED.pulled_source_version;

    -- Replace names and descriptions for refreshed concepts.
    DELETE FROM sources.ciel_concept_names
    WHERE concept_id IN (SELECT x->>'id' FROM jsonb_array_elements(v_items) AS e(x));
    DELETE FROM sources.ciel_concept_descriptions
    WHERE concept_id IN (SELECT x->>'id' FROM jsonb_array_elements(v_items) AS e(x));

    INSERT INTO sources.ciel_concept_names
      (concept_id, uuid, name, external_id, type, locale, locale_preferred,
       name_type, case_sensitive, checksum, retired, retire_reason, raw, pulled_at)
    SELECT DISTINCT ON (x->>'id', nm->>'locale', nm->>'name')
      x->>'id', nm->>'uuid', nm->>'name', nm->>'external_id', nm->>'type',
      nm->>'locale', COALESCE((nm->>'locale_preferred')::boolean, false), nm->>'name_type',
      COALESCE((nm->>'case_sensitive')::boolean, false), nm->>'checksum',
      COALESCE((nm->>'retired')::boolean, false), nm->>'retire_reason', nm, v_started_at
    FROM jsonb_array_elements(v_items) AS e(x)
    CROSS JOIN LATERAL jsonb_array_elements(x->'names') AS n(nm)
    WHERE nm->>'name' IS NOT NULL
    ORDER BY x->>'id', nm->>'locale', nm->>'name',
      COALESCE((nm->>'retired')::boolean, false) ASC,
      COALESCE((nm->>'locale_preferred')::boolean, false) DESC,
      (nm->>'name_type' = 'FULLY_SPECIFIED') DESC NULLS LAST, nm->>'uuid';
    GET DIAGNOSTICS v_add = ROW_COUNT;
    v_names := v_names + v_add;

    INSERT INTO sources.ciel_concept_descriptions
      (concept_id, description_key, uuid, description, external_id, type, locale,
       locale_preferred, description_type, checksum, retired, retire_reason, raw, pulled_at)
    SELECT DISTINCT ON (x->>'id', k.description_key)
      x->>'id', k.description_key, d->>'uuid', d->>'description', d->>'external_id',
      d->>'type', d->>'locale', COALESCE((d->>'locale_preferred')::boolean, false),
      d->>'description_type', d->>'checksum', COALESCE((d->>'retired')::boolean, false),
      d->>'retire_reason', d, v_started_at
    FROM jsonb_array_elements(v_items) AS e(x)
    CROSS JOIN LATERAL jsonb_array_elements(COALESCE(NULLIF(x->'descriptions', 'null'::jsonb), '[]'::jsonb)) AS a(d)
    CROSS JOIN LATERAL (SELECT COALESCE(NULLIF(d->>'uuid', ''),
      md5(jsonb_build_array(d->>'locale', d->>'description', d->>'description_type')::text)) AS description_key) AS k
    WHERE d->>'description' IS NOT NULL
    ORDER BY x->>'id', k.description_key, COALESCE((d->>'retired')::boolean, false) ASC,
      COALESCE((d->>'locale_preferred')::boolean, false) DESC;
  END LOOP;

  SELECT count(*) INTO v_distinct FROM sources.ciel_concepts WHERE pulled_at = v_started_at;
  IF v_distinct <> v_expected_unique THEN
    RAISE EXCEPTION 'OCL concept normalization mismatch: % unique IDs, % loaded', v_expected_unique, v_distinct;
  END IF;
  IF v_count <> v_distinct THEN
    RAISE NOTICE 'CIEL: % API rows, % unique concepts; % duplicate rows resolved',
      v_count, v_distinct, v_count - v_distinct;
  END IF;
  DROP TABLE pg_temp.ciel_concept_api_rows;
  DELETE FROM sources.ciel_concept_retired_history AS h
  USING sources.ciel_concepts AS c
  WHERE h.concept_id = c.id AND c.pulled_at = v_started_at AND NOT COALESCE(c.retired, false);
  concepts_upserted := v_distinct;
  names_upserted := v_names;
  started_at := v_started_at;
  finished_at := clock_timestamp();
  RETURN NEXT;
END $function$;