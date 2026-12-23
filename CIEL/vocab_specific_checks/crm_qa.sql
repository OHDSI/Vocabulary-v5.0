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
-- Validate manual input integrity before staging. Check value families after automatic and manual mappings are combined.
WITH rows AS (
    SELECT m.*, count(*) OVER (
        PARTITION BY concept_code_1, vocabulary_id_1, concept_code_2, vocabulary_id_2, relationship_id
    ) AS duplicate_count
    FROM concept_relationship_manual_updated m
), issues AS (
    SELECT 'duplicate typed input'::text AS error_type, m.* FROM rows m WHERE duplicate_count > 1
    UNION ALL
    SELECT 'wrong source vocabulary, missing code, type or status', m.*
    FROM rows m
    WHERE m.vocabulary_id_1 IS DISTINCT FROM 'CIEL'
      OR NULLIF(btrim(m.concept_code_1),'') IS NULL
      OR NULLIF(btrim(m.concept_code_2),'') IS NULL
      OR NULLIF(btrim(m.vocabulary_id_2),'') IS NULL
      OR COALESCE(m.relationship_id,'') NOT IN ('Maps to','Maps to value')
      OR COALESCE(NULLIF(btrim(m.invalid_reason),''),'') NOT IN ('','D')
      OR (NULLIF(btrim(m.invalid_reason),'') IS NULL AND m.valid_end_date IS DISTINCT FROM DATE '2099-12-31')
      OR (m.invalid_reason = 'D' AND m.valid_end_date > DATE '2026-11-25')
      OR m.valid_start_date IS NULL OR m.valid_start_date > DATE '2026-11-25'
    UNION ALL
    SELECT 'missing, ambiguous, expired or non-standard approved target', m.*
    FROM rows m
    WHERE NULLIF(m.invalid_reason,'') IS NULL AND
          (SELECT count(*) FROM concept c WHERE c.concept_code = m.concept_code_2
             AND c.vocabulary_id = m.vocabulary_id_2 AND c.standard_concept = 'S'
             AND c.invalid_reason IS NULL
             AND DATE '2026-11-25' BETWEEN c.valid_start_date AND c.valid_end_date) <> 1
    UNION ALL
    SELECT 'inverted date interval in input', m.*
    FROM rows m WHERE m.valid_start_date > m.valid_end_date
)
SELECT error_type, count(*) AS cnt
FROM issues GROUP BY 1 ORDER BY 1;
