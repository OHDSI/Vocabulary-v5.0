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
* Authors: Polina Talapova, Maksym Trofymenko, Christian Reich, Timur Vakhitov, Michael Kallfelz
* OpenAI Dot (ChatGPT) assisted with code refactoring, documentation, mapping quality
* assurance, and reproducibility testing; final curation and release decisions
* remain the responsibility of the human authors.
* Date: 2026, 2025, 2021, 2020
**************************************************************************/

--1. Update latest_update field to new date
DO $_$
DECLARE
    v_date date;
BEGIN
    -- Use the pinned CIEL release date.
    IF NOT EXISTS (SELECT 1 FROM sources.ciel_source_versions
                   WHERE version = 'v2026-11-25' AND released IS TRUE)
       OR NOT EXISTS (SELECT 1 FROM sources.ciel_concepts)
       OR NOT EXISTS (SELECT 1 FROM sources.ciel_mappings)
       OR EXISTS (SELECT 1 FROM sources.ciel_concepts
                  WHERE pulled_source_version IS DISTINCT FROM 'v2026-11-25')
       OR EXISTS (SELECT 1 FROM sources.ciel_mappings
                  WHERE pulled_source_version IS DISTINCT FROM 'v2026-11-25')
    THEN RAISE EXCEPTION 'Empty, mixed or unreleased CIEL snapshot; expected v2026-11-25';
    END IF;
    v_date := DATE '2026-11-25';
    IF EXISTS (SELECT 1 FROM sources.ciel_concepts WHERE retired IS NULL OR NULLIF(btrim(id), '') IS NULL)
       OR EXISTS (SELECT id FROM sources.ciel_concepts GROUP BY id HAVING count(*) > 1)
    THEN RAISE EXCEPTION 'Null concept status, blank key, or duplicate CIEL source code';
    END IF;

    IF EXISTS (
        SELECT 1 FROM sources.ciel_concepts c
        WHERE c.retired IS FALSE
          AND NULLIF(btrim(regexp_replace(replace(c.display_name, chr(160), ' '), '[[:space:]]+', ' ', 'g')), '') IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM sources.ciel_concept_names n
              WHERE n.concept_id = c.id AND n.retired IS NOT TRUE
                AND NULLIF(btrim(regexp_replace(replace(n.name, chr(160), ' '), '[[:space:]]+', ' ', 'g')), '') IS NOT NULL
          )
          AND NOT EXISTS (
              SELECT 1 FROM concept t WHERE t.vocabulary_id = 'CIEL' AND t.concept_code = c.id
                AND t.invalid_reason IS NULL AND NULLIF(btrim(t.concept_name), '') IS NOT NULL
          )
    ) THEN
        RAISE EXCEPTION 'Active CIEL concept has no usable source name or prior OMOP name; resolve before staging';
    END IF;

    -- Verify inverse relationship types and lateral flags.
    IF (SELECT count(*) FROM relationship
        WHERE (relationship_id, reverse_relationship_id) IN
              (('Has Answer','Answer of'),('Answer of','Has Answer'),
               ('Has component','Component of'),('Component of','Has component'),
               ('Has route of admin','Route of admin of'),('Route of admin of','Has route of admin'))
          AND is_hierarchical = '0' AND defines_ancestry = '0') <> 6
    THEN RAISE EXCEPTION 'Missing or incompatible CIEL structural relationships in RELATIONSHIP';
    END IF;

    PERFORM vocabulary_pack.SetLatestUpdate(
        pVocabularyName      => 'CIEL',
        pVocabularyDate      => v_date,
        pVocabularyVersion   => 'CIEL ' || to_char(v_date, 'YYYY-MM-DD'),
        pVocabularyDevSchema => current_schema()::varchar
    );
END $_$;

--2. Truncate all working tables
TRUNCATE TABLE concept_stage;
TRUNCATE TABLE concept_relationship_stage;
TRUNCATE TABLE concept_synonym_stage;

--3. Load CIEL concepts into the concept_stage
INSERT INTO concept_stage
(
concept_name,
	domain_id,
	vocabulary_id,
	concept_class_id,
	standard_concept,
	concept_code,
	valid_start_date,
	valid_end_date,
	invalid_reason
	)
WITH base AS (
  SELECT a.*, COALESCE(
      CASE WHEN lower(btrim(a.display_locale)) = 'en' THEN dn.display_name END,
      n.english_fsn, dn.display_name, n.other_name, p.prior_name
    ) AS stage_name
  FROM sources.ciel_concepts a
  CROSS JOIN LATERAL (
    SELECT NULLIF(btrim(regexp_replace(replace(a.display_name, chr(160), ' '),
           '[[:space:]]+', ' ', 'g')), '') AS display_name
  ) dn
  LEFT JOIN LATERAL (
    SELECT
      min(x.name) FILTER (WHERE lower(btrim(x.locale)) = 'en' AND x.name_type = 'FULLY_SPECIFIED') AS english_fsn,
      COALESCE(min(x.name) FILTER (WHERE x.name_type = 'FULLY_SPECIFIED'), min(x.name)) AS other_name
    FROM (
      SELECT n.locale, n.name_type, NULLIF(btrim(regexp_replace(replace(n.name, chr(160), ' '),
             '[[:space:]]+', ' ', 'g')), '') AS name
      FROM sources.ciel_concept_names n
      WHERE n.concept_id = a.id AND n.retired IS NOT TRUE
    ) x
  ) n ON TRUE
  LEFT JOIN LATERAL (
    SELECT c.concept_name AS prior_name
    FROM concept c
    WHERE c.vocabulary_id = 'CIEL' AND c.concept_code = a.id
      AND NULLIF(btrim(c.concept_name), '') IS NOT NULL
      AND (a.retired IS TRUE OR c.invalid_reason IS NULL)
    ORDER BY (c.invalid_reason IS NULL) DESC, c.concept_id
    LIMIT 1
  ) p ON TRUE
),
-- Select one retirement record per concept.
ret_hist AS (
  SELECT
    ch.concept_id::bigint AS id,
    ch.retired_since_on,
    CASE
      WHEN NULLIF(btrim(ch.retired_since_version),'') ~* '^v?\d{4}-\d{2}-\d{2}$'
        THEN to_date(regexp_replace(btrim(ch.retired_since_version),'^[vV]',''),'YYYY-MM-DD')
      ELSE NULL
    END AS ver_date,
    ROW_NUMBER() OVER (
      PARTITION BY ch.concept_id
      ORDER BY
        CASE
          WHEN NULLIF(btrim(ch.retired_since_version),'') ~* '^v?\d{4}-\d{2}-\d{2}$'
            THEN to_date(regexp_replace(btrim(ch.retired_since_version),'^[vV]',''),'YYYY-MM-DD')
          ELSE NULL
        END DESC NULLS LAST,
        ch.retired_since_on DESC NULLS LAST,
        ch.pulled_at DESC NULLS LAST
    ) AS rn
  FROM sources.ciel_concept_retired_history ch
),
-- OMOP concept start preservation (at most one per code)
omop_keep AS (
  SELECT c.concept_code, MIN(c.valid_start_date) AS omop_start_date
  FROM concept c
  WHERE c.vocabulary_id = 'CIEL'
  GROUP BY c.concept_code
),
-- Prepare one row per CIEL code.
ins AS (
  SELECT
    vocabulary_pack.CutConceptName(a.stage_name) AS concept_name,
    -- Domain mapping
    CASE
      WHEN a.concept_class IN ('Test','LabSet','Aggregate Measurement') THEN 'Measurement'
      WHEN a.concept_class IN ('Procedure','Radiology/Imaging Procedure') THEN 'Procedure'
      WHEN a.concept_class IN ('Drug','MedSet','Pharmacologic Drug Class','Drug form','InteractSet','Dose Form Group') THEN 'Drug'
      WHEN a.concept_class IN ('Diagnosis','Finding','Symptom','Symptom/Finding') THEN 'Condition'
      WHEN a.concept_class = 'Survey' THEN 'Survey'
      WHEN a.concept_class IN ('Question','ConvSet','Misc','Misc Order','Workflow','State','Program','Organism') THEN 'Observation'
      WHEN a.concept_class = 'Anatomy' THEN 'Spec Anatomic Site'
      WHEN a.concept_class = 'Specimen' THEN 'Specimen'
      WHEN a.concept_class = 'Units of Measure' THEN 'Unit'
      WHEN a.concept_class = 'Medical supply' THEN 'Device'
      WHEN a.concept_class = 'Frequency' THEN 'Meas Value'
    END AS domain_id,
    'CIEL' AS vocabulary_id,
    -- Fit the OMOP concept class field.
    CASE a.concept_class
      WHEN 'Aggregate Measurement' THEN 'Aggregate Meas'
      WHEN 'Radiology/Imaging Procedure' THEN 'Radiology'
      WHEN 'Pharmacologic Drug Class' THEN 'Drug Class'
      WHEN 'InteractSet' THEN 'Drug Class'
      ELSE a.concept_class
    END AS concept_class_id,
    NULL::varchar AS standard_concept,
    a.id::varchar AS concept_code,
    -- Derive validity end date.
    CASE
      WHEN a.retired IS FALSE THEN DATE '2099-12-31'
      ELSE LEAST(COALESCE(k.ver_date, k.retired_since_on::date, DATE '2026-11-25'), DATE '2026-11-25')
    END AS end_val,
    -- Preserve OMOP start date where available.
    COALESCE(
      ok.omop_start_date,
      CASE
        WHEN NULLIF(btrim(a.latest_source_version),'') ~* '^v?\d{4}-\d{2}-\d{2}$'
          THEN to_date(regexp_replace(btrim(a.latest_source_version),'^[vV]',''),'YYYY-MM-DD')
        ELSE a.pulled_at::date
      END
    ) AS start_pre,
    -- invalid reason decision
    CASE
      WHEN a.retired IS FALSE THEN NULL
      ELSE 'D'
    END AS invalid_reason,
    a.created_on::date AS created_on_date
  FROM base a
  LEFT JOIN ret_hist k
    ON k.id = a.id::bigint AND k.rn = 1
  LEFT JOIN omop_keep ok
    ON ok.concept_code = a.id::varchar
),
-- Normalize validity intervals and select one row per code.
final_ranked AS (
  SELECT
    concept_name,
    domain_id,
    vocabulary_id,
    concept_class_id,
    standard_concept,
    concept_code,
    LEAST(COALESCE(start_pre, created_on_date, end_val), end_val) AS valid_start_date,
    end_val AS valid_end_date,
    invalid_reason,
    ROW_NUMBER() OVER (
      PARTITION BY concept_code
      ORDER BY
        (invalid_reason IS NULL) DESC, -- prefer active
        (invalid_reason = 'U') DESC, -- then 'U'
        LEAST(COALESCE(start_pre, created_on_date, end_val), end_val) ASC,
        end_val DESC
    ) AS rn
  FROM ins
)
SELECT
  concept_name,
  domain_id,
  vocabulary_id,
  concept_class_id,
  standard_concept,
  concept_code,
  valid_start_date,
  valid_end_date,
  invalid_reason
FROM final_ranked
WHERE rn = 1 AND concept_name IS NOT NULL;

-- Add concepts which are absent in source CIEL but present in OMOP CIEL as deprecated concepts
INSERT INTO concept_stage
(
concept_name,
	domain_id,
	vocabulary_id,
	concept_class_id,
	standard_concept,
	concept_code,
	valid_start_date,
	valid_end_date,
	invalid_reason
	)
SELECT DISTINCT ON (c.concept_code)
  c.concept_name, c.domain_id, c.vocabulary_id, c.concept_class_id, NULL::varchar,
  c.concept_code, c.valid_start_date,
  CASE WHEN c.invalid_reason IS NOT NULL THEN c.valid_end_date
       ELSE GREATEST(c.valid_start_date, DATE '2026-11-25' - 1) END,
  COALESCE(c.invalid_reason, 'D')::varchar
FROM concept c
WHERE c.vocabulary_id = 'CIEL'
  AND NOT EXISTS (SELECT 1 FROM sources.ciel_concepts s WHERE s.id = c.concept_code)
  AND NOT EXISTS (SELECT 1 FROM concept_stage t
                  WHERE t.vocabulary_id = 'CIEL' AND t.concept_code = c.concept_code)
ORDER BY c.concept_code, (c.invalid_reason IS NULL) DESC, c.concept_id;

--4. Add synonyms to the concept_synonym_stage
INSERT INTO concept_synonym_stage
(
  synonym_name,
  synonym_concept_code,
  synonym_vocabulary_id,
  language_concept_id
)
WITH locale_map(locale, language_concept_id) AS (
  VALUES
    ('en',4180186),     -- English
    ('am',4182354),     -- Amharic
    ('ar',4181374),     -- Arabic
    ('bn',4052786),     -- Bengali
    ('es',4182511),     -- Spanish
    ('fr',4180190),     -- French
    ('ht',44802876),    -- Haitian
    ('it',4182507),     -- Italian
    ('nl',4182503),     -- Dutch
    ('pt',4181536),     -- Portuguese
    ('ru',4181539),     -- Russian
    ('rw',4175935),     -- Kinyarwanda
    ('sw',4181698),     -- Swahili
    ('ti',4182356),     -- Tigrinya
    ('ur',4059788),     -- Urdu
    ('vi',4181526),     -- Vietnamese
   -- Indonesian uses ISO 639-1 'id'.
    ('id',4183663),     -- Indonesian
    ('km',4183770),     -- Khmer
    ('ne',4175908),     -- Nepali
    ('om',4182349)      -- Oromo
),
src_syn AS (
  SELECT
    btrim(regexp_replace(replace(n.name, chr(160), ' '), '[[:space:]]+', ' ', 'g')) AS synonym_name, -- Normalize whitespace.
    n.concept_id::varchar AS synonym_concept_code,
    CASE replace(lower(btrim(n.locale)), '-', '_')
      WHEN 'pt_br' THEN 'pt' WHEN 'in' THEN 'id' ELSE lower(btrim(n.locale)) END AS locale
  FROM sources.ciel_concept_names n
  WHERE n.locale IS NOT NULL AND n.retired IS NOT TRUE
    AND n.name <> ''
    AND (n.name_type IN ('FULLY_SPECIFIED','SHORT') OR n.name_type IS NULL)
),
src_syn2 AS (
  SELECT * FROM src_syn WHERE synonym_name <> ''
)
SELECT DISTINCT
  s.synonym_name,
  s.synonym_concept_code,
  'CIEL'::varchar,
  m.language_concept_id
FROM src_syn2 s
JOIN locale_map m ON m.locale = s.locale
JOIN concept_stage cs ON cs.concept_code = s.synonym_concept_code AND cs.vocabulary_id = 'CIEL'
WHERE NOT EXISTS (
  SELECT 1
  FROM concept_stage cs2
  WHERE cs2.concept_code = s.synonym_concept_code
    AND s.locale = 'en'
    AND cs2.vocabulary_id = 'CIEL'
    AND lower(cs2.concept_name) = lower(s.synonym_name)
);

--5. Add automated mappings to concept_relationship_stage
INSERT INTO concept_relationship_stage (
  concept_code_1,
  concept_code_2,
  vocabulary_id_1,
  vocabulary_id_2,
  relationship_id,
  valid_start_date,
  valid_end_date,
  invalid_reason
)
SELECT DISTINCT
  a.source_code AS concept_code_1,
  a.target_concept_code AS concept_code_2,
  'CIEL' AS vocabulary_id_1,
  a.target_vocabulary_id AS vocabulary_id_2,
  a.relationship_id AS relationship_id,
  -- Keep an active existing edge's start date; new staged edges start at the pinned release.
  COALESCE(r.valid_start_date, v.latest_update) AS valid_start_date,
  DATE '2099-12-31' AS valid_end_date,
  NULL::varchar AS invalid_reason
FROM maps_for_load_stage a
JOIN vocabulary v ON v.vocabulary_id = 'CIEL'
JOIN concept_stage cs ON cs.concept_code = a.source_code
                     AND cs.vocabulary_id = 'CIEL' AND cs.invalid_reason IS NULL
JOIN concept t ON t.concept_id = a.target_concept_id
              AND t.vocabulary_id = a.target_vocabulary_id
              AND t.concept_code = a.target_concept_code
              AND t.standard_concept = 'S' AND t.invalid_reason IS NULL
              AND v.latest_update BETWEEN t.valid_start_date AND t.valid_end_date
LEFT JOIN concept c
  ON c.concept_code   = a.source_code
 AND c.vocabulary_id  = 'CIEL'
LEFT JOIN LATERAL (
  SELECT min(r0.valid_start_date) AS valid_start_date
  FROM concept_relationship r0
  WHERE r0.concept_id_1 = c.concept_id AND r0.concept_id_2 = a.target_concept_id
    AND r0.relationship_id = a.relationship_id AND r0.invalid_reason IS NULL
    AND v.latest_update BETWEEN r0.valid_start_date AND r0.valid_end_date
) r ON TRUE
WHERE a.target_concept_code IS NOT NULL
  AND a.relationship_id IS NOT NULL
  AND rank_num in (1, 2);

--6. Apply exact mapping deprecations.
DELETE FROM concept_relationship_stage r
USING concept_relationship_manual_updated a
WHERE r.vocabulary_id_1 = 'CIEL' AND a.invalid_reason = 'D'
  AND (r.concept_code_1,r.concept_code_2,r.vocabulary_id_2,r.relationship_id)
    = (a.concept_code_1,a.concept_code_2,a.vocabulary_id_2,a.relationship_id);

--7. Add manual relationships
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.ProcessManualRelationships();
END $_$;

--7a. Preserve question/answer, set membership and dose form group relationships.
WITH source_edges AS (
  SELECT DISTINCT btrim(m.from_concept_code) AS source_code,
         btrim(m.to_concept_code) AS member_code,
         CASE upper(btrim(m.map_type))
           WHEN 'Q-AND-A' THEN 'Has Answer'
           WHEN 'CONCEPT-SET' THEN 'Has component'
           WHEN 'ROUTE OF ADMINISTRATION' THEN 'Has route of admin'
         END AS rel
  FROM sources.ciel_mappings m
  JOIN sources.ciel_concepts parent ON parent.id::text = btrim(m.from_concept_code)
  JOIN sources.ciel_concepts child ON child.id::text = btrim(m.to_concept_code)
  WHERE m.retired IS FALSE AND parent.retired IS FALSE AND child.retired IS FALSE
    AND (upper(btrim(m.map_type)) = 'Q-AND-A'
      OR (upper(btrim(m.map_type)) = 'CONCEPT-SET'
          AND parent.concept_class IN ('ConvSet','Survey','Dose Form Group'))
      OR (upper(btrim(m.map_type)) = 'ROUTE OF ADMINISTRATION'
          AND parent.concept_class = 'Dose Form Group'))
    AND rtrim(btrim(m.from_source_url), '/') IN ('/orgs/CIEL/sources/CIEL',
        'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL')
    AND rtrim(btrim(m.to_source_url), '/') IN ('/orgs/CIEL/sources/CIEL',
        'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL')
    AND btrim(m.from_concept_code) <> btrim(m.to_concept_code)
)
INSERT INTO concept_relationship_stage
  (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id,
   valid_start_date, valid_end_date, invalid_reason)
SELECT e.source_code, e.member_code, 'CIEL', 'CIEL', e.rel,
       COALESCE(prior.start_date, v.latest_update), DATE '2099-12-31', NULL::varchar
FROM source_edges e
JOIN vocabulary v ON v.vocabulary_id = 'CIEL'
JOIN concept_stage parent ON parent.concept_code = e.source_code
                        AND parent.vocabulary_id = 'CIEL' AND parent.invalid_reason IS NULL
JOIN concept_stage child ON child.concept_code = e.member_code
                       AND child.vocabulary_id = 'CIEL' AND child.invalid_reason IS NULL
LEFT JOIN concept c1 ON c1.concept_code = e.source_code AND c1.vocabulary_id = 'CIEL'
LEFT JOIN concept c2 ON c2.concept_code = e.member_code AND c2.vocabulary_id = 'CIEL'
LEFT JOIN LATERAL (
  SELECT min(r.valid_start_date) AS start_date
  FROM concept_relationship r
  WHERE r.concept_id_1 = c1.concept_id AND r.concept_id_2 = c2.concept_id
    AND r.relationship_id = e.rel AND r.invalid_reason IS NULL
) prior ON TRUE
WHERE NOT EXISTS (
  SELECT 1 FROM concept_relationship_stage s
  WHERE (s.concept_code_1,s.concept_code_2,s.vocabulary_id_1,s.vocabulary_id_2,s.relationship_id)
      = (e.source_code,e.member_code,'CIEL','CIEL',e.rel)
);

--8. Stage explicit CIEL concept replacements.
WITH declared AS (
  SELECT btrim(m.from_concept_code) AS old_code,
         btrim(m.to_concept_code) AS new_code
  FROM sources.ciel_mappings m
  JOIN vocabulary v ON v.vocabulary_id = 'CIEL'
   AND btrim(m.pulled_source_version) = 'v' || to_char(v.latest_update, 'YYYY-MM-DD')
  WHERE upper(btrim(m.map_type)) = 'REPLACED BY'
    AND m.retired IS FALSE
    AND rtrim(btrim(m.from_source_url), '/') = '/orgs/CIEL/sources/CIEL'
    AND rtrim(btrim(m.to_source_url), '/') = '/orgs/CIEL/sources/CIEL'
    AND NULLIF(btrim(m.from_concept_code), '') IS NOT NULL
  GROUP BY 1, 2
), single_target AS (
  -- Require a unique declared replacement.
  SELECT old_code, min(new_code) AS new_code
  FROM declared
  GROUP BY old_code
  HAVING count(*) = 1
     AND min(new_code) <> ''
     AND min(new_code) <> old_code
), eligible AS (
  SELECT d.old_code, d.new_code,
         COALESCE(prev.valid_start_date, v.latest_update::date) AS valid_start_date
  FROM single_target d
  JOIN vocabulary v ON v.vocabulary_id = 'CIEL'
  JOIN sources.ciel_concepts o ON o.id = d.old_code AND o.retired IS TRUE
    AND btrim(o.pulled_source_version) = 'v' || to_char(v.latest_update, 'YYYY-MM-DD')
  JOIN sources.ciel_concepts n ON n.id = d.new_code AND n.retired IS FALSE
    AND btrim(n.pulled_source_version) = 'v' || to_char(v.latest_update, 'YYYY-MM-DD')
  JOIN concept_stage cs1 ON cs1.concept_code = d.old_code AND cs1.vocabulary_id = 'CIEL'
    AND cs1.invalid_reason IN ('D', 'U')
  JOIN concept_stage cs2 ON cs2.concept_code = d.new_code AND cs2.vocabulary_id = 'CIEL'
    AND cs2.invalid_reason IS NULL
  LEFT JOIN LATERAL (
    SELECT min(r.valid_start_date) AS valid_start_date
    FROM concept c1
    JOIN concept_relationship r ON r.concept_id_1 = c1.concept_id
    JOIN concept c2 ON c2.concept_id = r.concept_id_2
    WHERE c1.vocabulary_id = 'CIEL' AND c1.concept_code = d.old_code
      AND c2.vocabulary_id = 'CIEL' AND c2.concept_code = d.new_code
      AND r.relationship_id = 'Concept replaced by' AND r.invalid_reason IS NULL
  ) prev ON TRUE
  WHERE NOT EXISTS (
    -- Preserve staged manual replacements.
    SELECT 1 FROM concept_relationship_stage s
    WHERE s.vocabulary_id_1 = 'CIEL' AND s.concept_code_1 = d.old_code
      AND s.relationship_id IN ('Concept replaced by', 'Concept same_as to',
                                'Concept alt_to to', 'Concept was_a to')
  )
)
INSERT INTO concept_relationship_stage (
  concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2,
  relationship_id, valid_start_date, valid_end_date, invalid_reason
)
SELECT old_code, new_code, 'CIEL', 'CIEL', 'Concept replaced by',
       valid_start_date, DATE '2099-12-31', NULL
FROM eligible;

-- Mark retired concepts with a staged replacement as upgraded.
UPDATE concept_stage cs
SET invalid_reason = 'U',
    valid_end_date = COALESCE(cs.valid_end_date,
                              GREATEST(cs.valid_start_date, v.latest_update - 1))
FROM vocabulary v
WHERE v.vocabulary_id = 'CIEL' AND cs.vocabulary_id = v.vocabulary_id
  AND cs.invalid_reason = 'D'
  AND EXISTS (
    SELECT 1 FROM concept_relationship_stage s
    WHERE s.vocabulary_id_1 = cs.vocabulary_id AND s.concept_code_1 = cs.concept_code
      AND s.relationship_id IN ('Concept replaced by', 'Concept same_as to',
                                'Concept alt_to to', 'Concept was_a to')
      AND s.invalid_reason IS NULL
  );

--9. Working with replacement mappings
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.CheckReplacementMappings();
END $_$;

--10. Add mapping from deprecated to fresh concepts
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.AddFreshMAPSTO();
END $_$;

--11. Deprecate 'Maps to' mappings to deprecated and upgraded concepts
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.DeprecateWrongMAPSTO();
END $_$;

--12. Delete ambiguous 'Maps to' mappings
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.DeleteAmbiguousMAPSTO();
END $_$;

--12a. Apply exact deprecations after replacement processing.
DELETE FROM concept_relationship_stage r
USING concept_relationship_manual_updated a
WHERE r.vocabulary_id_1 = 'CIEL' AND a.invalid_reason = 'D'
  AND (r.concept_code_1,r.concept_code_2,r.vocabulary_id_2,r.relationship_id)
    = (a.concept_code_1,a.concept_code_2,a.vocabulary_id_2,a.relationship_id);

--13. Deprecate eligible missing CIEL relationships.
INSERT INTO concept_relationship_stage (
  concept_code_1,
  concept_code_2,
  vocabulary_id_1,
  vocabulary_id_2,
  relationship_id,
  valid_start_date,
  valid_end_date,
  invalid_reason
)
SELECT
  c.concept_code AS concept_code_1,
  d.concept_code AS concept_code_2,
  c.vocabulary_id AS vocabulary_id_1,
  d.vocabulary_id AS vocabulary_id_2,
  r.relationship_id AS relationship_id,
  r.valid_start_date,
  GREATEST(r.valid_start_date, v.latest_update::date - 1) AS valid_end_date,
  'D' AS invalid_reason
FROM concept_relationship r
JOIN concept c
  ON c.concept_id = r.concept_id_1
 AND c.vocabulary_id = 'CIEL'
JOIN concept d
  ON d.concept_id = r.concept_id_2
JOIN vocabulary v
  ON v.vocabulary_id = c.vocabulary_id
WHERE r.invalid_reason IS NULL
  AND (
      EXISTS (SELECT 1 FROM concept_relationship_manual_updated a
              WHERE a.invalid_reason = 'D' AND (a.concept_code_1,a.concept_code_2,a.vocabulary_id_2,a.relationship_id)
                  = (c.concept_code,d.concept_code,d.vocabulary_id,r.relationship_id))
      OR (r.relationship_id IN ('Has Answer','Has component') AND d.vocabulary_id = 'CIEL')
      OR (r.relationship_id = 'Has route of admin' AND d.vocabulary_id = 'CIEL'
          AND c.concept_class_id = 'Dose Form Group')
      OR EXISTS (
          SELECT 1 FROM concept_stage cs
          WHERE cs.concept_code = c.concept_code AND cs.vocabulary_id = 'CIEL'
            AND cs.invalid_reason IN ('D','U') AND r.relationship_id IN ('Maps to','Maps to value')
      )
  )
  AND NOT EXISTS (
        SELECT 1
        FROM concept_relationship_stage s
        WHERE s.concept_code_1 = c.concept_code
          AND s.vocabulary_id_1 = c.vocabulary_id
          AND s.relationship_id = r.relationship_id
          AND s.concept_code_2 = d.concept_code
          AND s.vocabulary_id_2 = d.vocabulary_id
      );

-- Assign a unique Standard Maps to domain; otherwise retain the class-based domain.
WITH resolved_domain AS (
  SELECT r.concept_code_1, min(t.domain_id) AS domain_id
  FROM concept_relationship_stage r
  JOIN concept t ON t.concept_code = r.concept_code_2 AND t.vocabulary_id = r.vocabulary_id_2
  WHERE r.vocabulary_id_1 = 'CIEL' AND r.relationship_id = 'Maps to'
    AND r.invalid_reason IS NULL AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
    AND t.standard_concept = 'S' AND t.invalid_reason IS NULL
    AND DATE '2026-11-25' BETWEEN t.valid_start_date AND t.valid_end_date
  GROUP BY r.concept_code_1 HAVING count(DISTINCT t.domain_id) = 1
)
UPDATE concept_stage c SET domain_id = d.domain_id
FROM resolved_domain d
WHERE c.vocabulary_id = 'CIEL' AND c.concept_code = d.concept_code_1
  AND c.invalid_reason IS NULL
  AND c.domain_id IS DISTINCT FROM d.domain_id;

-- Staging tables are ready for vocabulary QA and GenericUpdate.
