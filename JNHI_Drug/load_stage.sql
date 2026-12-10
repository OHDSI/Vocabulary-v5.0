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
* Authors: Daijiro Wachi
* Date: 2026
**************************************************************************/

-- Phase 1: non-standard concepts only, no 'Maps to' (see readme.md).
-- concept_name is English. English names come from concept_manual; the official Japanese
-- product name is kept as a concept_synonym. Codes that disappear from the price list are
-- deprecated by generic_update.

--1. Update latest_update field to new date
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.SetLatestUpdate(
	pVocabularyName			=> 'JNHI_Drug',
	pVocabularyDate			=> (SELECT vocabulary_date FROM sources.jnhi_drug LIMIT 1),
	pVocabularyVersion		=> (SELECT vocabulary_version FROM sources.jnhi_drug LIMIT 1),
	pVocabularyDevSchema	=> 'DEV_JNHI_DRUG'
);
END $_$;

--2. Truncate all working tables
TRUNCATE TABLE concept_stage;
TRUNCATE TABLE concept_relationship_stage;
TRUNCATE TABLE concept_synonym_stage;
TRUNCATE TABLE pack_content_stage;
TRUNCATE TABLE drug_strength_stage;

--3. Load the drug price listing codes into concept_stage
-- The Japanese product name is a placeholder: step 5 replaces it with the English name from concept_manual
INSERT INTO concept_stage (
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
SELECT DISTINCT ON (s.drug_code) SUBSTR(s.product_name, 1, 255) AS concept_name,
	'Drug' AS domain_id,
	'JNHI_Drug' AS vocabulary_id,
	'Drug Product' AS concept_class_id,
	NULL AS standard_concept,
	s.drug_code AS concept_code,
	(
		SELECT v.latest_update
		FROM vocabulary v
		WHERE v.vocabulary_id = 'JNHI_Drug'
		) AS valid_start_date,
	TO_DATE('20991231', 'yyyymmdd') AS valid_end_date,
	NULL AS invalid_reason
FROM sources.jnhi_drug s
WHERE s.drug_code IS NOT NULL
ORDER BY s.drug_code,
	s.source_file DESC;

--4. Add the official Japanese product name as a synonym
INSERT INTO concept_synonym_stage (
	synonym_name,
	synonym_concept_code,
	synonym_vocabulary_id,
	language_concept_id
	)
SELECT DISTINCT s.product_name AS synonym_name,
	s.drug_code AS synonym_concept_code,
	'JNHI_Drug' AS synonym_vocabulary_id,
	4181524 AS language_concept_id --Japanese
FROM sources.jnhi_drug s
WHERE s.drug_code IS NOT NULL
	AND s.product_name IS NOT NULL;

--5. Append manual concepts (English names)
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.ProcessManualConcepts();
END $_$;

--6. Append manual relationships
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.ProcessManualRelationships();
END $_$;

--7. Add mapping from deprecated to fresh concepts
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.AddFreshMAPSTO();
END $_$;

--8. Deprecate 'Maps to' mappings to deprecated and upgraded concepts
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.DeprecateWrongMAPSTO();
END $_$;

--9. Delete ambiguous 'Maps to' mappings
DO $_$
BEGIN
	PERFORM VOCABULARY_PACK.DeleteAmbiguousMAPSTO();
END $_$;

--10. Check that every concept has an English name
-- Fails while a concept still carries the Japanese placeholder name from step 3
DO $_$
DECLARE
	iCount INT4;
BEGIN
	SELECT COUNT(*)
	INTO iCount
	FROM concept_stage cs
	WHERE cs.vocabulary_id = 'JNHI_Drug'
		AND cs.concept_name ~ '[぀-ヿ一-鿿＀-￯]'; --kana, kanji, full-width forms

	IF iCount > 0 THEN
		RAISE EXCEPTION '% JNHI_Drug concept(s) have no English name in concept_manual', iCount;
	END IF;
END $_$;

-- At the end, the three tables concept_stage, concept_relationship_stage and concept_synonym_stage should be ready to be fed into the generic_update.sql script
