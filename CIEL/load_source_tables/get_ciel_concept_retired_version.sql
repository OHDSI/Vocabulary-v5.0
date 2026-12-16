-- Reads the complete concept history. retired_since_on is the first observed
-- retired concept version's creation time, not its last edit time.
-- A source release is assigned only when the history explicitly lists membership
-- in that source version. A concept version ID is never substituted for a release.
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
  SELECT x, COALESCE(NULLIF(x->>'version_created_on','')::timestamptz,
                    NULLIF(x->>'created_on','')::timestamptz)
    INTO v_first, v_when
  FROM jsonb_array_elements(v_all) AS e(x)
  WHERE COALESCE((x->>'retired')::boolean, false)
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
  WHERE sv.version <> 'HEAD'
    AND EXISTS (
      SELECT 1
      FROM jsonb_array_elements(v_all) AS history(item)
      CROSS JOIN LATERAL jsonb_array_elements(
        COALESCE(NULLIF(history.item->'source_versions', 'null'::jsonb), '[]'::jsonb)) AS s(member)
      WHERE COALESCE((history.item->>'retired')::boolean, false)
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

  -- Refresh existing history as well: older loaders may have saved only page 1.
  FOR r IN SELECT c.id FROM sources.ciel_concepts AS c WHERE c.retired ORDER BY c.id LOOP
    SELECT h.out_concept_id INTO v_id
    FROM sources.get_ciel_concept_retired_version(r.id) AS h;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'Concept % is retired in the snapshot, but its history has no retired version', r.id;
    END IF;
    PERFORM pg_sleep(0.2);
  END LOOP;
END $function$;