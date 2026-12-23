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
-- 1. Validate the single manual update input and reconcile exact decisions.
-- Active exceptions and explicit D directives share the standard eight columns.
DO $_$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM sources.ciel_source_versions
                   WHERE version = 'v2026-11-25' AND released IS TRUE)
       OR NOT EXISTS (SELECT 1 FROM sources.ciel_concepts)
       OR EXISTS (SELECT 1 FROM sources.ciel_concepts
                  WHERE pulled_source_version IS DISTINCT FROM 'v2026-11-25')
    THEN RAISE EXCEPTION 'Expected a single released CIEL v2026-11-25 snapshot';
    END IF;

    IF EXISTS (
        SELECT 1 FROM concept_relationship_manual_updated a
        WHERE a.vocabulary_id_1 IS DISTINCT FROM 'CIEL'
           OR COALESCE(a.relationship_id,'') NOT IN ('Maps to','Maps to value')
           OR NULLIF(btrim(a.concept_code_1),'') IS NULL
           OR NULLIF(btrim(a.concept_code_2),'') IS NULL
           OR NULLIF(btrim(a.vocabulary_id_2),'') IS NULL
           OR COALESCE(NULLIF(btrim(a.invalid_reason),''),'') NOT IN ('','D')
           OR a.valid_start_date IS NULL OR a.valid_end_date IS NULL
           OR a.valid_start_date > a.valid_end_date
           OR a.valid_start_date > DATE '2026-11-25'
           OR (NULLIF(btrim(a.invalid_reason),'') IS NULL AND a.valid_end_date IS DISTINCT FROM DATE '2099-12-31')
           OR (a.invalid_reason = 'D' AND a.valid_end_date > DATE '2026-11-25')
    ) OR EXISTS (
        SELECT 1 FROM concept_relationship_manual_updated a
        GROUP BY a.concept_code_1,a.concept_code_2,a.vocabulary_id_1,a.vocabulary_id_2,a.relationship_id
        HAVING count(*) > 1
    ) THEN RAISE EXCEPTION 'Invalid or non-unique typed decision in concept_relationship_manual_updated';
    END IF;

    IF EXISTS (
        SELECT 1 FROM concept_relationship_manual_updated a
        LEFT JOIN sources.ciel_concepts c ON c.id = a.concept_code_1 AND c.retired IS FALSE
        WHERE NULLIF(a.invalid_reason,'') IS NULL AND (c.id IS NULL OR
            (SELECT count(*) FROM concept t WHERE t.concept_code = a.concept_code_2
              AND t.vocabulary_id = a.vocabulary_id_2 AND t.standard_concept = 'S'
              AND t.invalid_reason IS NULL
              AND DATE '2026-11-25' BETWEEN t.valid_start_date AND t.valid_end_date) <> 1)
    ) THEN RAISE EXCEPTION 'Manual approval requires an active CIEL source and one active Standard target';
    END IF;
END $_$;

-- Remove redundant legacy overrides with identical mapping sets and dates.
-- Preserve sources with current manual decisions.
WITH legacy AS (
    SELECT c.*, COALESCE((
        SELECT min(r.valid_start_date)
        FROM concept src
        JOIN concept_relationship r ON r.concept_id_1 = src.concept_id
        JOIN concept dst ON dst.concept_id = r.concept_id_2
        WHERE src.vocabulary_id = c.vocabulary_id_1 AND src.concept_code = c.concept_code_1
          AND dst.vocabulary_id = c.vocabulary_id_2 AND dst.concept_code = c.concept_code_2
          AND r.relationship_id = c.relationship_id AND r.invalid_reason IS NULL
          AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
    ), DATE '2026-11-25') AS automatic_start
    FROM concept_relationship_manual c
    WHERE c.vocabulary_id_1 = 'CIEL'
      AND c.relationship_id IN ('Maps to','Maps to value')
      AND NOT EXISTS (
          SELECT 1 FROM concept_relationship_manual_updated a
          WHERE a.concept_code_1 = c.concept_code_1 AND a.vocabulary_id_1 = 'CIEL'
      )
), redundant AS (
    SELECT DISTINCT c.concept_code_1
    FROM legacy c
    WHERE NOT EXISTS (
        SELECT 1 FROM legacy m
        WHERE m.concept_code_1 = c.concept_code_1 AND (
            m.relationship_id <> 'Maps to' OR m.invalid_reason IS NOT NULL
            OR m.valid_end_date IS DISTINCT FROM DATE '2099-12-31'
            OR m.valid_start_date IS DISTINCT FROM m.automatic_start
            OR NOT EXISTS (
                SELECT 1 FROM maps_for_load_stage r
                WHERE r.source_code = m.concept_code_1 AND r.rank_num IN (1,2)
                  AND (r.target_concept_code,r.target_vocabulary_id,r.relationship_id)
                    = (m.concept_code_2,m.vocabulary_id_2,m.relationship_id)
            )
        )
    ) AND NOT EXISTS (
        SELECT 1 FROM maps_for_load_stage r
        WHERE r.source_code = c.concept_code_1 AND r.rank_num IN (1,2)
          AND NOT EXISTS (
              SELECT 1 FROM legacy m
              WHERE (m.concept_code_1,m.concept_code_2,m.vocabulary_id_2,m.relationship_id)
                = (r.source_code,r.target_concept_code,r.target_vocabulary_id,r.relationship_id)
          )
    )
)
DELETE FROM concept_relationship_manual c
USING redundant d
WHERE c.vocabulary_id_1 = 'CIEL' AND c.concept_code_1 = d.concept_code_1
  AND c.relationship_id = 'Maps to';

-- Deprecate explicitly rejected manual relationships.
UPDATE concept_relationship_manual c
SET invalid_reason = 'D',
    valid_end_date = GREATEST(c.valid_start_date, LEAST(c.valid_end_date, DATE '2026-11-25' - 1))
FROM concept_relationship_manual_updated a
WHERE c.vocabulary_id_1 = 'CIEL' AND c.invalid_reason IS NULL AND a.invalid_reason = 'D'
  AND (a.concept_code_1,a.concept_code_2,a.vocabulary_id_1,a.vocabulary_id_2,a.relationship_id)
    = (c.concept_code_1,c.concept_code_2,c.vocabulary_id_1,c.vocabulary_id_2,c.relationship_id);

-- Reactivate approved relationships with a new validity period.
UPDATE concept_relationship_manual c
SET valid_start_date = DATE '2026-11-25', valid_end_date = DATE '2099-12-31', invalid_reason = NULL
FROM concept_relationship_manual_updated a
WHERE (a.concept_code_1,a.concept_code_2,a.vocabulary_id_1,a.vocabulary_id_2,a.relationship_id)
    = (c.concept_code_1,c.concept_code_2,c.vocabulary_id_1,c.vocabulary_id_2,c.relationship_id)
  AND NULLIF(a.invalid_reason,'') IS NULL AND
      (c.invalid_reason IS NOT NULL OR DATE '2026-11-25' NOT BETWEEN c.valid_start_date AND c.valid_end_date);

INSERT INTO concept_relationship_manual
    (concept_code_1,concept_code_2,vocabulary_id_1,vocabulary_id_2,relationship_id,
     valid_start_date,valid_end_date,invalid_reason)
SELECT a.concept_code_1,a.concept_code_2,a.vocabulary_id_1,a.vocabulary_id_2,a.relationship_id,
       a.valid_start_date, a.valid_end_date, NULL
FROM concept_relationship_manual_updated a
WHERE NULLIF(a.invalid_reason,'') IS NULL
  AND NOT EXISTS (
      SELECT 1 FROM concept_relationship_manual c
      WHERE (a.concept_code_1,a.concept_code_2,a.vocabulary_id_1,a.vocabulary_id_2,a.relationship_id)
          = (c.concept_code_1,c.concept_code_2,c.vocabulary_id_1,c.vocabulary_id_2,c.relationship_id)
  );
