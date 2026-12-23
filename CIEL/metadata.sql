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
-- Populate metadata after GenericUpdate in the same session as baseline capture.

DO $_$
BEGIN
  IF to_regclass('pg_temp.ciel_metadata_active_before') IS NULL THEN
    RAISE EXCEPTION 'Capture active CIEL mapping keys before GenericUpdate in the same session';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM ciel_metadata_active_before WHERE workspace_schema=current_schema()) THEN
    RAISE EXCEPTION 'The captured CIEL mapping baseline is empty or belongs to another workspace';
  END IF;
END $_$;

INSERT INTO concept_metadata (concept_id, concept_category, reuse_status)
SELECT c.concept_id, NULL, NULL
FROM concept c WHERE c.vocabulary_id = 'CIEL'
ON CONFLICT (concept_id) DO NOTHING;

WITH attribution_roles(role,mapper,reviewer,mapping_tool) AS (
 VALUES
  ('A1','https://orcid.org/0000-0002-9347-5982','https://orcid.org/0000-0003-4147-1485','MM_C'),
  ('A2','Daryna Ivakhnenko','https://orcid.org/0000-0003-4147-1485','MM_C'),
  ('A3','https://orcid.org/0000-0003-4147-1485','Astra 6.2 (gpt-6.2-astra)','MM_U'),
  ('A4','https://orcid.org/0000-0002-4019-7894','https://orcid.org/0000-0002-9347-5982','AM-lib_C')
), reviewed(source_code,target_vocabulary_id,target_code,relationship_id,role) AS (
 VALUES
  ('103163', 'RxNorm', '216449', 'Maps to', 'A3'), ('103163', 'RxNorm', '74', 'Maps to', 'A1'), ('103200', 'RxNorm', '314674', 'Maps to', 'A1'),
  ('103245', 'RxNorm', '3289', 'Maps to', 'A1'), ('103245', 'RxNorm', '3642', 'Maps to', 'A1'), ('103245', 'RxNorm', '3966', 'Maps to', 'A1'),
  ('103272', 'RxNorm', '5489', 'Maps to', 'A1'), ('103272', 'RxNorm', '636827', 'Maps to', 'A1'), ('103272', 'RxNorm', '8896', 'Maps to', 'A1'),
  ('103574', 'RxNorm', '743', 'Maps to', 'A1'), ('103575', 'RxNorm', '743', 'Maps to', 'A1'), ('103577', 'RxNorm', '743', 'Maps to', 'A1'),
  ('103578', 'RxNorm', '743', 'Maps to', 'A1'), ('103579', 'RxNorm', '324031', 'Maps to', 'A1'), ('103579', 'RxNorm', '743', 'Maps to', 'A1'),
  ('103614', 'RxNorm Extension', 'OMOP3137222', 'Maps to', 'A1'), ('104697', 'SNOMED', '73065000', 'Maps to', 'A3'), ('1091', 'LOINC', 'LA18926-8', 'Maps to', 'A1'),
  ('1100', 'LOINC', 'LA18934-2', 'Maps to', 'A1'), ('1186', 'LOINC', '67453-1', 'Maps to', 'A1'), ('1267', 'LOINC', 'LA6637-8', 'Maps to', 'A1'),
  ('126900', 'Cancer Modifier', 'OMOP4999513', 'Maps to', 'A1'), ('126912', 'Cancer Modifier', 'OMOP5584894', 'Maps to', 'A1'), ('126928', 'Cancer Modifier', 'OMOP4999320', 'Maps to', 'A1'),
  ('126930', 'Cancer Modifier', 'OMOP4998671', 'Maps to', 'A1'), ('126938', 'Cancer Modifier', 'OMOP4999202', 'Maps to', 'A1'), ('126940', 'Cancer Modifier', 'OMOP5584840', 'Maps to', 'A1'),
  ('134244', 'Cancer Modifier', 'OMOP5584812', 'Maps to', 'A1'), ('1362', 'LOINC', 'LA11841-6', 'Maps to', 'A1'), ('1363', 'LOINC', 'LA11842-4', 'Maps to', 'A1'),
  ('1364', 'LOINC', 'LA11843-2', 'Maps to', 'A1'), ('1365', 'LOINC', 'LA11844-0', 'Maps to', 'A1'), ('158738', 'Cancer Modifier', 'OMOP4998671', 'Maps to', 'A1'),
  ('158741', 'Cancer Modifier', 'OMOP4999373', 'Maps to', 'A1'), ('159368', 'LOINC', '67453-1', 'Maps to', 'A1'), ('159410', 'LOINC', 'LA13863-8', 'Maps to', 'A1'),
  ('159529', 'LOINC', '67453-1', 'Maps to', 'A1'), ('159547', 'LOINC', '111551-8', 'Maps to', 'A1'), ('159835', 'LOINC', 'LA9507-0', 'Maps to', 'A1'),
  ('159943', 'LOINC', 'LA21208-6', 'Maps to', 'A1'), ('159958', 'SNOMED', '14788002', 'Maps to', 'A1'), ('159958', 'SNOMED', '131196009', 'Maps to value', 'A1'),
  ('159958', 'SNOMED', '182975000', 'Maps to value', 'A3'), ('1601', 'SNOMED', '19712007', 'Maps to', 'A1'), ('160359', 'Cancer Modifier', 'OMOP5584906', 'Maps to', 'A1'),
  ('160487', 'LOINC', 'LA14989-0', 'Maps to', 'A1'), ('160737', 'LOINC', 'LA9348-9', 'Maps to', 'A1'), ('160825', 'SNOMED', '17964000', 'Maps to', 'A1'),
  ('160846', 'SNOMED', '395077000', 'Maps to', 'A1'), ('160847', 'SNOMED', '395077000', 'Maps to', 'A1'), ('160847', 'SNOMED', '255612005', 'Maps to value', 'A1'),
  ('160848', 'SNOMED', '395077000', 'Maps to', 'A1'), ('160849', 'SNOMED', '395077000', 'Maps to', 'A1'), ('160849', 'SNOMED', '363676003', 'Maps to value', 'A1'),
  ('161236', 'LOINC', '106199-3', 'Maps to', 'A1'), ('161236', 'SNOMED', '394848005', 'Maps to value', 'A1'), ('161237', 'LOINC', '106199-3', 'Maps to', 'A1'),
  ('161237', 'SNOMED', '441808003', 'Maps to value', 'A1'), ('161548', 'LOINC', 'LA14093-1', 'Maps to', 'A1'), ('161636', 'LOINC', '106199-3', 'Maps to', 'A1'),
  ('161636', 'SNOMED', '55561003', 'Maps to value', 'A1'), ('162080', 'SNOMED', '884001', 'Maps to', 'A1'), ('162097', 'SNOMED', '1290436002', 'Maps to', 'A1'),
  ('162098', 'SNOMED', '1290435003', 'Maps to', 'A1'), ('162167', 'RxNorm', '6387', 'Maps to', 'A1'), ('162167', 'RxNorm', '8163', 'Maps to', 'A1'),
  ('162168', 'RxNorm', '7299', 'Maps to', 'A1'), ('162860', 'RxNorm', '36709', 'Maps to', 'A1'), ('162863', 'SNOMED', '452201000124102', 'Maps to', 'A1'),
  ('162980', 'LOINC', '106199-3', 'Maps to', 'A1'), ('162980', 'SNOMED', '33714007', 'Maps to value', 'A1'), ('163051', 'Episode', 'OMOP4997717', 'Maps to', 'A3'),
  ('163051', 'LOINC', 'LA31362-9', 'Maps to', 'A1'), ('163294', 'LOINC', '106199-3', 'Maps to', 'A1'), ('163294', 'SNOMED', '103390000', 'Maps to value', 'A1'),
  ('163417', 'LOINC', 'LA31560-8', 'Maps to', 'A1'), ('163418', 'LOINC', 'LA31561-6', 'Maps to', 'A1'), ('163638', 'SNOMED', '249612005', 'Maps to', 'A1'),
  ('163638', 'SNOMED', '35702001', 'Maps to value', 'A1'), ('163769', 'LOINC', '34791-4', 'Maps to', 'A3'), ('164077', 'SNOMED', '444871000124104', 'Maps to', 'A1'),
  ('164928', 'LOINC', '106199-3', 'Maps to', 'A1'), ('164928', 'SNOMED', '73425007', 'Maps to value', 'A1'), ('165396', 'LOINC', '718-7', 'Maps to', 'A1'),
  ('166546', 'SNOMED', '14788002', 'Maps to', 'A1'), ('166546', 'SNOMED', '30714006', 'Maps to value', 'A1'), ('166547', 'SNOMED', '14788002', 'Maps to', 'A1'),
  ('166547', 'SNOMED', '264841006', 'Maps to value', 'A1'), ('166548', 'SNOMED', '14788002', 'Maps to', 'A1'), ('166548', 'SNOMED', '131196009', 'Maps to value', 'A1'),
  ('166570', 'LOINC', '85432-3', 'Maps to', 'A2'), ('166768', 'SNOMED', '421222001', 'Maps to', 'A1'), ('166768', 'LOINC', 'LA9194-7', 'Maps to value', 'A1'),
  ('167231', 'SNOMED', '397625009', 'Maps to', 'A1'), ('167714', 'SNOMED', '244605003', 'Maps to', 'A1'), ('167722', 'LOINC', 'LA31713-3', 'Maps to', 'A1'),
  ('167802', 'SNOMED', '445031000124107', 'Maps to', 'A1'), ('167803', 'SNOMED', '445021000124109', 'Maps to', 'A1'), ('167804', 'LOINC', 'LA27710-5', 'Maps to', 'A1'),
  ('167805', 'SNOMED', '445111000124102', 'Maps to', 'A1'), ('167806', 'SNOMED', '445111000124102', 'Maps to', 'A1'), ('168087', 'SNOMED', '255599008', 'Maps to', 'A1'),
  ('168159', 'SNOMED', '1156316003', 'Maps to', 'A1'), ('168270', 'LOINC', 'LA9960-1', 'Maps to', 'A1'), ('168271', 'LOINC', 'LA7342-4', 'Maps to', 'A1'),
  ('168749', 'SNOMED', '167608004', 'Maps to', 'A3'), ('169218', 'RxNorm', '2741688', 'Maps to', 'A1'), ('169228', 'RxNorm', '1310546', 'Maps to', 'A1'),
  ('169241', 'LOINC', 'LA34860-9', 'Maps to', 'A3'), ('169242', 'LOINC', 'LA34863-3', 'Maps to', 'A3'), ('169244', 'LOINC', 'LA34863-3', 'Maps to', 'A3'),
  ('169926', 'LOINC', '41636-2', 'Maps to', 'A1'), ('169926', 'SNOMED', '52101004', 'Maps to value', 'A1'), ('169927', 'LOINC', '41638-8', 'Maps to', 'A1'),
  ('169927', 'SNOMED', '52101004', 'Maps to value', 'A1'), ('169928', 'LOINC', '88186-2', 'Maps to', 'A1'), ('169928', 'SNOMED', '52101004', 'Maps to value', 'A1'),
  ('169929', 'LOINC', '88186-2', 'Maps to', 'A1'), ('169929', 'SNOMED', '2667000', 'Maps to value', 'A1'), ('170012', 'RxNorm', '2449', 'Maps to', 'A1'),
  ('170040', 'LOINC', 'LA185-1', 'Maps to', 'A1'), ('1804', 'SNOMED', '444961000124103', 'Maps to', 'A1'), ('1882', 'LOINC', '106199-3', 'Maps to', 'A1'),
  ('1882', 'SNOMED', '25876001', 'Maps to value', 'A1'), ('1883', 'LOINC', '106199-3', 'Maps to', 'A1'), ('1883', 'SNOMED', '103391001', 'Maps to value', 'A1'),
  ('1884', 'LOINC', '106199-3', 'Maps to', 'A1'), ('1884', 'LOINC', 'LA21545-1', 'Maps to value', 'A1'), ('81491', 'RxNorm', '6406', 'Maps to', 'A1'),
  ('81491', 'RxNorm', '743', 'Maps to', 'A1'), ('81491', 'RxNorm', '8031', 'Maps to', 'A1'), ('951', 'SNOMED', '1236986009', 'Maps to', 'A1'),
  ('117728', 'SNOMED', '737294004', 'Maps to value', 'A3'), ('156592', 'OMOP Genomic', 'OMOP4997544', 'Maps to', 'A3'), ('156592', 'SNOMED', '254838004', 'Maps to value', 'A3'),
  ('160342', 'SNOMED', '254838004', 'Maps to value', 'A3')), ranked AS MATERIALIZED (
 SELECT source_code,target_vocabulary_id,target_concept_code AS target_code,relationship_id,
        CASE WHEN count(DISTINCT rule_applied) = 1 THEN min(rule_applied) END AS rule_applied,
        min(rank_num)=2 AND max(rank_num)=2 AS is_crosswalk,
        min(rank_num)=1 AND max(rank_num)=1 AS is_direct
 FROM maps_for_load_stage
 WHERE rank_num IN (1,2)
 GROUP BY source_code,target_vocabulary_id,target_concept_code,relationship_id
), manual_keys AS (
 SELECT DISTINCT concept_code_1 AS source_code,vocabulary_id_2 AS target_vocabulary_id,
        concept_code_2 AS target_code,relationship_id
 FROM concept_relationship_manual_updated
 WHERE vocabulary_id_1='CIEL' AND NULLIF(invalid_reason,'') IS NULL
), manual_sources AS (
 SELECT DISTINCT concept_code_1 AS source_code
 FROM concept_relationship_manual
 WHERE vocabulary_id_1='CIEL' AND relationship_id IN ('Maps to','Maps to value')
   AND invalid_reason IS NULL
   AND DATE '2026-11-25' BETWEEN valid_start_date AND valid_end_date
 UNION
 SELECT source_code FROM manual_keys
), newly_active AS MATERIALIZED (
 SELECT DISTINCT c.concept_id AS concept_id_1,t.concept_id AS concept_id_2,
        s.relationship_id,s.concept_code_1 AS source_code,
        s.vocabulary_id_2 AS target_vocabulary_id,s.concept_code_2 AS target_code
 FROM concept_relationship_stage s
 JOIN concept c ON c.vocabulary_id='CIEL' AND c.concept_code=s.concept_code_1
 JOIN concept t ON t.vocabulary_id=s.vocabulary_id_2 AND t.concept_code=s.concept_code_2
 JOIN concept_relationship e ON e.concept_id_1=c.concept_id AND e.concept_id_2=t.concept_id
     AND e.relationship_id=s.relationship_id AND e.invalid_reason IS NULL
     AND DATE '2026-11-25' BETWEEN e.valid_start_date AND e.valid_end_date
 WHERE s.vocabulary_id_1='CIEL' AND s.relationship_id IN ('Maps to','Maps to value')
   AND c.invalid_reason IS NULL AND t.invalid_reason IS NULL AND t.standard_concept='S'
   AND DATE '2026-11-25' BETWEEN c.valid_start_date AND c.valid_end_date
   AND DATE '2026-11-25' BETWEEN t.valid_start_date AND t.valid_end_date
   AND NULLIF(s.invalid_reason,'') IS NULL
   AND DATE '2026-11-25' BETWEEN s.valid_start_date AND s.valid_end_date
   AND NOT EXISTS (
    SELECT 1 FROM ciel_metadata_active_before b
    WHERE (b.source_code,b.target_vocabulary_id,b.target_code,b.relationship_id)=
      (s.concept_code_1,s.vocabulary_id_2,s.concept_code_2,s.relationship_id)
   )
), single_mapping_sources AS (
 SELECT r.concept_id_1
 FROM concept_relationship r
 JOIN concept c ON c.concept_id=r.concept_id_1 AND c.vocabulary_id='CIEL'
 WHERE r.relationship_id IN ('Maps to','Maps to value')
   AND r.invalid_reason IS NULL
   AND DATE '2026-11-25' BETWEEN r.valid_start_date AND r.valid_end_date
 GROUP BY r.concept_id_1
 HAVING count(*)=1 AND min(r.relationship_id)='Maps to'
), source_predicates AS MATERIALIZED (
 -- Derive a predicate from consistent active direct source evidence for single mappings.
 SELECT n.source_code,n.target_vocabulary_id,n.target_code,n.relationship_id,
        CASE min(upper(btrim(m.map_type)))
          WHEN 'SAME-AS' THEN 'exactMatch'
          WHEN 'NARROWER-THAN' THEN 'broadMatch'
          WHEN 'BROADER-THAN' THEN 'narrowMatch'
        END AS predicate_id
 FROM newly_active n
 JOIN ranked a USING(source_code,target_vocabulary_id,target_code,relationship_id)
 JOIN single_mapping_sources f ON f.concept_id_1=n.concept_id_1
 JOIN sources.ciel_mappings m ON btrim(m.from_concept_code)=n.source_code
    AND m.retired IS FALSE AND m.pulled_source_version='v2026-11-25'
    AND upper(btrim(m.map_type)) IN ('SAME-AS','NARROWER-THAN','BROADER-THAN')
    AND rtrim(btrim(m.from_source_url),'/') IN ('/orgs/CIEL/sources/CIEL',
        'https://api.openconceptlab.org/orgs/CIEL/sources/CIEL')
    AND (
      (m.to_source_name='OMOP-Standard' AND btrim(m.to_concept_code)=n.concept_id_2::text
       AND rtrim(btrim(m.to_source_url),'/') IN ('/orgs/OHDSI/sources/OMOP-Standard',
        'https://api.openconceptlab.org/orgs/OHDSI/sources/OMOP-Standard'))
      OR (btrim(m.to_concept_code)=n.target_code
          AND n.target_vocabulary_id=CASE btrim(m.to_source_name)
              WHEN 'SNOMED-CT' THEN 'SNOMED'
              WHEN 'SNOMED-UK' THEN 'SNOMED'
              WHEN 'SNOMED-US' THEN 'SNOMED'
              WHEN 'RxNORM' THEN 'RxNorm'
              WHEN 'OMOP-RxNORM' THEN 'RxNorm Extension'
              WHEN 'OMOP-RxNorm-Extension' THEN 'RxNorm Extension'
              WHEN 'ICD-10-WHO' THEN 'ICD10'
              WHEN 'ICD-10-WHO-2nd' THEN 'ICD10'
              WHEN 'HL-7-CVX' THEN 'CVX'
              WHEN 'OMOP-Extension' THEN 'OMOP Extension'
              WHEN 'LOINC' THEN 'LOINC'
              WHEN 'UCUM' THEN 'UCUM'
              WHEN 'NAACCR' THEN 'NAACCR'
          END)
    )
 LEFT JOIN manual_sources u USING(source_code)
 LEFT JOIN reviewed x USING(source_code,target_vocabulary_id,target_code,relationship_id)
 WHERE n.relationship_id='Maps to' AND a.is_direct
   AND u.source_code IS NULL AND x.source_code IS NULL
 GROUP BY n.source_code,n.target_vocabulary_id,n.target_code,n.relationship_id
 HAVING count(DISTINCT upper(btrim(m.map_type)))=1
), direct_review_scope AS MATERIALIZED (
 SELECT count(*)=2284
    AND md5(string_agg(concat_ws(chr(31),n.source_code,n.target_vocabulary_id,n.target_code,n.relationship_id),
                       chr(30) ORDER BY n.source_code COLLATE "C", n.target_vocabulary_id COLLATE "C",
                       n.target_code COLLATE "C", n.relationship_id COLLATE "C"))='5898b962d4d80b2a032659a0977bc694'
    AS approved
 FROM newly_active n
 JOIN ranked a USING(source_code,target_vocabulary_id,target_code,relationship_id)
 LEFT JOIN manual_keys m USING(source_code,target_vocabulary_id,target_code,relationship_id)
 WHERE a.is_direct AND a.rule_applied='D1: Released direct MAPS TO'
   AND m.source_code IS NULL
   AND NOT EXISTS (SELECT 1 FROM concept_relationship_metadata z
                   WHERE (z.concept_id_1,z.concept_id_2,z.relationship_id)=
                         (n.concept_id_1,n.concept_id_2,n.relationship_id))
), attributed AS MATERIALIZED (
 SELECT n.*, a.rule_applied, a.is_crosswalk, a.is_direct,
        m.source_code IS NOT NULL AS has_manual,
        CASE WHEN x.role IS NOT NULL THEN x.role
             WHEN g.approved AND a.is_direct AND a.rule_applied='D1: Released direct MAPS TO' AND m.source_code IS NULL
             THEN 'A4' END AS role
 FROM newly_active n CROSS JOIN direct_review_scope g
 LEFT JOIN reviewed x USING(source_code,target_vocabulary_id,target_code,relationship_id)
 LEFT JOIN ranked a USING(source_code,target_vocabulary_id,target_code,relationship_id)
 LEFT JOIN manual_keys m USING(source_code,target_vocabulary_id,target_code,relationship_id)
)
INSERT INTO concept_relationship_metadata (
 concept_id_1,concept_id_2,relationship_id,mapping_source,mapping_tool,mapper,reviewer,relationship_predicate_id
)
SELECT n.concept_id_1,n.concept_id_2,n.relationship_id,
 CASE WHEN n.role='A4' THEN 'CIEL'
      WHEN n.role IS NOT NULL OR n.has_manual THEN NULL
      WHEN n.is_crosswalk THEN 'CIEL; OMOP'
      WHEN n.rule_applied IS NOT NULL THEN 'CIEL' END,
 CASE WHEN n.role IS NOT NULL THEN ar.mapping_tool
      WHEN n.has_manual THEN NULL
      WHEN n.is_crosswalk OR n.rule_applied IS NOT NULL THEN 'AM-lib_U' END,
 coalesce(ar.mapper, CASE WHEN n.is_crosswalk AND NOT n.has_manual THEN 'OHDSI Vocabulary Team'
                          ELSE 'https://orcid.org/0000-0002-4019-7894' END),
 ar.reviewer,
 CASE WHEN n.source_code IN ('169242','169244') AND n.target_vocabulary_id='LOINC'
           AND n.target_code='LA34863-3' AND n.relationship_id='Maps to' THEN 'broadMatch'
      ELSE p.predicate_id END
FROM attributed n
LEFT JOIN attribution_roles ar ON ar.role=n.role
LEFT JOIN source_predicates p USING(source_code,target_vocabulary_id,target_code,relationship_id)
ON CONFLICT (concept_id_1,concept_id_2,relationship_id) DO NOTHING;

-- Preserve existing metadata and leave unsupported fields empty.
