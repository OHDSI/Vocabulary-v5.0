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
* Authors: Jeremy Warner, Peter Yang ;Dmitry Dymshyts, Timur Vakhitov; Robert Miller, Aliaksei Katyshou; Vlad Korsik, Anton Tatur, Masha Khitrun
* OHDSI Oncology WG  incl. Asieh Golozar, Christian Reich
* Date: 2025
**************************************************************************/

--1. Update latest_update field to new date
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.SetLatestUpdate(
	pVocabularyName			=> 'HemOnc',
	pVocabularyDate			=> (SELECT vocabulary_date FROM sources.hemonc_cs LIMIT 1),
	pVocabularyVersion		=>  (SELECT vocabulary_version  FROM sources.hemonc_cs LIMIT 1),
	pVocabularyDevSchema	=> 'DEV_HEMONC'
);
END $_$;

--2. Truncate all working tables
TRUNCATE TABLE concept_stage;
TRUNCATE TABLE concept_relationship_stage;
TRUNCATE TABLE concept_synonym_stage;
TRUNCATE TABLE pack_content_stage;
TRUNCATE TABLE drug_strength_stage;

--3. Create concept_stage. Take only the following concept classes in the first iteration
INSERT INTO concept_stage
SELECT NULL AS concept_id,
	concept_name,
	CASE
		WHEN h.concept_class_id IN (
				'Procedure',
				'Context'
				)
			THEN 'Procedure'
		WHEN h.concept_class_id IN (
				'Component',
				'Brand Name',
				'Component Class',
				'Route',
				'Regimen Class',
				'Salt Form' -- salt/ester forms of components -- added as new concept class in Dec-2026 (discussed at Oncology WG)
				)
			THEN 'Drug'
		WHEN h.concept_class_id = 'Condition'
			THEN 'Condition'
		WHEN h.concept_class_id IN (
				'Regimen',
				'Modality',
				'Synthetic Regimen' -- added as new concept class in Dec-2026 (discussed at Oncology WG)
				)
			THEN 'Regimen' --https://github.com/OHDSI/OncologyWG/issues/69
		WHEN h.concept_class_id IN (
				'Intent', -- Curative / Preventive / ... -- added as new concept class in Dec-2026 (discussed at Oncology WG)
				'Setting' -- line / induction / any line -- added as new concept class in Dec-2026 (discussed at Oncology WG)
				)
			THEN 'Observation'
		ELSE 'Undefined'
		END AS domain_id,
	h.vocabulary_id,
	h.concept_class_id,
	CASE
		WHEN h.concept_class_id IN (
				'Regimen Class',
				'Component Class'	-- Added 2024/01/10
				)
			THEN 'C'
		WHEN h.concept_class_id IN (
				'Modality', -- can be used as a generic Regimen when we don't know what exact Chemo or Hormonotherapy patient got
				'Synthetic Regimen'  -- defines as standard to make it visible for Regimen derivation tools
				)
			THEN 'S'
		WHEN h.standard_concept = ''
			THEN NULL
		ELSE h.standard_concept
		END AS standard_concept,
	h.concept_code,
	h.valid_start_date,
	h.valid_end_date,
	NULLIF(h.invalid_reason, '') AS invalid_reason
FROM sources.hemonc_cs h
WHERE h.concept_class_id IN (
		'Component Class', -- looks like ATC, perhaps require additional mapping to ATC, in a first run make them "C", then replace with ATC, still a lot of work
		'Component', -- ingredient, Standard if there's no equivalent in Rx, RxE
		'Context', -- therapy intent or line or other Context, STANDARD
		'Regimen', -- Standard
		'Brand Name', -- need to map to RxNorm, RxNorm Extension if possible, if not - leave it as is
		'Route',
		'Procedure',
		--added 30-Aug-2019
		'Modality',
		'Condition',
		--added 4/28/2020
		'Regimen Class',
		--added for new HemOnc dev_hemonc
		'Synthetic Regimen', -- split from Regimen; names <=255, no truncate needed
		'Salt Form',
		'Setting',
		'Intent'
		)
	AND h.concept_name IS NOT NULL;

--4. Create concept_relationship_stage
INSERT INTO concept_relationship_stage (
	concept_code_1,
	concept_code_2,
	vocabulary_id_1,
	vocabulary_id_2,
	relationship_id,
	valid_start_date,
	valid_end_date
	)
SELECT DISTINCT r.concept_code_1,
	r.concept_code_2,
	r.vocabulary_id_1,
	r.vocabulary_id_2,
	CASE
	    WHEN r.relationship_id = 'Has synthetic regimen'
			THEN 'Has synth regimen'
		WHEN r.relationship_id = 'Is historical in adult'
			THEN 'Is hist in adult'
		WHEN r.relationship_id = 'Is current in adult'
			THEN 'Is curr in adult'
		WHEN r.relationship_id = 'Is current in pediatric'
			THEN 'Is curr in ped'
		WHEN r.relationship_id IN (
				'Has investigational use',
				'Has invstg use'
				)
			THEN 'Has investig use'
		WHEN r.relationship_id = 'Is historical in pediatric'
			THEN 'Is hist in ped'
		-- new  relationship_id  -- added as new relationship in Dec-2026 (discussed at Oncology WG)
		WHEN r.relationship_id = 'Has allograft suppressor'
			THEN 'Has allo suppressor'
		WHEN r.relationship_id = 'Has alternate route formulation'
			THEN 'Has alt route form'
		WHEN r.relationship_id = 'Has restorative tx Rx'
			THEN 'Has restorative Rx'
		ELSE r.relationship_id
		END AS relationship_id,
	(
		SELECT latest_update
		FROM vocabulary
		WHERE vocabulary_id = 'HemOnc'
		) AS valid_start_date,
	TO_DATE('20991231', 'yyyymmdd') AS valid_end_date
FROM sources.hemonc_crs r
JOIN concept_stage cs ON cs.concept_code = r.concept_code_1
	AND cs.vocabulary_id = r.vocabulary_id_1
LEFT JOIN concept c ON c.concept_code = r.concept_code_2
	AND c.vocabulary_id = r.vocabulary_id_2
	AND c.vocabulary_id IN (
		'RxNorm',
		'RxNorm Extension'
		)
LEFT JOIN concept_stage cs2 ON cs2.concept_code = r.concept_code_2
	AND cs2.vocabulary_id = r.vocabulary_id_2
WHERE r.relationship_id NOT IN (
    -- these aren't investigated well yet
                                'Was studied in', --looks irrelevant and non-needed as it's combined
                                'Has been compared to',
                                'Can be preceded by',
                                'Can be followed by',
                                'May require',
                                'Has major class',
                                'Has minor class',
                                'Was NMPA approved yr',
                                'Was PMDA approved yr',
                                'Was FDA approved yr',
                                'Was EMA approved yr',
                                'Was HC approved yr',
                                'Had experimental design',
                                'Has second author',
                                'Has middle author',
                                'Has first author',
                                'Has last author',
                                'Has study group',
                                'Has study type',
                                'Has reported endpt',
                                'Has min cycle length',
                                'Has max cycle length',
                                'Has min cycle num',
                                'Has max cycle num',
                                'Was published year',
                                'Has min duration',
                                'Has max duration',
                                'Has PMCID',
                                'Has PMID',
                                'Has trial ID',
                                'Was published in',
                                'Has DOI',
                                'Has URL',
                                'Has reference'
)
	--Antithymocyte globulin rabbit ATG was mapped to Thymoglobulin (Brand Name) , correct mapping will be added below
	AND NOT (
		r.concept_code_1 = '37'
		AND r.concept_code_2 = '225741'
		AND r.relationship_id = 'Maps to'
		)
	AND NOT (
		c.concept_code IS NULL
		AND cs2.concept_code IS NULL
		);

--5. Update relationships to precise ingredient, replace Precise Ingredient with Ingredient
UPDATE concept_relationship_stage crs
SET concept_code_2 = i.concept_code_2,
	vocabulary_id_2 = i.vocabulary_id_2
FROM (
	SELECT c1.concept_code concept_code_1,
		c1.vocabulary_id vocabulary_id_1,
		c2.concept_code concept_code_2,
		c2.vocabulary_id vocabulary_id_2
	FROM concept_relationship r
	JOIN concept c1 ON c1.concept_id = r.concept_id_1
		AND c1.vocabulary_id = 'RxNorm'
		AND c1.concept_class_id = 'Precise Ingredient'
	JOIN concept c2 ON c2.concept_id = r.concept_id_2
		AND c2.concept_class_id = 'Ingredient'
		AND c2.standard_concept = 'S'
	WHERE r.relationship_id = 'Form of'
		AND r.invalid_reason IS NULL
	) i
WHERE crs.concept_code_2 = i.concept_code_1
	AND crs.vocabulary_id_2 = i.vocabulary_id_1;

--6. Update wrong 'Maps to' and relationships from Regimen to Drugs to Brand Names
--and one totally incorrect drug form
--to do, make this step automatic
UPDATE concept_relationship_stage crs
SET concept_code_2 = i.new_code,
	vocabulary_id_2 = i.new_vocab
FROM (
	SELECT DISTINCT crs.concept_code_2 AS old_code,
		crs.vocabulary_id_2 AS old_vocab,
		c2.concept_code AS new_code,
		c2.vocabulary_id AS new_vocab
	FROM concept_relationship_stage crs
	JOIN concept c1 ON c1.concept_code = crs.concept_code_2
		AND c1.vocabulary_id = crs.vocabulary_id_2
		AND c1.vocabulary_id = 'RxNorm'
		AND c1.concept_class_id = 'Brand Name'
	JOIN concept_relationship cr ON cr.concept_id_1 = c1.concept_id
		AND cr.relationship_id = 'Brand name of'
		AND cr.invalid_reason IS NULL
	JOIN concept c2 ON c2.concept_id = cr.concept_id_2
		AND c2.concept_class_id = 'Ingredient'
		AND c2.standard_concept = 'S'
	JOIN concept_stage cs ON cs.concept_code = crs.concept_code_1
		AND cs.concept_name NOT LIKE '% and %' -- avoiding the combinatory drugs, they are mapped manually, see union below
		AND c1.concept_code NOT IN (
			'2119715',
			'1927886'
			) -- Herceptin Hylecta , Rituxan Hycela -  need to make better automatic work-aroud when have time
	WHERE crs.relationship_id IN (
			'Maps to',
			'Has antineopl Rx',
			'Has immunosuppr Rx',
			'Has local therap Rx',
			'Has support med Rx'
			)
	--Clinical Drug Forms Picked up manually

	UNION ALL

	SELECT '1552344',
		'RxNorm',
		'2044421',
		'RxNorm'

	UNION ALL

	SELECT '1670317',
		'RxNorm',
		'1670309',
		'RxNorm'

	UNION ALL

	SELECT '794048',
		'RxNorm',
		'1942741',
		'RxNorm'

	UNION ALL

	SELECT '2119715',
		'RxNorm',
		'2119717', -- Herceptin Hylecta , Hyaluronidase / trastuzumab Injection [Herceptin Hylecta]
		'RxNorm'

	UNION ALL

	SELECT '1927886',
		'RxNorm',
		'1927888', -- Rituxan Hycela , Hyaluronidase / rituximab Injection [Rituxan Hycela]
		'RxNorm'
	) i
WHERE crs.concept_code_2 = i.old_code
	AND crs.vocabulary_id_2 = i.old_vocab;

--7. Build mappings to missing RxNorm, RxNorm Extension, need to do this because of RxNorm updates and adds new ingredients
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
SELECT cs.concept_code,
	c.concept_code,
	cs.vocabulary_id,
	c.vocabulary_id,
	'Maps to' AS relationship_id,
	cs.valid_start_date,
	cs.valid_end_date,
	CASE
		WHEN cs.valid_end_date = TO_DATE('20991231', 'yyyymmdd')
			THEN NULL
		ELSE 'D'
		END AS invalid_reason
FROM concept_stage cs
LEFT JOIN concept_relationship_stage crs ON crs.concept_code_1 = cs.concept_code
	AND crs.vocabulary_id_1 = cs.vocabulary_id
	AND crs.vocabulary_id_2 LIKE 'Rx%'
	AND crs.relationship_id = 'Maps to'
JOIN concept c ON LOWER(c.concept_name) = LOWER(cs.concept_name)
	AND c.standard_concept = 'S'
	AND c.vocabulary_id LIKE 'Rx%'
WHERE cs.concept_class_id = 'Component'
	AND crs.concept_code_1 IS NULL;

--8. Build relationship from Regimen to Standard concepts
--only for newly added mappings between HemOnc and RxNorm (E)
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
SELECT *
FROM (
	SELECT cs1.concept_code AS concept_code_1,
		r2.concept_code_2,
		cs1.vocabulary_id AS vocabulary_id_1,
		r2.vocabulary_id_2,
		CASE r.relationship_id
			WHEN 'Has antineoplastic'
				THEN 'Has antineopl Rx'
			WHEN 'Has immunosuppressor'
				THEN 'Has immunosuppr Rx'
			WHEN 'Has local therapy'
				THEN 'Has local therap Rx'
			WHEN 'Has supportive med'
				THEN 'Has support med Rx'
			WHEN 'Has AB-drug cjgt'
				THEN 'Has AB-drug cjgt Rx'
			WHEN 'Has immunotherapy'
				THEN 'Has immunotherapy Rx'
			WHEN 'Has targeted therapy'
				THEN 'Has targeted tx Rx'
			WHEN 'Has cytotoxic chemo'
				THEN 'Has cytotox chemo Rx'
			WHEN 'Has radioconjugate'
				THEN 'Has radiocjgt Rx'
			WHEN 'Has Has radioconjugate Rx'
				THEN 'Has radiocjgt Rx'
			WHEN 'Has endocrine tx'
				THEN 'Has endocrine tx Rx'
			WHEN 'Has radiotherapy'
				THEN 'Has radiotherapy Rx'
			WHEN 'Has pept-drug cjgt'
				THEN 'Has pept-drg cjg Rx'
			WHEN 'Has growth factor'
				THEN 'Has growth factor Rx'
			-- after step 4 rename: source 'Has allograft suppressor' is already 'Has allo suppressor' in stage
			WHEN 'Has allo suppressor'
				THEN 'Has allo suppr Rx'
			WHEN 'Has restorative tx'
				THEN 'Has restorative Rx' -- shortened; same id as step 4 rename of source 'Has restorative tx Rx'
			ELSE NULL
			END AS relationship_id,
		cs1.valid_start_date,
		cs1.valid_end_date,
		CASE
			WHEN cs1.valid_end_date = TO_DATE('20991231', 'yyyymmdd')
				THEN NULL
			ELSE 'D'
			END AS invalid_reason
	FROM concept_stage cs1
	JOIN concept_relationship_stage r ON r.concept_code_1 = cs1.concept_code
		AND r.vocabulary_id_1 = cs1.vocabulary_id
	JOIN concept_stage cs2 ON cs2.concept_code = r.concept_code_2
		AND cs2.vocabulary_id = r.vocabulary_id_2
	JOIN concept_relationship_stage r2 ON r2.concept_code_1 = r.concept_code_2
		AND r2.vocabulary_id_2 LIKE 'Rx%'
		AND r2.relationship_id = 'Maps to'
	WHERE cs1.concept_class_id IN ('Regimen','Synthetic Regimen')
		AND cs2.concept_class_id = 'Component'
	) i -- in order not to write the relationship_id case in the last condition, I use subquery
WHERE (
		i.concept_code_1,
		i.vocabulary_id_1,
		i.relationship_id,
		i.concept_code_2,
		i.vocabulary_id_2
		) NOT IN (
		SELECT concept_code_1,
			vocabulary_id_1,
			relationship_id,
			concept_code_2,
			vocabulary_id_2
		FROM concept_relationship_stage
		);

--9. Get rid of concept_relationship_stage duplicates
DELETE
FROM concept_relationship_stage crs
WHERE EXISTS (
		SELECT 1
		FROM concept_relationship_stage crs_int
		WHERE crs_int.concept_code_1 = crs.concept_code_1
			AND crs_int.concept_code_2 = crs.concept_code_2
			AND crs_int.vocabulary_id_1 = crs.vocabulary_id_1
			AND crs_int.vocabulary_id_2 = crs.vocabulary_id_2
			AND crs_int.relationship_id = crs.relationship_id
			AND crs_int.ctid > crs.ctid
		);

--10. To build hierarchy relationships from RxNorm (E) concepts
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
SELECT DISTINCT --results in  Duplications, which should be fine as we can have different ways to go through
	rb.concept_code_2 AS concept_code_1,
	ra.concept_code_2 AS concept_code_2,
	rb.vocabulary_id_2 AS vocabulary_id_1,
	ra.vocabulary_id_2 AS vocabulary_id_2,
	'Subsumes' AS relationship_id,
	ra.valid_start_date,
	ra.valid_end_date,
	ra.invalid_reason
FROM concept_relationship_stage ra --component  to rxnorm
JOIN concept_relationship_stage rb ON rb.concept_code_1 = ra.concept_code_1
	AND rb.vocabulary_id_1 = ra.vocabulary_id_1
	AND rb.relationship_id = 'Is a'
	AND rb.invalid_reason IS NULL -- component to component class
WHERE ra.relationship_id = 'Maps to'
	AND ra.invalid_reason IS NULL
	AND (	-- prevent duplication inserts (comment above says no issue with it but... caused issue)
			rb.concept_code_2,
			ra.concept_code_2,
			'Subsumes'
		) NOT IN (
		SELECT
			concept_code_1,
			concept_code_2,
			relationship_id
		FROM concept_relationship_stage
		);

--11. Concept synonym
INSERT INTO concept_synonym_stage (
	synonym_concept_code,
	synonym_vocabulary_id,
	synonym_name,
	language_concept_id
	)
SELECT DISTINCT 	-- distinct added to avoid duplicates; otherwise->(ERROR: duplicate key value violates unique constraint "idx_pk_css")
	css.synonym_concept_code,
	css.synonym_vocabulary_id,
	REPLACE(css.synonym_name, '<sup>', '') AS synonym_name, -- fall2022 brings <syp>  is curated manually to make synonyms more reliable
	css.language_concept_id
FROM sources.hemonc_css css
JOIN concept_stage cs ON cs.concept_code = css.synonym_concept_code
	AND cs.vocabulary_id = css.synonym_vocabulary_id
	-- 15704 has empty name, typo, I suppose
	AND css.synonym_name IS NOT NULL
	AND css.synonym_name NOT ILIKE '%\\>%'; --\\>  fall2022 release brings synonyms with URL structure for regimens

--11.1 Concept synonym cleanup
--delete rows not existing in CS
DELETE
FROM concept_synonym_manual csm
WHERE EXISTS (
		SELECT 1
		FROM concept_synonym_manual csm1
		LEFT JOIN concept_stage cs ON csm1.synonym_concept_code = cs.concept_code
		WHERE cs.concept_code IS NULL
			AND csm.synonym_concept_code = csm1.synonym_concept_code
		);

--11.2 Working with manual synonyms
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.ProcessManualSynonyms();
END $_$;

--12. Replace 'Was replaced by' to 'Concept replaced by' (need to tell Jeremy)
UPDATE concept_relationship_stage
SET relationship_id = 'Concept replaced by'
WHERE relationship_id = 'Was replaced by';

UPDATE concept_stage cs
SET standard_concept = NULL,
	valid_end_date = (
		SELECT v.latest_update - 1
		FROM vocabulary v
		WHERE v.vocabulary_id = cs.vocabulary_id
		),
	invalid_reason = 'U'
FROM concept_relationship_stage crs
WHERE crs.concept_code_1 = cs.concept_code
	AND crs.vocabulary_id_1 = cs.vocabulary_id
	AND crs.relationship_id = 'Concept replaced by'
	AND crs.invalid_reason IS NULL;

--13. Add manual mappings
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.ProcessManualRelationships();
END $_$;

--14. Working with replacement mappings
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.CheckReplacementMappings();
END $_$;

--15.1 Add mapping from deprecated to fresh concepts
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.AddFreshMAPSTO();
END $_$;

--15.2 Add mapping from deprecated to fresh concepts for 'Maps to value'
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.AddFreshMapsToValue();
END $_$;

--16. Deprecate 'Maps to' mappings to deprecated and upgraded concepts
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.DeprecateWrongMAPSTO();
END $_$;

--17. Delete ambiguous 'Maps to' mappings
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.DeleteAmbiguousMAPSTO();
END $_$;

--Osimertinib monotherapy -	Has antineoplastic - Surgery	https://odysseusdataservices.atlassian.net/browse/AVOF-3357
DELETE
FROM concept_relationship_stage
WHERE concept_code_1 = '10746'
	AND relationship_id = 'Has antineoplastic'
	AND concept_code_2 = '14051';

--17.1 Populate missing Regimen-to-Rx relationships
-- after component mapping maintenance.
-- Preserve existing relationships and manual deprecations.

WITH relationship_mapping AS (
    SELECT *
    FROM (VALUES
        ('Has antineoplastic',       'Has antineopl Rx'),
        ('Has immunosuppressor',     'Has immunosuppr Rx'),
        ('Has local therapy',        'Has local therap Rx'),
        ('Has supportive med',       'Has support med Rx'),
        ('Has AB-drug cjgt',         'Has AB-drug cjgt Rx'),
        ('Has immunotherapy',        'Has immunotherapy Rx'),
        ('Has targeted therapy',     'Has targeted tx Rx'),
        ('Has cytotoxic chemo',      'Has cytotox chemo Rx'),
        ('Has radioconjugate',       'Has radiocjgt Rx'),
        ('Has Has radioconjugate Rx', 'Has radiocjgt Rx'),
        ('Has endocrine tx',         'Has endocrine tx Rx'),
        ('Has radiotherapy',         'Has radiotherapy Rx'),
        ('Has pept-drug cjgt',       'Has pept-drg cjg Rx'),
        ('Has growth factor',        'Has growth factor Rx'),
        ('Has allo suppressor',      'Has allo suppr Rx'),
        ('Has restorative tx',       'Has restorative Rx')
    ) AS t(source_relationship, derived_relationship)
),

candidate_relationships AS (
    SELECT DISTINCT
        cs1.concept_code AS concept_code_1,
        drug.concept_code AS concept_code_2,
        cs1.vocabulary_id AS vocabulary_id_1,
        drug.vocabulary_id AS vocabulary_id_2,
        rm.derived_relationship AS relationship_id,
        v.latest_update AS valid_start_date,
        DATE '2099-12-31' AS valid_end_date
    FROM concept_stage cs1

    JOIN concept_relationship_stage r
      ON r.concept_code_1 = cs1.concept_code
     AND r.vocabulary_id_1 = cs1.vocabulary_id
     AND r.invalid_reason IS NULL

    JOIN relationship_mapping rm
      ON rm.source_relationship = r.relationship_id

    JOIN concept_stage cs2
      ON cs2.concept_code = r.concept_code_2
     AND cs2.vocabulary_id = r.vocabulary_id_2
     AND cs2.concept_class_id = 'Component'
     AND cs2.invalid_reason IS NULL

    JOIN concept_relationship_stage r2
      ON r2.concept_code_1 = cs2.concept_code
     AND r2.vocabulary_id_1 = cs2.vocabulary_id
     AND r2.relationship_id = 'Maps to'
     AND r2.invalid_reason IS NULL

    JOIN concept drug
      ON drug.concept_code = r2.concept_code_2
     AND drug.vocabulary_id = r2.vocabulary_id_2
     AND drug.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
     AND drug.standard_concept = 'S'
     AND drug.invalid_reason IS NULL

    JOIN vocabulary v
      ON v.vocabulary_id = cs1.vocabulary_id
     AND v.latest_update IS NOT NULL

    WHERE cs1.vocabulary_id = 'HemOnc'
      AND cs2.vocabulary_id = 'HemOnc'
      AND cs1.concept_class_id IN (
          'Regimen', 'Synthetic Regimen'
      )
      AND cs1.invalid_reason IS NULL
),

missing_relationships AS (
    SELECT c.*
    FROM candidate_relationships c
    JOIN relationship rel
      ON rel.relationship_id = c.relationship_id

    -- Do not overwrite existing stage records,
    -- including deprecated relationships.
    WHERE NOT EXISTS (
        SELECT 1
        FROM concept_relationship_stage s
        WHERE s.concept_code_1 = c.concept_code_1
          AND s.concept_code_2 = c.concept_code_2
          AND s.vocabulary_id_1 = c.vocabulary_id_1
          AND s.vocabulary_id_2 = c.vocabulary_id_2
          AND s.relationship_id = c.relationship_id
    )

    -- Preserve explicit manual deprecations
    -- in both relationship directions.
    AND NOT EXISTS (
        SELECT 1
        FROM concept_relationship_manual m
        WHERE m.invalid_reason IS NOT NULL
          AND (
              (
                  m.concept_code_1 = c.concept_code_1
                  AND m.concept_code_2 = c.concept_code_2
                  AND m.vocabulary_id_1 = c.vocabulary_id_1
                  AND m.vocabulary_id_2 = c.vocabulary_id_2
                  AND m.relationship_id = c.relationship_id
              )
              OR
              (
                  m.concept_code_1 = c.concept_code_2
                  AND m.concept_code_2 = c.concept_code_1
                  AND m.vocabulary_id_1 = c.vocabulary_id_2
                  AND m.vocabulary_id_2 = c.vocabulary_id_1
                  AND m.relationship_id = rel.reverse_relationship_id
              )
          )
    )

    -- Preserve deprecated reverse stage records.
    AND NOT EXISTS (
        SELECT 1
        FROM concept_relationship_stage s
        WHERE s.concept_code_1 = c.concept_code_2
          AND s.concept_code_2 = c.concept_code_1
          AND s.vocabulary_id_1 = c.vocabulary_id_2
          AND s.vocabulary_id_2 = c.vocabulary_id_1
          AND s.relationship_id = rel.reverse_relationship_id
          AND s.invalid_reason IS NOT NULL
    )
)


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
    concept_code_1,
    concept_code_2,
    vocabulary_id_1,
    vocabulary_id_2,
    relationship_id,
    valid_start_date,
    valid_end_date,
    NULL
FROM missing_relationships
ON CONFLICT DO NOTHING;

--18. Build reverse relationship. This is necessary for next point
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
SELECT crs.concept_code_2,
	crs.concept_code_1,
	crs.vocabulary_id_2,
	crs.vocabulary_id_1,
	r.reverse_relationship_id,
	crs.valid_start_date,
	crs.valid_end_date,
	crs.invalid_reason
FROM concept_relationship_stage crs
JOIN relationship r ON r.relationship_id = crs.relationship_id
WHERE NOT EXISTS (
		-- the inverse record
		SELECT 1
		FROM concept_relationship_stage i
		WHERE crs.concept_code_1 = i.concept_code_2
			AND crs.concept_code_2 = i.concept_code_1
			AND crs.vocabulary_id_1 = i.vocabulary_id_2
			AND crs.vocabulary_id_2 = i.vocabulary_id_1
			AND r.reverse_relationship_id = i.relationship_id
		);

--19. Deprecate all relationships in concept_relationship that don't exist in concept_relationship_stage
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
SELECT a.concept_code,
	b.concept_code,
	a.vocabulary_id,
	b.vocabulary_id,
	relationship_id,
	r.valid_start_date,
	CURRENT_DATE,
	'D'
FROM concept a
JOIN concept_relationship r ON a.concept_id = concept_id_1
	AND r.invalid_reason IS NULL
JOIN concept b ON b.concept_id = concept_id_2
WHERE 'HemOnc' IN (
		a.vocabulary_id,
		b.vocabulary_id
		)
	AND NOT EXISTS (
		SELECT 1
		FROM concept_relationship_stage crs_int
		WHERE crs_int.concept_code_1 = a.concept_code
			AND crs_int.concept_code_2 = b.concept_code
			AND crs_int.vocabulary_id_1 = a.vocabulary_id
			AND crs_int.vocabulary_id_2 = b.vocabulary_id
			AND crs_int.relationship_id = r.relationship_id
		);

-- At the end, the three tables concept_stage, concept_relationship_stage and concept_synonym_stage should be ready to be fed into the generic_update.sql script