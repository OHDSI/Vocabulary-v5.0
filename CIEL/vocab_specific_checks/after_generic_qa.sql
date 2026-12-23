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
-- Run after official GenericUpdate, against the same approved working snapshot.
DO $_$
BEGIN
    IF EXISTS (
        SELECT 1 FROM concept_relationship_stage s
        WHERE s.vocabulary_id_1 = 'CIEL'
          AND s.relationship_id IN ('Maps to','Maps to value','Has Answer','Has component','Has route of admin','Concept replaced by')
          AND (s.invalid_reason IS NULL) IS DISTINCT FROM EXISTS (
              SELECT 1 FROM concept_relationship r
              JOIN concept c ON c.concept_id = r.concept_id_1
              JOIN concept t ON t.concept_id = r.concept_id_2
              WHERE (c.concept_code,c.vocabulary_id,t.concept_code,t.vocabulary_id,r.relationship_id)
                  = (s.concept_code_1,s.vocabulary_id_1,s.concept_code_2,s.vocabulary_id_2,s.relationship_id)
                AND r.invalid_reason IS NULL AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
          )
    ) THEN RAISE EXCEPTION 'Effective typed CIEL relationships disagree with final staging'; END IF;

    IF EXISTS (
        SELECT 1 FROM concept_relationship r
        JOIN concept c ON c.concept_id = r.concept_id_1 AND c.vocabulary_id = 'CIEL'
        JOIN relationship rel ON rel.relationship_id = r.relationship_id
        WHERE r.invalid_reason IS NULL
          AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
          AND r.relationship_id IN ('Has Answer','Has component','Has route of admin','Concept replaced by')
          AND NOT EXISTS (
              SELECT 1 FROM concept_relationship b
              WHERE b.concept_id_1 = r.concept_id_2 AND b.concept_id_2 = r.concept_id_1
                AND b.relationship_id = rel.reverse_relationship_id AND b.invalid_reason IS NULL
                AND DATE '2026-11-25' BETWEEN b.valid_start_date AND b.valid_end_date
          )
    ) THEN RAISE EXCEPTION 'CIEL structural or replacement inverse missing after GenericUpdate'; END IF;
END $_$;

-- Verify exact mapping deprecations.
DO $_$
BEGIN
  IF EXISTS (SELECT 1 FROM concept_relationship_manual_updated s
    JOIN concept src ON src.vocabulary_id='CIEL' AND src.concept_code=s.concept_code_1
    JOIN concept dst ON dst.vocabulary_id=s.vocabulary_id_2 AND dst.concept_code=s.concept_code_2
    JOIN concept_relationship r ON r.concept_id_1=src.concept_id
      AND r.concept_id_2=dst.concept_id AND r.relationship_id=s.relationship_id
    WHERE s.invalid_reason = 'D' AND r.invalid_reason IS NULL)
  THEN RAISE EXCEPTION 'Suppressed CIEL edge is active'; END IF;
END $_$;
