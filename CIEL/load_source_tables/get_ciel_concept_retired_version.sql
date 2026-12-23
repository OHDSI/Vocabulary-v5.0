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
-- Resolve the start of the continuous retirement period as of the source snapshot.
-- Use explicit source-version membership to assign the retirement release.
CREATE OR REPLACE FUNCTION sources.get_ciel_concept_retired_version(p_concept_id text)
RETURNS TABLE(out_concept_id text, retired_since_version text, retired_since_on timestamptz)
LANGUAGE plpgsql
AS $function$
DECLARE
  v_url text;
  v_next text;
  v_seen_urls text[] := ARRAY[]::text[];
  v_items jsonb;
  v_all jsonb := '[]'::jsonb;
  v_total bigint;
  v_received bigint := 0;
  v_first jsonb;
  v_when timestamptz;
  v_release text;
  v_as_of date;
  v_last_active timestamptz;
  v_last_state boolean;
BEGIN
  PERFORM pg_advisory_xact_lock(1667843411, 1);
  IF NULLIF(btrim(p_concept_id), '') IS NULL THEN RAISE EXCEPTION 'Concept ID is required'; END IF;
  v_url := 'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL/concepts/'
    || sources.ocl_urlencode(p_concept_id)
    || '/versions/?limit=100&page=1&verbose=true&includeRetired=true&includeSourceVersions=true';
  WHILE v_url IS NOT NULL LOOP
    IF v_url = ANY(v_seen_urls) THEN RAISE EXCEPTION 'Repeated OCL concept history page'; END IF;
    v_seen_urls := array_append(v_seen_urls, v_url);
    SELECT p.items, p.next_url, p.total_count INTO v_items, v_next, v_total
    FROM sources.ocl_get_page(v_url, v_received, v_total) AS p;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) AS e(x)
      WHERE jsonb_typeof(x) <> 'object' OR NULLIF(x->>'version', '') IS NULL
         OR NOT (x ? 'retired')) THEN
      RAISE EXCEPTION 'OCL concept history is missing version or retired fields for %', p_concept_id;
    END IF;
    v_all := v_all || v_items;
    v_received := v_received + jsonb_array_length(v_items);
    v_url := v_next;
    IF v_url IS NOT NULL THEN PERFORM pg_sleep(0.2); END IF;
  END LOOP;

  IF (SELECT count(DISTINCT x->>'version') FROM jsonb_array_elements(v_all) AS e(x)) <> v_received THEN
    RAISE EXCEPTION 'Duplicate OCL concept history versions for %', p_concept_id;
  END IF;
  -- Restrict history to the snapshot date.
  SELECT CASE WHEN c.pulled_source_version ~ '^v[0-9]{4}-[0-9]{2}-[0-9]{2}$'
              THEN substring(c.pulled_source_version FROM 2)::date END
  INTO v_as_of
  FROM sources.ciel_concepts c WHERE c.id = p_concept_id;

  WITH events AS (
    SELECT (x->>'retired')::boolean AS retired,
           COALESCE(NULLIF(x->>'version_created_on','')::timestamptz,
                    NULLIF(x->>'created_on','')::timestamptz) AS ts,
           x->>'version' AS concept_version
    FROM jsonb_array_elements(v_all) AS e(x)
  ), eligible AS (
    SELECT * FROM events
    WHERE ts IS NOT NULL AND (v_as_of IS NULL OR (ts AT TIME ZONE 'UTC')::date <= v_as_of)
  )
  SELECT
    (SELECT retired FROM eligible ORDER BY ts DESC, concept_version DESC LIMIT 1),
    (SELECT max(ts) FROM eligible WHERE retired IS FALSE)
  INTO v_last_state, v_last_active;

  IF v_last_state IS NOT TRUE THEN
    RAISE EXCEPTION 'Concept % retirement cannot be confirmed in the history as of the pulled snapshot', p_concept_id;
  END IF;

  SELECT x, COALESCE(NULLIF(x->>'version_created_on','')::timestamptz,
                    NULLIF(x->>'created_on','')::timestamptz)
    INTO v_first, v_when
  FROM jsonb_array_elements(v_all) AS e(x)
  WHERE COALESCE((x->>'retired')::boolean, false)
    AND EXISTS (
      SELECT 1 FROM (SELECT COALESCE(NULLIF(x->>'version_created_on','')::timestamptz,
                                     NULLIF(x->>'created_on','')::timestamptz) AS ts) w
      WHERE w.ts IS NOT NULL AND (v_last_active IS NULL OR w.ts > v_last_active)
        AND (v_as_of IS NULL OR (w.ts AT TIME ZONE 'UTC')::date <= v_as_of)
    )
  ORDER BY COALESCE(NULLIF(x->>'version_created_on','')::timestamptz,
                    NULLIF(x->>'created_on','')::timestamptz) ASC NULLS LAST,
           x->>'version'
  LIMIT 1;
  IF v_first IS NULL THEN RETURN; END IF;
  IF v_when IS NULL THEN
    RAISE EXCEPTION 'OCL retired concept history has no creation timestamp for %', p_concept_id;
  END IF;

  SELECT sv.version INTO v_release
  FROM sources.ciel_source_versions AS sv
  WHERE sv.version <> 'HEAD' AND sv.released IS TRUE
    AND (v_as_of IS NULL
         OR CASE WHEN sv.version ~ '^v[0-9]{4}-[0-9]{2}-[0-9]{2}$'
                 THEN substring(sv.version FROM 2)::date <= v_as_of ELSE FALSE END)
    AND EXISTS (
      SELECT 1
      FROM jsonb_array_elements(v_all) AS history(item)
      CROSS JOIN LATERAL jsonb_array_elements(
        COALESCE(NULLIF(history.item->'source_versions', 'null'::jsonb), '[]'::jsonb)) AS s(member)
      WHERE COALESCE((history.item->>'retired')::boolean, false)
        AND COALESCE(NULLIF(history.item->>'version_created_on','')::timestamptz,
                     NULLIF(history.item->>'created_on','')::timestamptz) >= v_when
        AND (v_as_of IS NULL OR (COALESCE(NULLIF(history.item->>'version_created_on','')::timestamptz,
                                        NULLIF(history.item->>'created_on','')::timestamptz)
                                   AT TIME ZONE 'UTC')::date <= v_as_of)
        AND (s.member = to_jsonb(sv.version)
         OR s.member = to_jsonb(sv.version_url)
         OR s.member = to_jsonb('https://api.openconceptlab.org' || sv.version_url)
         OR s.member->>'version' = sv.version
         OR s.member->>'version_url' = sv.version_url
         OR s.member->>'url' = sv.version_url)
    )
  ORDER BY sv.created_on ASC NULLS LAST, sv.version
  LIMIT 1;

  INSERT INTO sources.ciel_concept_retired_history AS h
    (concept_id, retired_since_version, retired_since_on, retired_concept_version,
     retire_reason, source_versions, raw, pulled_at)
  VALUES (p_concept_id, v_release, v_when, v_first->>'version', v_first->>'retire_reason',
          v_first->'source_versions', v_all, clock_timestamp())
  ON CONFLICT (concept_id) DO UPDATE SET
    retired_since_version = EXCLUDED.retired_since_version,
    retired_since_on = EXCLUDED.retired_since_on,
    retired_concept_version = EXCLUDED.retired_concept_version,
    retire_reason = EXCLUDED.retire_reason,
    source_versions = EXCLUDED.source_versions,
    raw = EXCLUDED.raw,
    pulled_at = EXCLUDED.pulled_at;
  out_concept_id := p_concept_id;
  retired_since_version := v_release;
  retired_since_on := v_when;
  RETURN NEXT;
END $function$;

CREATE OR REPLACE FUNCTION sources.populate_retired_history_for_all()
RETURNS void
LANGUAGE plpgsql
AS $function$
DECLARE
  r record;
  v_id text;
BEGIN
  PERFORM pg_advisory_xact_lock(1667843411, 1);
  DELETE FROM sources.ciel_concept_retired_history AS h
  USING sources.ciel_concepts AS c
  WHERE c.id = h.concept_id AND NOT COALESCE(c.retired, false);

  -- Refresh complete retirement history.
  FOR r IN SELECT c.id FROM sources.ciel_concepts AS c WHERE c.retired ORDER BY c.id LOOP
    SELECT h.out_concept_id INTO v_id
    FROM sources.get_ciel_concept_retired_version(r.id) AS h;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'Concept % is retired in the snapshot, but its history has no retired version', r.id;
    END IF;
    PERFORM pg_sleep(0.2);
  END LOOP;
END $function$;
