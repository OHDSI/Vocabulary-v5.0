CREATE OR REPLACE FUNCTION vocabulary_pack.RxE_drug_strength_update (
	pDryRun BOOLEAN DEFAULT FALSE
)
RETURNS void
	LANGUAGE plpgsql
AS
$BODY$

/*
Replaces Precise Ingredients with their base Ingredients in the RxNorm Extension drug_strength and ingredient relationships.

Why: RxNorm sometimes turns an Ingredient into a Precise Ingredient (e.g. sodium oxybate 769935 -> oxybate 37002370). RxNorm drugs are
rebuilt by FillDrugStrengthStage every release (it joins Ingredients only), but RxNorm Extension drugs created earlier keep their old
drug_strength rows and 'RxNorm has ing' links (OHDSI/Vocabulary-v5.0#1311).

What it does (RxNorm Extension drugs only; RxNorm rows are rebuilt by FillDrugStrengthStage):
 1. drug_strength_stage: for every RxE drug whose base drug_strength has a valid Precise Ingredient with exactly one valid 'Form of' Ingredient,
    ALL its drug_strength rows are written to the stage with the Precise Ingredient replaced (GenericUpdate deletes the base rows of every RxE drug
    that is in the stage and inserts the stage rows, so the whole set of the drug is needed; box_size is derived from the name by GenericUpdate).
    Rows that are already in the stage (written by RxEFillHierarchyGaps) are corrected in place instead.
 2. concept_relationship_stage: 'RxNorm has ing' / 'RxNorm ing of' links of RxE concepts to a Precise Ingredient are deprecated (D) and the same
    links to the base Ingredient are created when missing (both directions).
Skipped and counted: Precise Ingredients without a valid single Ingredient (Form of), drugs where the replacement would duplicate an ingredient.

Usage: inside RxECleanUP after RxEFillHierarchyGaps (stage already filled), or standalone after the RxE stage is built:
    PERFORM vocabulary_pack.RxE_drug_strength_update();
pDryRun => TRUE only fills the review tables rxe_dsu_map / rxe_dsu_skipped and counts, the stage is not touched.
Then devv5.GenericUpdate() applies it.
*/

DECLARE
	cEND CONSTANT DATE := TO_DATE('20991231', 'yyyymmdd');
	nStageFixed INT;
	nDrugs INT;
	nRows INT;
	nRelD INT;
	nRelA INT;
BEGIN
	--1. Precise Ingredient -> base Ingredient (valid, exactly one target)
	DROP TABLE IF EXISTS rxe_dsu_map;
	CREATE TABLE rxe_dsu_map AS
	SELECT p.concept_id AS precise_id,
		p.concept_code AS precise_code,
		p.vocabulary_id AS precise_vocabulary_id,
		MIN(i.concept_id) AS ingredient_id,
		MIN(i.concept_code) AS ingredient_code,
		MIN(i.vocabulary_id) AS ingredient_vocabulary_id
	FROM concept p
	JOIN concept_relationship f ON f.concept_id_1 = p.concept_id
		AND f.relationship_id = 'Form of'
		AND f.invalid_reason IS NULL
	JOIN concept i ON i.concept_id = f.concept_id_2
		AND i.concept_class_id = 'Ingredient'
		AND i.invalid_reason IS NULL
		AND i.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
	WHERE p.concept_class_id = 'Precise Ingredient'
		AND p.invalid_reason IS NULL
		AND p.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
	GROUP BY p.concept_id, p.concept_code, p.vocabulary_id
	HAVING COUNT(DISTINCT i.concept_id) = 1;
	CREATE UNIQUE INDEX idx_rxe_dsu_map ON rxe_dsu_map (precise_id);
	ANALYZE rxe_dsu_map;

	--2. RxE drugs with a Precise Ingredient in the base drug_strength
	DROP TABLE IF EXISTS rxe_dsu_drugs;
	CREATE TABLE rxe_dsu_drugs AS
	SELECT DISTINCT ds.drug_concept_id
	FROM drug_strength ds
	JOIN concept d ON d.concept_id = ds.drug_concept_id
		AND d.vocabulary_id = 'RxNorm Extension'
		AND d.invalid_reason IS NULL
	JOIN rxe_dsu_map m ON m.precise_id = ds.ingredient_concept_id;
	CREATE UNIQUE INDEX idx_rxe_dsu_drugs ON rxe_dsu_drugs (drug_concept_id);

	-- review: Precise Ingredients that cannot be replaced (no / several valid Ingredients through Form of) and the drugs that stay as they are
	DROP TABLE IF EXISTS rxe_dsu_skipped;
	CREATE TABLE rxe_dsu_skipped AS
	SELECT 'NO_SINGLE_INGREDIENT' AS reason, p.concept_id AS precise_id, p.concept_name AS precise_name, COUNT(DISTINCT ds.drug_concept_id) AS drugs
	FROM drug_strength ds
	JOIN concept p ON p.concept_id = ds.ingredient_concept_id AND p.concept_class_id = 'Precise Ingredient'
	JOIN concept d ON d.concept_id = ds.drug_concept_id AND d.vocabulary_id = 'RxNorm Extension' AND d.invalid_reason IS NULL
	WHERE NOT EXISTS (SELECT 1 FROM rxe_dsu_map m WHERE m.precise_id = p.concept_id)
	GROUP BY p.concept_id, p.concept_name;

	-- the replaced rows of a drug must not collide (two Precise Ingredients of one base Ingredient, or the base Ingredient already there)
	INSERT INTO rxe_dsu_skipped
	SELECT 'DUPLICATE_INGREDIENT', NULL, 'drug ' || x.drug_concept_id, 1
	FROM (
		SELECT ds.drug_concept_id, COALESCE(m.ingredient_id, ds.ingredient_concept_id) AS ing
		FROM drug_strength ds
		JOIN rxe_dsu_drugs d ON d.drug_concept_id = ds.drug_concept_id
		LEFT JOIN rxe_dsu_map m ON m.precise_id = ds.ingredient_concept_id
		GROUP BY ds.drug_concept_id, COALESCE(m.ingredient_id, ds.ingredient_concept_id)
		HAVING COUNT(*) > 1
		) x;
	DELETE FROM rxe_dsu_drugs d
	WHERE EXISTS (SELECT 1 FROM rxe_dsu_skipped s WHERE s.reason = 'DUPLICATE_INGREDIENT' AND s.precise_name = 'drug ' || d.drug_concept_id);

	-- drugs already in the stage (RxEFillHierarchyGaps) are corrected in place; the others get the full set of rows
	DROP TABLE IF EXISTS rxe_dsu_new;
	CREATE TABLE rxe_dsu_new AS
	SELECT d.concept_code AS drug_code,
		d.vocabulary_id AS drug_vocabulary_id,
		COALESCE(m.ingredient_code, i.concept_code) AS ingredient_code,
		COALESCE(m.ingredient_vocabulary_id, i.vocabulary_id) AS ingredient_vocabulary_id,
		ds.amount_value,
		ds.amount_unit_concept_id,
		ds.numerator_value,
		ds.numerator_unit_concept_id,
		ds.denominator_value,
		ds.denominator_unit_concept_id,
		ds.valid_start_date,
		ds.valid_end_date,
		ds.invalid_reason
	FROM rxe_dsu_drugs x
	JOIN drug_strength ds ON ds.drug_concept_id = x.drug_concept_id
	JOIN concept d ON d.concept_id = ds.drug_concept_id
	JOIN concept i ON i.concept_id = ds.ingredient_concept_id
	LEFT JOIN rxe_dsu_map m ON m.precise_id = ds.ingredient_concept_id
	WHERE NOT EXISTS (
			SELECT 1
			FROM drug_strength_stage s
			WHERE s.drug_concept_code = d.concept_code
				AND s.vocabulary_id_1 = d.vocabulary_id
			);

	SELECT COUNT(*), COUNT(DISTINCT drug_code) INTO nRows, nDrugs FROM rxe_dsu_new;

	--3. Links of RxE concepts to a Precise Ingredient ('RxNorm has ing' and the reverse)
	DROP TABLE IF EXISTS rxe_dsu_rel;
	CREATE TABLE rxe_dsu_rel AS
	SELECT c.concept_code AS code1,
		c.vocabulary_id AS vocab1,
		m.precise_code,
		m.precise_vocabulary_id,
		m.ingredient_code,
		m.ingredient_vocabulary_id,
		r.relationship_id,
		r.valid_start_date,
		(r.invalid_reason IS NULL) AS was_valid,
		EXISTS (
			SELECT 1
			FROM concept_relationship b
			WHERE b.concept_id_1 = r.concept_id_1
				AND b.concept_id_2 = m.ingredient_id
				AND b.relationship_id = r.relationship_id
				AND b.invalid_reason IS NULL
			) AS base_link_exists
	FROM concept_relationship r
	JOIN concept c ON c.concept_id = r.concept_id_1
		AND c.vocabulary_id = 'RxNorm Extension'
		AND c.invalid_reason IS NULL
	JOIN rxe_dsu_map m ON m.precise_id = r.concept_id_2
	WHERE r.relationship_id = 'RxNorm has ing'
		AND (r.invalid_reason IS NULL
			-- link already deprecated by RxNorm when the Ingredient became Precise: restore the base Ingredient link for Comps/Forms that have no valid ingredient link left
			OR (c.concept_class_id IN ('Clinical Drug Comp', 'Branded Drug Comp', 'Clinical Drug Form', 'Branded Drug Form')
				AND NOT EXISTS (SELECT 1 FROM concept_relationship v WHERE v.concept_id_1 = r.concept_id_1 AND v.relationship_id = 'RxNorm has ing' AND v.invalid_reason IS NULL)));

	SELECT COUNT(*) INTO nRelD FROM rxe_dsu_rel WHERE was_valid;
	SELECT COUNT(*) INTO nRelA FROM rxe_dsu_rel WHERE NOT base_link_exists;

	SELECT COUNT(*) INTO nStageFixed
	FROM drug_strength_stage s
	JOIN concept i ON i.concept_code = s.ingredient_concept_code AND i.vocabulary_id = s.vocabulary_id_2
	JOIN rxe_dsu_map m ON m.precise_id = i.concept_id
	WHERE s.vocabulary_id_1 = 'RxNorm Extension';

	RAISE NOTICE 'drugs to rewrite: %, drug_strength_stage rows: %, stage rows corrected in place: %, links deprecated: %, base links added: %',
		nDrugs, nRows, nStageFixed, nRelD, nRelA;

	IF pDryRun THEN
		RETURN;
	END IF;

	--4. Write the stage
	UPDATE drug_strength_stage s
	SET ingredient_concept_code = m.ingredient_code,
		vocabulary_id_2 = m.ingredient_vocabulary_id
	FROM concept i
	JOIN rxe_dsu_map m ON m.precise_id = i.concept_id
	WHERE i.concept_code = s.ingredient_concept_code
		AND i.vocabulary_id = s.vocabulary_id_2
		AND s.vocabulary_id_1 = 'RxNorm Extension';

	INSERT INTO drug_strength_stage (drug_concept_code, vocabulary_id_1, ingredient_concept_code, vocabulary_id_2, amount_value, amount_unit_concept_id,
		numerator_value, numerator_unit_concept_id, denominator_value, denominator_unit_concept_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT drug_code, drug_vocabulary_id, ingredient_code, ingredient_vocabulary_id, amount_value, amount_unit_concept_id,
		numerator_value, numerator_unit_concept_id, denominator_value, denominator_unit_concept_id, valid_start_date, valid_end_date, invalid_reason
	FROM rxe_dsu_new;

	-- deprecated links to the Precise Ingredient (both directions)
	INSERT INTO concept_relationship_stage (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT code1, precise_code, vocab1, precise_vocabulary_id, relationship_id, valid_start_date, CURRENT_DATE, 'D'
	FROM rxe_dsu_rel
	WHERE was_valid
	UNION ALL
	SELECT x.precise_code, x.code1, x.precise_vocabulary_id, x.vocab1, rr.reverse_relationship_id, x.valid_start_date, CURRENT_DATE, 'D'
	FROM rxe_dsu_rel x
	JOIN relationship rr ON rr.relationship_id = x.relationship_id
	WHERE x.was_valid
	ON CONFLICT (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id)
		DO UPDATE SET valid_end_date = EXCLUDED.valid_end_date, invalid_reason = EXCLUDED.invalid_reason;

	-- links to the base Ingredient where missing (both directions)
	INSERT INTO concept_relationship_stage (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT code1, ingredient_code, vocab1, ingredient_vocabulary_id, relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxe_dsu_rel
	WHERE NOT base_link_exists
	UNION ALL
	SELECT x.ingredient_code, x.code1, x.ingredient_vocabulary_id, x.vocab1, rr.reverse_relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxe_dsu_rel x
	JOIN relationship rr ON rr.relationship_id = x.relationship_id
	WHERE NOT x.base_link_exists
	ON CONFLICT (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id) DO NOTHING;

	ANALYZE drug_strength_stage;
	ANALYZE concept_relationship_stage;
END;
$BODY$;
