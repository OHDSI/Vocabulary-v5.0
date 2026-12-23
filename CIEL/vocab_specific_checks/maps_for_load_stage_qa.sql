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
-- Review mixed-domain, mixed-route and hierarchical target families.
WITH ranks AS (
    SELECT * FROM maps_for_load_stage
), issues AS (
    SELECT 'BLOCK' AS severity, 'duplicate exact typed edge' AS error_type, source_code
    FROM ranks
    GROUP BY source_code, target_vocabulary_id, target_concept_code, relationship_id
    HAVING count(*) > 1
    UNION ALL
    SELECT 'BLOCK','target id/code/vocabulary or Standard status mismatch', m.source_code
    FROM ranks m
    WHERE NOT EXISTS (
        SELECT 1 FROM concept c WHERE c.concept_id = m.target_concept_id
          AND c.concept_code = m.target_concept_code AND c.vocabulary_id = m.target_vocabulary_id
          AND c.standard_concept = 'S' AND c.invalid_reason IS NULL
          AND DATE '2026-11-25' BETWEEN c.valid_start_date AND c.valid_end_date
    )
    UNION ALL
    SELECT 'BLOCK','unexpected rank or relationship role', source_code
    FROM ranks
    WHERE rank_num IS NULL OR rank_num NOT IN (1,2) OR COALESCE(relationship_id,'') NOT IN ('Maps to','Maps to value')
    UNION ALL
    SELECT 'REVIEW','multiple target domains', source_code
    FROM ranks GROUP BY source_code HAVING count(DISTINCT target_domain_id) > 1
    UNION ALL
    SELECT 'REVIEW','both direct and crosswalk in bundle', source_code
    FROM ranks GROUP BY source_code HAVING count(DISTINCT rank_num) > 1
    UNION ALL
    SELECT 'REVIEW','hierarchical target pair', m.source_code
    FROM ranks m
    WHERE EXISTS (
        SELECT 1 FROM ranks x
        JOIN concept_ancestor a ON a.ancestor_concept_id = m.target_concept_id
             AND a.descendant_concept_id = x.target_concept_id
        WHERE x.source_code = m.source_code AND x.target_concept_id <> m.target_concept_id
    )
)
SELECT severity, error_type, count(DISTINCT source_code) AS source_count, count(*) AS findings
FROM issues GROUP BY 1,2 ORDER BY 1,2;
