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
-- Read-only staging acceptance. Run before GenericUpdate in the working schema.
DO $_$
DECLARE
    v_issue text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM concept_stage WHERE vocabulary_id = 'CIEL' AND invalid_reason IS NULL)
    THEN RAISE EXCEPTION 'CIEL stage is empty'; END IF;

    IF EXISTS (
        SELECT 1 FROM sources.ciel_concepts s
        WHERE s.retired IS FALSE AND NOT EXISTS (
            SELECT 1 FROM concept_stage c WHERE c.vocabulary_id = 'CIEL'
              AND c.concept_code = s.id AND c.invalid_reason IS NULL
        )
    ) THEN RAISE EXCEPTION 'An active source is absent or inactive in CIEL stage'; END IF;

    IF EXISTS (
        SELECT 1 FROM concept_stage c
        LEFT JOIN domain d ON d.domain_id = c.domain_id
        LEFT JOIN concept_class k ON k.concept_class_id = c.concept_class_id
        WHERE c.vocabulary_id = 'CIEL' AND (
              NULLIF(btrim(c.concept_name),'') IS NULL OR d.domain_id IS NULL OR k.concept_class_id IS NULL
              OR c.standard_concept IS NOT NULL OR c.valid_start_date IS NULL OR c.valid_end_date IS NULL
              OR c.valid_start_date > c.valid_end_date)
    ) THEN RAISE EXCEPTION 'Invalid CIEL stage name, domain, class, date or Standard flag'; END IF;

    IF EXISTS (
        SELECT 1 FROM concept_relationship_stage r
        WHERE r.vocabulary_id_1 = 'CIEL'
        GROUP BY r.concept_code_1,r.vocabulary_id_1,r.concept_code_2,r.vocabulary_id_2,r.relationship_id
        HAVING count(*) > 1
    ) OR EXISTS (
        SELECT 1 FROM concept_relationship_stage r
        WHERE r.vocabulary_id_1 = 'CIEL' AND
              (r.valid_start_date IS NULL OR r.valid_end_date IS NULL OR r.valid_start_date > r.valid_end_date)
    ) THEN RAISE EXCEPTION 'Duplicate typed CIEL relationship or invalid interval'; END IF;

    SELECT a.concept_code_1 || ':' || a.relationship_id INTO v_issue
    FROM concept_relationship_manual_updated a
    WHERE (NULLIF(a.invalid_reason,'') IS NULL) IS DISTINCT FROM EXISTS (
        SELECT 1 FROM concept_relationship_stage r
        WHERE (r.concept_code_1,r.vocabulary_id_1,r.concept_code_2,r.vocabulary_id_2,r.relationship_id)
            = (a.concept_code_1,a.vocabulary_id_1,a.concept_code_2,a.vocabulary_id_2,a.relationship_id)
          AND r.invalid_reason IS NULL AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
    )
    LIMIT 1;
    IF v_issue IS NOT NULL THEN RAISE EXCEPTION 'Reviewed CIEL decision not preserved in final stage: %', v_issue; END IF;

    IF EXISTS (
        SELECT 1 FROM concept_relationship_stage r
        WHERE r.vocabulary_id_1 = 'CIEL' AND r.invalid_reason IS NULL
          AND r.relationship_id IN ('Maps to','Maps to value')
          AND NOT EXISTS (
              SELECT 1 FROM concept t WHERE t.concept_code = r.concept_code_2
                AND t.vocabulary_id = r.vocabulary_id_2 AND t.standard_concept = 'S'
                AND t.invalid_reason IS NULL AND DATE '2026-11-25' BETWEEN t.valid_start_date AND t.valid_end_date
          )
    ) THEN RAISE EXCEPTION 'Active CIEL mapping has no eligible Standard target'; END IF;

    IF EXISTS (
        SELECT 1 FROM concept_relationship_stage r
        WHERE r.vocabulary_id_1 = 'CIEL' AND r.relationship_id = 'Maps to value'
          AND r.invalid_reason IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM concept_relationship_stage m
              JOIN concept t ON t.vocabulary_id = m.vocabulary_id_2 AND t.concept_code = m.concept_code_2
              WHERE m.concept_code_1 = r.concept_code_1 AND m.vocabulary_id_1 = 'CIEL'
                AND m.relationship_id = 'Maps to' AND m.invalid_reason IS NULL
                AND t.domain_id IN ('Observation','Measurement') AND t.standard_concept = 'S'
                AND t.invalid_reason IS NULL AND DATE '2026-11-25' BETWEEN t.valid_start_date AND t.valid_end_date
          )
    ) THEN RAISE EXCEPTION 'Active Maps to value without an eligible Observation/Measurement field'; END IF;
END $_$;

-- A unique eligible Standard mapping domain must drive every active CIEL class.
DO $_$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM concept_stage c
    JOIN (
      SELECT r.concept_code_1, min(t.domain_id) AS target_domain
      FROM concept_relationship_stage r
      JOIN concept t ON t.vocabulary_id = r.vocabulary_id_2 AND t.concept_code = r.concept_code_2
      WHERE r.vocabulary_id_1 = 'CIEL' AND r.relationship_id = 'Maps to'
        AND r.invalid_reason IS NULL AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
        AND t.standard_concept = 'S' AND t.invalid_reason IS NULL
        AND DATE '2026-11-25' BETWEEN t.valid_start_date AND t.valid_end_date
      GROUP BY r.concept_code_1 HAVING count(DISTINCT t.domain_id) = 1
    ) d ON d.concept_code_1 = c.concept_code
    WHERE c.vocabulary_id = 'CIEL' AND c.invalid_reason IS NULL
      AND c.domain_id IS DISTINCT FROM d.target_domain
  ) THEN RAISE EXCEPTION 'CIEL domain differs from unique eligible Standard Maps to domain'; END IF;
END $_$;

-- Review different relationship types between identical endpoints.
SELECT r.concept_code_1,r.concept_code_2,r.vocabulary_id_2
FROM concept_relationship_stage r
WHERE r.vocabulary_id_1 = 'CIEL' AND r.invalid_reason IS NULL
  AND r.relationship_id IN ('Maps to','Maps to value')
GROUP BY 1,2,3 HAVING count(DISTINCT r.relationship_id) > 1
ORDER BY 1,2,3;

SELECT r.relationship_id, r.invalid_reason, count(*) AS edge_count
FROM concept_relationship_stage r
WHERE r.vocabulary_id_1 = 'CIEL'
GROUP BY 1,2 ORDER BY 1,2;

SELECT r.concept_code_1, array_agg(DISTINCT t.domain_id ORDER BY t.domain_id) AS target_domains
FROM concept_relationship_stage r
JOIN concept t ON t.vocabulary_id = r.vocabulary_id_2 AND t.concept_code = r.concept_code_2
WHERE r.vocabulary_id_1 = 'CIEL' AND r.relationship_id = 'Maps to' AND r.invalid_reason IS NULL
GROUP BY 1 HAVING count(DISTINCT t.domain_id)>1 ORDER BY 1;

-- Verify exact mapping deprecations.
DO $_$
BEGIN
  IF EXISTS (SELECT 1 FROM concept_relationship_manual_updated s
    JOIN concept_relationship_stage r
      ON (r.concept_code_1,r.concept_code_2,r.vocabulary_id_2,r.relationship_id)
       = (s.concept_code_1,s.concept_code_2,s.vocabulary_id_2,s.relationship_id)
    WHERE s.invalid_reason = 'D' AND r.vocabulary_id_1 = 'CIEL' AND r.invalid_reason IS NULL)
  THEN RAISE EXCEPTION 'Suppressed CIEL edge is active'; END IF;
END $_$;

-- Verify lateral Dose Form Group relationships.
DO $_$
BEGIN
  IF EXISTS (
      SELECT 1 FROM (
          SELECT DISTINCT m.from_concept_code AS source_code,m.to_concept_code AS target_code,
              CASE upper(btrim(m.map_type)) WHEN 'CONCEPT-SET' THEN 'Has component'
                   WHEN 'ROUTE OF ADMINISTRATION' THEN 'Has route of admin' END AS relationship_id
          FROM sources.ciel_mappings m
          JOIN sources.ciel_concepts p ON p.id=m.from_concept_code
          JOIN sources.ciel_concepts t ON t.id=m.to_concept_code
          WHERE p.concept_class='Dose Form Group' AND p.retired IS FALSE AND t.retired IS FALSE
            AND m.retired IS FALSE AND upper(btrim(m.map_type)) IN ('CONCEPT-SET','ROUTE OF ADMINISTRATION')
            AND rtrim(btrim(m.from_source_url),'/') IN ('/orgs/CIEL/sources/CIEL','https://api.openconceptlab.org/orgs/CIEL/sources/CIEL')
            AND rtrim(btrim(m.to_source_url),'/') IN ('/orgs/CIEL/sources/CIEL','https://api.openconceptlab.org/orgs/CIEL/sources/CIEL')
            AND m.from_concept_code<>m.to_concept_code
      ) e WHERE NOT EXISTS (
          SELECT 1 FROM concept_relationship_stage r
          WHERE (r.concept_code_1,r.concept_code_2,r.relationship_id)=(e.source_code,e.target_code,e.relationship_id)
            AND r.vocabulary_id_1='CIEL' AND r.vocabulary_id_2='CIEL' AND r.invalid_reason IS NULL
            AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date)
  ) THEN RAISE EXCEPTION 'Missing active CIEL Dose Form Group lateral source edge'; END IF;
END $_$;
