CREATE OR REPLACE FUNCTION vocabulary_pack.RxEFillHierarchyGaps (
	pDryRun BOOLEAN DEFAULT TRUE,
	pAppend BOOLEAN DEFAULT FALSE
)
RETURNS void
	LANGUAGE plpgsql
AS
$BODY$

/*
[RxE orphans only; missing levels are first filled from the descendants (step 2c), then the usual logic]
Restores the drug hierarchy (Ingredient > Comp/Form > Drug > Quant/Box > Marketed Product) for "orphan" standard
RxNorm / RxNorm Extension drug concepts, i.e. concepts without a valid Ingredient among their ancestors in concept_ancestor.

Scenarios handled:
 1. A valid parent exists (matched by attribute signature or by name), only the link is missing   -> REPAIR_LINK_ONLY
 2. A valid Ingredient exists, but intermediate levels are missing                               -> CREATE_NODES
 3. No valid Ingredient exists                                                                   -> CREATE_INGREDIENT
 (the Ingredient is replaced via 'Concept replaced by' when a valid replacement exists; otherwise it is replicated in RxE)

No-duplicates guarantees for newly created RxNorm Extension concepts:
 - signature match: ingredients+strengths, dose form, quantity, brand name, box size, supplier (+ class) against all valid RxNorm/RxE concepts
 - name match: same concept_class_id and same compare_custom_english() name (after 'Inhalant' -> 'Inhalation', as in RxECleanUP; 'Injection' and 'Injectable Solution' are kept separate)
 - within the run: nodes needed by several orphans are created once
Attributes are never invented: every new concept takes its attributes from the orphan (drug_strength, dose form, brand name, supplier).
Orphans have often lost these attribute links while the name still carries them: they are restored from the name (exact match with an
existing Dose Form / Brand Name / Supplier concept, see step 2b), listed in rxe_gap2_attr_link and written for the orphan in the real run.
If a deprecated RxNorm/RxE concept with the same signature exists, its name is replicated; otherwise the name is derived from the
orphan's name by removing the dropped attribute (supplier / box / brand / quantity / dose form), keeping the RxNorm naming convention.

Vaccines are out of scope (no formalized ingredients): concepts named '...vaccine...' or descending from ATC J07 / CVX are skipped.
Herb / allergen extracts are out of scope too: concepts whose name contains the whole word extract(s), leaf, leaves, pollen(s), root(s), fruit(s), herb(s), preparation(s) or venom(s) are skipped.
Biologics are out of scope: names with immune globulin, immunoglobulin, gamma globulin, antitoxin, antivenom/antivenin, toxoid, antigen or virus are skipped.
A reviewed list of non-ingredients (mixtures, classes, herbs, biologics) is excluded by ingredient name (step 1).
Branded Drug Comp / Branded Drug Form orphans are handled like drug-level ones: the closure drops the brand (-> Clinical Drug Comp / Form, matched by signature or created),
then links to the Ingredient; a multi-ingredient Branded Drug Comp is split into single-ingredient Clinical Drug Comps.
Manual deprecations are not looked up here: inside RxECleanUP (pAppend) they are already in the stage (step 5) and therefore deprecated in the working copy rxegap_concept;
a standalone run sees the base tables only, so apply the manual changes and GenericUpdate before it.
Deprecated ingredients without a 'Concept replaced by' that were reviewed manually are mapped to their valid RxNorm Ingredient (step 3).

Orphans that cannot be fixed safely are listed in the plan with a MANUAL_* scenario and are NOT touched
(packs, name that cannot be derived, a missing link between two RxNorm concepts, ...).

Usage:
 1. concept_ancestor must be built (devv5.FastRecreateSchema(include_concept_ancestor=>true) or pConceptAncestor)
 2. dry run (default) - only fills the review tables rxe_gap2_plan and rxe_gap2_new_concept:
    DO $_$ BEGIN PERFORM vocabulary_pack.RxEFillHierarchyGaps(); END $_$;
    SELECT * FROM rxe_gap2_plan ORDER BY scenario, orphan_class, orphan_concept_id;
 3. real run - fills the stage tables (they are truncated first, like RxECleanUP):
    DO $_$ BEGIN PERFORM vocabulary_pack.RxEFillHierarchyGaps(pDryRun=>FALSE); END $_$;
 3b. inside RxECleanUP (after step 9, i.e. after all manual changes are applied to the stage):
    PERFORM vocabulary_pack.RxEFillHierarchyGaps(pDryRun=>FALSE, pAppend=>TRUE);
    pAppend: the stage tables are NOT truncated and SetLatestUpdate is NOT called; the new rows are added to the stage.
    The tool works on its own copies rxegap_concept / rxegap_cr (= base, plus concept_stage / concept_relationship_stage in append mode):
    concepts deprecated in the stage are not used as parents, links created in the stage count as existing,
    concepts created in the stage are known (no duplicates). concept_ancestor and drug_strength are read from the base, so
    "healthy / orphan" status starts from the last concept_ancestor build; concepts whose Ingredient path in it runs through links that are
    deprecated in the stage (manual deprecations of this very run) are recognized from the effective links and treated as orphans (step 0b).
 4. devv5.GenericUpdate(); then vocabulary_pack.pConceptAncestor(); then re-run RxNorm/vocab_specific_checks/orphan_drug_concepts.sql
 Review tables stay in the current schema until the next run. Step timings of every run are kept in rxe_gap2_run_log.

Lost links and lost levels (steps 0, 0b, 0c) - why they exist:
 GenericUpdate #1 runs BEFORE RxECleanUP, so a link deprecated manually is already deprecated in the base concept_relationship, while concept_ancestor
 (the last build) still shows the old path. A deprecated stage link therefore counts as "lost" if it is valid in the base OR concept_ancestor still has
 the parent above the child (rxegap_lost: child, parent).
 0b: a concept that reaches no Ingredient over the effective links any more is "broken" and is treated as an orphan.
 0c: an RxE concept that lost its only parent of a required class (rxegap_lostlvl; e.g. a Branded Drug whose Clinical Drug link was deprecated) is
     treated as an orphan too, even if another route (e.g. its Branded Drug Comp) still reaches an Ingredient: the orphan filter of step 1 skips the
     "has a valid parent that is in the hierarchy" exclusion for these concepts. A Marketed Product is fine with a valid parent of any drug class.
 Only the relationships the tool reads are copied into rxegap_cr (hierarchy, attribute, replacement links).
*/

DECLARE
	cDF_REL CONSTANT TEXT := (SELECT reverse_relationship_id FROM relationship WHERE relationship_id = 'RxNorm dose form of');
	cBN_REL CONSTANT TEXT := (SELECT reverse_relationship_id FROM relationship WHERE relationship_id = 'Brand name of');
	cMF_REL CONSTANT TEXT := COALESCE((SELECT reverse_relationship_id FROM relationship WHERE relationship_id = 'Supplier of'), 'Has supplier');
	cEND CONSTANT DATE := TO_DATE('20991231', 'yyyymmdd');
	iter INT := 0;
	n INT;
	iMaxOmop INT;
	runTs TIMESTAMPTZ := clock_timestamp();
BEGIN
	IF NOT EXISTS (SELECT 1 FROM concept_ancestor LIMIT 1) THEN
		RAISE EXCEPTION 'concept_ancestor is empty';
	END IF;
	-- run history: one row per step and run (survives the run, unlike the working tables), to see where the time goes
	CREATE TABLE IF NOT EXISTS rxe_gap2_run_log (run_ts TIMESTAMPTZ, step_ts TIMESTAMPTZ, step TEXT);

	/*****************************************
	* 0. Working copies of concept and concept_relationship (rxegap_concept, rxegap_cr)
	*    The whole tool reads only these two tables, never concept / concept_relationship directly.
	*    Standalone run: a copy of the base tables.
	*    pAppend (inside RxECleanUP): base + stage, i.e. the state after all manual changes were applied to the stage:
	*      - concepts changed in concept_stage (deprecations, replacements) are updated,
	*      - concepts created in concept_stage are added (negative temporary concept_id),
	*      - relationships of concept_relationship_stage are applied in both directions.
	*****************************************/
	RAISE NOTICE '% step 0 (working copies)', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 0 (working copies)');
	DROP TABLE IF EXISTS rxegap_concept;
	DROP TABLE IF EXISTS rxegap_cr;
	DROP TABLE IF EXISTS rxegap_lost;
	CREATE UNLOGGED TABLE rxegap_lost (child_id INT, parent_id INT);
	CREATE UNLOGGED TABLE rxegap_concept AS
	SELECT * FROM concept WHERE vocabulary_id IN ('RxNorm', 'RxNorm Extension', 'CVX', 'ATC');
	CREATE UNIQUE INDEX idx_rxegap_concept ON rxegap_concept (concept_id);
	CREATE INDEX idx_rxegap_concept_code ON rxegap_concept (vocabulary_id, concept_code);
	-- only the relationships the tool reads (hierarchy, attributes, replacements): 'Maps to' / 'Mapped from' / indications / SPL etc.
	-- are about 40% of the rows and are never used here
	CREATE UNLOGGED TABLE rxegap_cr AS
	WITH relset AS (
		SELECT relationship_id FROM relationship WHERE defines_ancestry = 1
		UNION
		SELECT reverse_relationship_id FROM relationship WHERE defines_ancestry = 1
		UNION
		SELECT UNNEST(ARRAY[cDF_REL, cBN_REL, cMF_REL, 'Concept replaced by', 'Marketed form of', 'Quantified form of', 'RxNorm inverse is a', 'RxNorm is a',
			'Consists of', 'Constitutes', 'Has tradename', 'Tradename of', 'Has marketed form', 'Has quantified form', 'Available as box', 'Box of',
			'RxNorm ing of', 'RxNorm has ing', 'RxNorm dose form of', 'RxNorm has dose form', 'Brand name of', 'Has brand name', 'Supplier of', 'Has supplier'])
		)
	SELECT r.*
	FROM concept_relationship r
	JOIN rxegap_concept c ON c.concept_id = r.concept_id_1
	WHERE r.relationship_id IN (SELECT relationship_id FROM relset);

	IF pAppend THEN
		-- concepts changed in the stage
		UPDATE rxegap_concept c
		SET concept_name = COALESCE(cs.concept_name, c.concept_name),
			domain_id = COALESCE(cs.domain_id, c.domain_id),
			concept_class_id = COALESCE(cs.concept_class_id, c.concept_class_id),
			standard_concept = cs.standard_concept,
			valid_start_date = COALESCE(cs.valid_start_date, c.valid_start_date),
			valid_end_date = COALESCE(cs.valid_end_date, c.valid_end_date),
			invalid_reason = cs.invalid_reason
		FROM concept_stage cs
		WHERE cs.concept_code = c.concept_code AND cs.vocabulary_id = c.vocabulary_id;

		-- concepts created in the stage
		INSERT INTO rxegap_concept (concept_id, concept_name, domain_id, vocabulary_id, concept_class_id, standard_concept, concept_code, valid_start_date, valid_end_date, invalid_reason)
		SELECT -ROW_NUMBER() OVER (ORDER BY cs.vocabulary_id, cs.concept_code), cs.concept_name, cs.domain_id, cs.vocabulary_id, cs.concept_class_id,
			cs.standard_concept, cs.concept_code, cs.valid_start_date, cs.valid_end_date, cs.invalid_reason
		FROM concept_stage cs
		WHERE cs.vocabulary_id IN ('RxNorm', 'RxNorm Extension', 'CVX', 'ATC')
			AND NOT EXISTS (SELECT 1 FROM rxegap_concept c WHERE c.vocabulary_id = cs.vocabulary_id AND c.concept_code = cs.concept_code);

		-- stage relationships in both directions (the forward row wins over the generated reverse one)
		CREATE TEMP TABLE rxegap_stg AS
		SELECT DISTINCT ON (id1, id2, rel) id1, id2, rel, valid_start_date, valid_end_date, invalid_reason
		FROM (
			SELECT a.concept_id AS id1, b.concept_id AS id2, crs.relationship_id AS rel, crs.valid_start_date, crs.valid_end_date, crs.invalid_reason, 1 AS ord
			FROM concept_relationship_stage crs
			JOIN rxegap_concept a ON a.vocabulary_id = crs.vocabulary_id_1 AND a.concept_code = crs.concept_code_1
			JOIN rxegap_concept b ON b.vocabulary_id = crs.vocabulary_id_2 AND b.concept_code = crs.concept_code_2
			UNION ALL
			SELECT b.concept_id, a.concept_id, rr.reverse_relationship_id, crs.valid_start_date, crs.valid_end_date, crs.invalid_reason, 2
			FROM concept_relationship_stage crs
			JOIN rxegap_concept a ON a.vocabulary_id = crs.vocabulary_id_1 AND a.concept_code = crs.concept_code_1
			JOIN rxegap_concept b ON b.vocabulary_id = crs.vocabulary_id_2 AND b.concept_code = crs.concept_code_2
			JOIN relationship rr ON rr.relationship_id = crs.relationship_id
			) s
		ORDER BY id1, id2, rel, ord;
		CREATE UNIQUE INDEX idx_rxegap_cr ON rxegap_cr (concept_id_1, concept_id_2, relationship_id);
		UPDATE rxegap_cr r
		SET valid_start_date = s.valid_start_date, valid_end_date = s.valid_end_date, invalid_reason = s.invalid_reason
		FROM rxegap_stg s
		WHERE r.concept_id_1 = s.id1 AND r.concept_id_2 = s.id2 AND r.relationship_id = s.rel;
		INSERT INTO rxegap_cr (concept_id_1, concept_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
		SELECT s.id1, s.id2, s.rel, s.valid_start_date, s.valid_end_date, s.invalid_reason
		FROM rxegap_stg s
		WHERE NOT EXISTS (SELECT 1 FROM rxegap_cr r WHERE r.concept_id_1 = s.id1 AND r.concept_id_2 = s.id2 AND r.relationship_id = s.rel);
		-- ancestry-defining links that are valid in the base and deprecated in the stage (manual deprecations, deprecated concepts)
		INSERT INTO rxegap_lost
		SELECT DISTINCT s.id2, s.id1
		FROM rxegap_stg s
		JOIN relationship rl ON rl.relationship_id = s.rel AND rl.defines_ancestry = 1
		LEFT JOIN concept_relationship r ON r.concept_id_1 = s.id1 AND r.concept_id_2 = s.id2 AND r.relationship_id = s.rel AND r.invalid_reason IS NULL
		WHERE s.invalid_reason IS NOT NULL
			AND (
				r.concept_id_1 IS NOT NULL
				-- already deprecated in the base (GenericUpdate #1 runs before this function), but the last concept_ancestor build still reflects the link
				OR EXISTS (SELECT 1 FROM concept_ancestor ca WHERE ca.ancestor_concept_id = s.id1 AND ca.descendant_concept_id = s.id2)
				);
		DROP TABLE rxegap_stg;
	END IF;
	CREATE INDEX IF NOT EXISTS idx_rxegap_cr1 ON rxegap_cr (concept_id_1, relationship_id);
	CREATE INDEX IF NOT EXISTS idx_rxegap_cr2 ON rxegap_cr (concept_id_2, relationship_id);
	ANALYZE rxegap_concept;
	ANALYZE rxegap_cr;

	/*****************************************
	* 0b. "Broken" concepts: concept_ancestor still shows a valid Ingredient above them, but only through links that are deprecated
	*     in the stage (e.g. a same-class 'Consists of' link deprecated manually in this very run). concept_ancestor is the base of the
	*     last build and cannot see that; the effective links (rxegap_cr) can. Such concepts are treated as having no Ingredient ancestor.
	*****************************************/
	DROP TABLE IF EXISTS rxegap_broken;
	CREATE UNLOGGED TABLE rxegap_broken (concept_id INT PRIMARY KEY);
	DROP TABLE IF EXISTS rxegap_lostlvl;
	CREATE UNLOGGED TABLE rxegap_lostlvl (child_id INT PRIMARY KEY);
	IF EXISTS (SELECT 1 FROM rxegap_lost) THEN
		-- affected: the child of every lost link and all its descendants (according to the base concept_ancestor)
		CREATE TEMP TABLE rxegap_aff AS
		SELECT DISTINCT ca.descendant_concept_id AS id
		FROM rxegap_lost l
		JOIN concept_ancestor ca ON ca.ancestor_concept_id = l.child_id
		JOIN rxegap_concept c ON c.concept_id = ca.descendant_concept_id
			AND c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
			AND c.invalid_reason IS NULL;
		CREATE UNIQUE INDEX idx_rxegap_aff ON rxegap_aff (id);
		-- walk up over the effective ancestry-defining links; broken = no valid Ingredient is reached
		INSERT INTO rxegap_broken
		WITH RECURSIVE up (start_id, id) AS (
			SELECT a.id, a.id FROM rxegap_aff a
			UNION
			SELECT up.start_id, r.concept_id_1
			FROM up
			JOIN rxegap_cr r ON r.concept_id_2 = up.id
				AND r.invalid_reason IS NULL
				AND r.relationship_id IN (SELECT relationship_id FROM relationship WHERE defines_ancestry = 1)
			JOIN rxegap_concept p ON p.concept_id = r.concept_id_1
				AND p.invalid_reason IS NULL
				AND p.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
			)
		SELECT a.id
		FROM rxegap_aff a
		WHERE NOT EXISTS (
				SELECT 1
				FROM up
				JOIN rxegap_concept i ON i.concept_id = up.id
					AND i.concept_class_id = 'Ingredient'
					AND i.invalid_reason IS NULL
				WHERE up.start_id = a.id
				);
		DROP TABLE rxegap_aff;

		-- RxE concepts that lost their only parent of a required class (e.g. a Branded Drug or Marketed Product whose Clinical Drug link is deprecated
		-- in the stage, while another route still reaches an Ingredient): treated as orphans too, so that the missing level is restored
		DROP TABLE IF EXISTS rxegap_lc;
		DROP TABLE IF EXISTS rxegap_lc_ok;
		CREATE TEMP TABLE rxegap_lc AS
		SELECT DISTINCT l.child_id, c.concept_class_id AS child_class, p.concept_class_id AS parent_class
		FROM rxegap_lost l
		JOIN rxegap_concept c ON c.concept_id = l.child_id AND c.invalid_reason IS NULL AND c.vocabulary_id = 'RxNorm Extension'
		JOIN rxegap_concept p ON p.concept_id = l.parent_id
		WHERE (c.concept_class_id, p.concept_class_id) IN (
				('Clinical Drug', 'Clinical Drug Form'), ('Branded Drug Form', 'Clinical Drug Form'), ('Branded Drug Comp', 'Clinical Drug Comp'),
				('Branded Drug', 'Clinical Drug'), ('Quant Clinical Drug', 'Clinical Drug'), ('Quant Branded Drug', 'Branded Drug'),
				('Clinical Drug Box', 'Clinical Drug'), ('Branded Drug Box', 'Branded Drug'), ('Quant Clinical Box', 'Quant Clinical Drug'),
				('Quant Branded Box', 'Quant Branded Drug'), ('Marketed Product', 'Clinical Drug'), ('Marketed Product', 'Branded Drug'),
				('Marketed Product', 'Clinical Drug Box'), ('Marketed Product', 'Branded Drug Box'), ('Marketed Product', 'Quant Clinical Drug'),
				('Marketed Product', 'Quant Branded Drug'), ('Marketed Product', 'Quant Clinical Box'), ('Marketed Product', 'Quant Branded Box')
				);
		ANALYZE rxegap_lc;
		RAISE NOTICE '% step 0c: lost links of required parent classes: %', clock_timestamp(), (SELECT COUNT(*) FROM rxegap_lc);
		INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 0c: lost links of required classes');
		-- valid parents of the required classes, found per concept (small set of concepts)
		CREATE TEMP TABLE rxegap_lc_ok AS
		SELECT DISTINCT x.child_id, x.parent_class
		FROM rxegap_lc x
		JOIN rxegap_cr r ON r.concept_id_2 = x.child_id AND r.invalid_reason IS NULL
		JOIN rxegap_concept q ON q.concept_id = r.concept_id_1
			AND (q.concept_class_id = x.parent_class
				-- a Marketed Product may hang under any drug level: a valid parent of another drug class is as good as the lost one
				OR (x.child_class = 'Marketed Product' AND q.concept_class_id IN ('Clinical Drug', 'Branded Drug', 'Clinical Drug Box', 'Branded Drug Box',
					'Quant Clinical Drug', 'Quant Branded Drug', 'Quant Clinical Box', 'Quant Branded Box')))
			AND q.invalid_reason IS NULL
			AND q.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		JOIN relationship rl ON rl.relationship_id = r.relationship_id AND rl.defines_ancestry = 1;
		INSERT INTO rxegap_lostlvl
		SELECT DISTINCT x.child_id
		FROM rxegap_lc x
		WHERE NOT EXISTS (SELECT 1 FROM rxegap_lc_ok k WHERE k.child_id = x.child_id AND k.parent_class = x.parent_class)
		ON CONFLICT DO NOTHING;
		INSERT INTO rxegap_broken SELECT child_id FROM rxegap_lostlvl ON CONFLICT DO NOTHING;
		DROP TABLE rxegap_lc_ok;
		DROP TABLE rxegap_lc;
	END IF;
	RAISE NOTICE 'concepts that lost their Ingredient path through links deprecated in the stage: %', (SELECT COUNT(*) FROM rxegap_broken);

	/*****************************************
	* 1. Orphans (standard drug concepts without a valid Ingredient ancestor)
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 1', FALSE);
	RAISE NOTICE '% step 1', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 1');
	-- ingredients that are not true ingredients / biologics / herbs / mixtures (reviewed list, by ingredient name); used for drug-level orphans (by drug_strength) and for Branded Drug Forms (by their children)
	DROP TABLE IF EXISTS rxegap_excl_ing;
	CREATE UNLOGGED TABLE rxegap_excl_ing AS
	SELECT UNNEST(ARRAY[
		'almagate', 'botulism antitoxin triv a,b&e', 'calcium chloride, dihydration', 'calcium phosphate dibasic',
		'cerebral phospholipids', 'fibrinogen concentrate (human)', 'horse antihuman thymocyte gamma globulin',
		'hyaluronan', 'influenza b virus antigen, hong kong 330-2001', 'interferon type ii',
		'lymphocyte immune globulin, rabbit', 'magnesium thiosulfate', 'methylrosanilinium chloride',
		'milk thistle fruit', 'pancrelipase', 'pancrelipase protease', 'penicillin', 'phospholipids', 'proteins',
		'siberian ginseng root', 'silver preparation', 'sodium thiosulfate', 'thymocyte immunoglobulin',
		'turpentine oil', 'yellow-fever virus', 'rabbit anti-human t-lymphocyte globulin'
		]) AS nm;
	DROP TABLE IF EXISTS rxegap_orphan;
	CREATE UNLOGGED TABLE rxegap_orphan AS
	SELECT c.concept_id, c.concept_code, c.concept_name, c.concept_class_id, c.vocabulary_id
	FROM rxegap_concept c
	WHERE c.vocabulary_id = 'RxNorm Extension'
		AND c.domain_id = 'Drug'
		AND c.standard_concept = 'S'
		AND c.invalid_reason IS NULL
		AND c.concept_class_id IN (
			'Clinical Drug', 'Branded Drug', 'Quant Clinical Drug', 'Quant Branded Drug',
			'Clinical Drug Box', 'Branded Drug Box', 'Quant Clinical Box', 'Quant Branded Box',
			'Marketed Product', 'Clinical Pack', 'Branded Pack', 'Clinical Pack Box', 'Branded Pack Box',
			-- Branded Drug Comp / Form orphans: their link to the Clinical Drug Comp / Form (or Ingredient) usually points to a deprecated concept
			'Branded Drug Comp', 'Branded Drug Form'
			)
		-- vaccines are excluded: they have no formalized ingredients (by name, or by ancestry in ATC J07 / CVX)
		AND c.concept_name !~* '\mvacc(ines?)?\M'
		-- herbal / allergenic extracts and herbs are excluded as well (by name)
		AND c.concept_name !~* '\m(extracts?|leaf|leaves|pollens?|roots?|fruits?|herbs?|preparations?|venoms?)\M'
		-- biologics (immune globulins, antitoxins, antivenoms, toxoids, antigens, viruses) are excluded (by name)
		AND c.concept_name !~* '\m(immune globulins?|immunoglobulins?|gamma globulins?|antitoxins?|antiven[io]ms?|toxoids?|antigens?|virus)\M'
		-- ingredients that are not true ingredients / biologics / herbs / mixtures (reviewed list, by ingredient name)
		AND NOT EXISTS (
			SELECT 1
			FROM drug_strength xs
			JOIN rxegap_concept xi ON xi.concept_id = xs.ingredient_concept_id
			WHERE xs.drug_concept_id = c.concept_id
				AND LOWER(xi.concept_name) IN (SELECT nm FROM rxegap_excl_ing)
			)
		AND NOT EXISTS (
			SELECT 1
			FROM concept_ancestor va
			JOIN rxegap_concept vc ON vc.concept_id = va.ancestor_concept_id
				AND (vc.vocabulary_id = 'CVX' OR (vc.vocabulary_id = 'ATC' AND vc.concept_code LIKE 'J07%'))
			WHERE va.descendant_concept_id = c.concept_id
			)
		AND (
			-- the Ingredient path in concept_ancestor is gone in the effective links (see step 0b)
			c.concept_id IN (SELECT b.concept_id FROM rxegap_broken b)
			OR NOT EXISTS (
				SELECT 1
				FROM concept_ancestor ca
				JOIN rxegap_concept ing ON ing.concept_id = ca.ancestor_concept_id
					AND ing.concept_class_id = 'Ingredient'
					AND ing.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
					AND ing.invalid_reason IS NULL
				WHERE ca.descendant_concept_id = c.concept_id
				)
			)
		-- a concept that concept_ancestor does not know yet (loaded after the last concept_ancestor build, e.g. by the RxNorm
		-- load_stage + GenericUpdate that precede RxECleanUP) cannot be judged here; it is checked in the next run
		AND (c.concept_id < 0 OR EXISTS (SELECT 1 FROM concept_ancestor x WHERE x.descendant_concept_id = c.concept_id))
		-- a valid link to a valid parent that is already in the hierarchy puts the concept in the hierarchy as well:
		-- the parent sits below a valid Ingredient (e.g. a manual link from concept_relationship_manual that concept_ancestor
		-- does not reflect yet) or the parent is new for concept_ancestor (see above): not an orphan
		AND (c.concept_id IN (SELECT l.child_id FROM rxegap_lostlvl l) OR NOT EXISTS (
			SELECT 1
			FROM rxegap_cr r
			JOIN rxegap_concept p ON p.concept_id = r.concept_id_2
				AND p.invalid_reason IS NULL
			WHERE r.concept_id_1 = c.concept_id
				AND r.relationship_id IN ('RxNorm is a', 'Consists of')
				AND r.invalid_reason IS NULL
				AND (
					(EXISTS (
						SELECT 1
						FROM concept_ancestor pa
						JOIN rxegap_concept pi ON pi.concept_id = pa.ancestor_concept_id
							AND pi.concept_class_id = 'Ingredient'
							AND pi.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
							AND pi.invalid_reason IS NULL
						WHERE pa.descendant_concept_id = p.concept_id
						)
						AND NOT EXISTS (SELECT 1 FROM rxegap_broken b WHERE b.concept_id = p.concept_id))
					OR (p.concept_id > 0 AND NOT EXISTS (SELECT 1 FROM concept_ancestor x WHERE x.descendant_concept_id = p.concept_id))
					)
			));
	CREATE UNIQUE INDEX idx_rxegap_orphan ON rxegap_orphan (concept_id);
	RAISE NOTICE 'orphans (excluded: vaccines, biologics, herbs/extracts/preparations/venoms, reviewed ingredient list): %', (SELECT COUNT(*) FROM rxegap_orphan);

	/*****************************************
	* 2. Class pairs and relationships (same as rl in BuildRxE / rxnorm_allowed_rel in pConceptAncestor)
	*    parent class, relationship_id (parent -> child), child class
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 2', FALSE);
	RAISE NOTICE '% step 2', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 2');
	DROP TABLE IF EXISTS rxegap_rl;
	CREATE UNLOGGED TABLE rxegap_rl AS
	SELECT * FROM (
		VALUES
		('Ingredient', 'RxNorm ing of', 'Clinical Drug Comp'),
		('Ingredient', 'RxNorm ing of', 'Clinical Drug Form'),
		('Clinical Drug Comp', 'Constitutes', 'Clinical Drug'),
		('Clinical Drug Comp', 'Has tradename', 'Branded Drug Comp'),
		('Clinical Drug Form', 'RxNorm inverse is a', 'Clinical Drug'),
		('Clinical Drug Form', 'Has tradename', 'Branded Drug Form'),
		('Branded Drug Comp', 'Constitutes', 'Branded Drug'),
		('Branded Drug Form', 'RxNorm inverse is a', 'Branded Drug'),
		('Clinical Drug', 'Has tradename', 'Branded Drug'),
		('Clinical Drug', 'Has quantified form', 'Quant Clinical Drug'),
		('Clinical Drug', 'Available as box', 'Clinical Drug Box'),
		('Branded Drug', 'Has quantified form', 'Quant Branded Drug'),
		('Branded Drug', 'Available as box', 'Branded Drug Box'),
		('Quant Clinical Drug', 'Has tradename', 'Quant Branded Drug'),
		('Quant Clinical Drug', 'Available as box', 'Quant Clinical Box'),
		('Quant Branded Drug', 'Available as box', 'Quant Branded Box'),
		('Clinical Drug Box', 'Has quantified form', 'Quant Clinical Box'),
		('Clinical Drug Box', 'Has tradename', 'Branded Drug Box'),
		('Branded Drug Box', 'Has quantified form', 'Quant Branded Box'),
		('Quant Clinical Box', 'Has tradename', 'Quant Branded Box'),
		('Clinical Drug', 'Has marketed form', 'Marketed Product'),
		('Branded Drug', 'Has marketed form', 'Marketed Product'),
		('Quant Clinical Drug', 'Has marketed form', 'Marketed Product'),
		('Quant Branded Drug', 'Has marketed form', 'Marketed Product'),
		('Clinical Drug Box', 'Has marketed form', 'Marketed Product'),
		('Branded Drug Box', 'Has marketed form', 'Marketed Product'),
		('Quant Clinical Box', 'Has marketed form', 'Marketed Product'),
		('Quant Branded Box', 'Has marketed form', 'Marketed Product')
	) AS t (parent_class, rel, child_class);

	/*****************************************
	* 2c. [variant 2] Missing hierarchy levels of the RxE orphans, filled from their descendants.
	*     For every RxE orphan the direct parent classes of the golden branch are checked (rxegap_req_parent); where the orphan has no valid
	*     link to a parent of that class, the descendants of the orphan are searched for an existing connection to a parent of the missing
	*     class (e.g. a Branded Drug nested under an orphan Branded Drug Form is linked to a Clinical Drug Form through its Clinical Drug).
	*     If exactly one healthy candidate is found, the orphan is linked to it (rxe_gap2_desc_link, status LINK; the link is also added to
	*     rxegap_cr so that the rest of the tool sees it); several candidates -> AMBIGUOUS, none -> NO_CANDIDATE: the usual logic (steps 5-7) applies.
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 2c', FALSE);
	RAISE NOTICE '% step 2c (variant 2: levels from descendants)', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 2c (variant 2: levels from descendants)');
	DROP TABLE IF EXISTS rxegap_req_parent;
	CREATE UNLOGGED TABLE rxegap_req_parent AS
	SELECT * FROM (
		VALUES
		('Clinical Drug', 'Clinical Drug Form'),
		('Branded Drug Form', 'Clinical Drug Form'),
		('Branded Drug Comp', 'Clinical Drug Comp'),
		('Branded Drug', 'Clinical Drug'),
		('Branded Drug', 'Branded Drug Form'),
		('Quant Clinical Drug', 'Clinical Drug'),
		('Quant Branded Drug', 'Branded Drug'),
		('Clinical Drug Box', 'Clinical Drug'),
		('Branded Drug Box', 'Branded Drug'),
		('Quant Clinical Box', 'Quant Clinical Drug'),
		('Quant Branded Box', 'Quant Branded Drug')
	) AS t (child_class, parent_class);

	-- valid hierarchy edges between valid RxNorm / RxE concepts (parent -> child), effective links
	DROP TABLE IF EXISTS rxegap_hedge;
	CREATE UNLOGGED TABLE rxegap_hedge AS
	SELECT r.concept_id_1 AS parent_id, r.concept_id_2 AS child_id, rl.parent_class, rl.child_class, rl.rel
	FROM rxegap_rl rl
	JOIN rxegap_cr r ON r.relationship_id = rl.rel AND r.invalid_reason IS NULL
	JOIN rxegap_concept p ON p.concept_id = r.concept_id_1 AND p.concept_class_id = rl.parent_class AND p.invalid_reason IS NULL AND p.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
	JOIN rxegap_concept c ON c.concept_id = r.concept_id_2 AND c.concept_class_id = rl.child_class AND c.invalid_reason IS NULL AND c.vocabulary_id IN ('RxNorm', 'RxNorm Extension');
	CREATE INDEX idx_rxegap_hedge_p ON rxegap_hedge (parent_id);
	CREATE INDEX idx_rxegap_hedge_c ON rxegap_hedge (child_id);

	-- missing levels
	DROP TABLE IF EXISTS rxegap_missing;
	CREATE UNLOGGED TABLE rxegap_missing AS
	SELECT o.concept_id AS orphan_id, o.concept_class_id AS orphan_class, rp.parent_class, rl.rel
	FROM rxegap_orphan o
	JOIN rxegap_req_parent rp ON rp.child_class = o.concept_class_id
	JOIN rxegap_rl rl ON rl.child_class = rp.child_class AND rl.parent_class = rp.parent_class
	WHERE NOT EXISTS (
			SELECT 1 FROM rxegap_hedge h
			WHERE h.child_id = o.concept_id AND h.parent_class = rp.parent_class
			);
	CREATE INDEX idx_rxegap_missing ON rxegap_missing (orphan_id);

	-- descendants of the orphans that have a missing level
	DROP TABLE IF EXISTS rxegap_desc;
	CREATE UNLOGGED TABLE rxegap_desc AS
	WITH RECURSIVE d (orphan_id, id) AS (
		SELECT m.orphan_id, h.child_id
		FROM (SELECT DISTINCT orphan_id FROM rxegap_missing) m
		JOIN rxegap_hedge h ON h.parent_id = m.orphan_id
		UNION
		SELECT d.orphan_id, h.child_id
		FROM d
		JOIN rxegap_hedge h ON h.parent_id = d.id
		)
	SELECT orphan_id, id AS desc_id FROM d;
	CREATE INDEX idx_rxegap_desc ON rxegap_desc (orphan_id);

	-- ancestors of the descendants (never through the orphan itself)
	DROP TABLE IF EXISTS rxegap_up;
	CREATE UNLOGGED TABLE rxegap_up AS
	WITH RECURSIVE u (orphan_id, desc_id, id) AS (
		SELECT d.orphan_id, d.desc_id, d.desc_id FROM rxegap_desc d
		UNION
		SELECT u.orphan_id, u.desc_id, h.parent_id
		FROM u
		JOIN rxegap_hedge h ON h.child_id = u.id
		WHERE h.parent_id <> u.orphan_id
		)
	SELECT u.orphan_id, u.desc_id, u.id FROM u WHERE u.id <> u.desc_id;
	CREATE INDEX idx_rxegap_up ON rxegap_up (orphan_id, id);

	DROP TABLE IF EXISTS rxe_gap2_desc_link;
	CREATE TABLE rxe_gap2_desc_link AS
	WITH cand AS (
		SELECT m.orphan_id, m.orphan_class, m.parent_class, m.rel, u.id AS candidate_id, COUNT(DISTINCT u.desc_id) AS supporting_descendants
		FROM rxegap_missing m
		JOIN rxegap_up u ON u.orphan_id = m.orphan_id
		JOIN rxegap_concept c ON c.concept_id = u.id
			AND c.concept_class_id = m.parent_class
			AND c.invalid_reason IS NULL
			AND c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		JOIN rxegap_orphan oo ON oo.concept_id = m.orphan_id
		WHERE NOT EXISTS (SELECT 1 FROM rxegap_orphan o2 WHERE o2.concept_id = c.concept_id)
			AND NOT EXISTS (SELECT 1 FROM rxegap_broken b WHERE b.concept_id = c.concept_id)
			-- a link between the two that is deprecated in the stage (e.g. manually) is not revived
			AND NOT EXISTS (
				SELECT 1
				FROM concept_relationship_stage s
				WHERE s.invalid_reason IS NOT NULL
					AND ((s.concept_code_1 = c.concept_code AND s.vocabulary_id_1 = c.vocabulary_id AND s.concept_code_2 = oo.concept_code AND s.vocabulary_id_2 = oo.vocabulary_id)
						OR (s.concept_code_1 = oo.concept_code AND s.vocabulary_id_1 = oo.vocabulary_id AND s.concept_code_2 = c.concept_code AND s.vocabulary_id_2 = c.vocabulary_id))
				)
			AND EXISTS (
				SELECT 1
				FROM concept_ancestor ca
				JOIN rxegap_concept i ON i.concept_id = ca.ancestor_concept_id
					AND i.concept_class_id = 'Ingredient'
					AND i.invalid_reason IS NULL
				WHERE ca.descendant_concept_id = c.concept_id
				)
		GROUP BY m.orphan_id, m.orphan_class, m.parent_class, m.rel, u.id
		),
	cnt AS (
		SELECT orphan_id, parent_class, COUNT(*) AS n FROM cand GROUP BY orphan_id, parent_class
		)
	SELECT m.orphan_id AS orphan_concept_id,
		o.concept_code AS orphan_concept_code,
		o.concept_name AS orphan_concept_name,
		m.orphan_class,
		m.parent_class AS missing_parent_class,
		m.rel AS relationship_id, -- parent -> orphan
		c.candidate_id,
		cc.concept_name AS candidate_name,
		cc.vocabulary_id AS candidate_vocabulary_id,
		c.supporting_descendants,
		(SELECT COUNT(*) FROM rxegap_desc d WHERE d.orphan_id = m.orphan_id) AS total_descendants,
		COALESCE(n.n, 0) AS candidates,
		CASE WHEN COALESCE(n.n, 0) = 1 THEN 'LINK' WHEN COALESCE(n.n, 0) > 1 THEN 'AMBIGUOUS' ELSE 'NO_CANDIDATE' END AS status
	FROM rxegap_missing m
	JOIN rxegap_orphan o ON o.concept_id = m.orphan_id
	LEFT JOIN cand c ON c.orphan_id = m.orphan_id AND c.parent_class = m.parent_class
	LEFT JOIN cnt n ON n.orphan_id = m.orphan_id AND n.parent_class = m.parent_class
	LEFT JOIN rxegap_concept cc ON cc.concept_id = c.candidate_id;

	-- the new links count as existing for the rest of the tool (both directions)
	-- (a link that exists but is deprecated is reactivated, as the stage row will do in GenericUpdate)
	DROP TABLE IF EXISTS rxegap_dlpair;
	CREATE UNLOGGED TABLE rxegap_dlpair AS
	SELECT l.candidate_id AS id1, l.orphan_concept_id AS id2, l.relationship_id AS rel
	FROM rxe_gap2_desc_link l
	WHERE l.status = 'LINK'
	UNION
	SELECT l.orphan_concept_id, l.candidate_id, rr.reverse_relationship_id
	FROM rxe_gap2_desc_link l
	JOIN relationship rr ON rr.relationship_id = l.relationship_id
	WHERE l.status = 'LINK';
	UPDATE rxegap_cr r
	SET valid_start_date = CURRENT_DATE, valid_end_date = cEND, invalid_reason = NULL
	FROM rxegap_dlpair x
	WHERE r.concept_id_1 = x.id1 AND r.concept_id_2 = x.id2 AND r.relationship_id = x.rel;
	INSERT INTO rxegap_cr (concept_id_1, concept_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT x.id1, x.id2, x.rel, CURRENT_DATE, cEND, NULL
	FROM rxegap_dlpair x
	WHERE NOT EXISTS (SELECT 1 FROM rxegap_cr r WHERE r.concept_id_1 = x.id1 AND r.concept_id_2 = x.id2 AND r.relationship_id = x.rel);
	DROP TABLE rxegap_dlpair;
	RAISE NOTICE 'missing levels: %, linked from descendants: %, ambiguous: %, no candidate: %',
		(SELECT COUNT(*) FROM rxegap_missing),
		(SELECT COUNT(*) FROM rxe_gap2_desc_link WHERE status = 'LINK'),
		(SELECT COUNT(*) FROM rxe_gap2_desc_link WHERE status = 'AMBIGUOUS'),
		(SELECT COUNT(*) FROM rxe_gap2_desc_link WHERE status = 'NO_CANDIDATE');

	/*****************************************
	* 2b. Orphans have often lost their attribute links (dose form, brand name, supplier) while the name still carries them.
	*     Restore them from the name: dose form = longest Dose Form name that ends the name (before [brand] / Box of N / by supplier),
	*     brand name = text in [...], supplier = text after ' by '. Only exact (case-insensitive) matches with an existing
	*     Dose Form / Brand Name / Supplier concept are accepted; valid concepts are preferred, an invalid one is resolved in step 3.
	*     'Inhalant' = 'Inhalation' for dose forms. Nothing is invented: no match -> no link.
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 2b', FALSE);
	RAISE NOTICE '% step 2b', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 2b');
	DROP TABLE IF EXISTS rxegap_attrdict;
	CREATE UNLOGGED TABLE rxegap_attrdict AS
	SELECT c.concept_id,
		c.concept_class_id,
		c.vocabulary_id,
		c.invalid_reason,
		LOWER(REGEXP_REPLACE(c.concept_name, '\mInhalant\M', 'Inhalation', 'gi')) AS nm,
		-- supplier name as it is written in RxE concept names (same shortening as BuildRxE)
		LOWER(TRIM(REGEXP_REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(c.concept_name,
			' Ltd', ''), ' Plc', ''), ' UK', ''), ' (UK)', ''), ' Pharmaceuticals', ''), ' Pharma', ''), ' GmbH', ''), 'Laboratories', ''), '\s+', ' ', 'g'))) AS nm2
	FROM rxegap_concept c
	WHERE c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND c.concept_class_id IN ('Dose Form', 'Brand Name', 'Supplier');
	CREATE INDEX idx_rxegap_attrdict ON rxegap_attrdict (concept_class_id, nm);

	DROP TABLE IF EXISTS rxegap_infer;
	CREATE UNLOGGED TABLE rxegap_infer AS
	WITH o AS (
		SELECT o.concept_id,
			o.concept_class_id,
			LOWER(REGEXP_REPLACE(
				REGEXP_REPLACE(REGEXP_REPLACE(REGEXP_REPLACE(o.concept_name, ' by [^\]]*$', ''), ' Box of [0-9]+$', ''), ' \[[^\]]+\]$', ''),
				'\mInhalant\M', 'Inhalation', 'gi')) AS base,
			LOWER(SUBSTRING(o.concept_name FROM ' by ([^\]]+)$')) AS sup,
			LOWER(SUBSTRING(o.concept_name FROM '\[([^\]]+)\]')) AS brand
		FROM rxegap_orphan o
		WHERE o.concept_class_id NOT LIKE '%Pack%'
		)
	SELECT DISTINCT ON (x.orphan_id, x.kind) x.orphan_id, x.kind, x.rel, x.attr_id, NULL::INT AS resolved_id
	FROM (
		SELECT y.*, COUNT(*) OVER (PARTITION BY y.orphan_id, y.kind, (y.invalid_reason IS NULL)) AS cnt -- ambiguity is counted among valid / among invalid candidates separately
		FROM (
		-- dose form (not for Comps)
		SELECT o.concept_id AS orphan_id, 'DF' AS kind, cDF_REL AS rel, d.concept_id AS attr_id, LENGTH(d.nm) AS len, d.invalid_reason, d.vocabulary_id, TRUE AS exact
		FROM o
		JOIN rxegap_attrdict d ON d.concept_class_id = 'Dose Form'
			AND RIGHT(o.base, LENGTH(d.nm) + 1) = ' ' || d.nm
		WHERE o.concept_class_id NOT IN ('Clinical Drug Comp', 'Branded Drug Comp')
		UNION ALL
		-- brand name (Branded classes)
		SELECT o.concept_id, 'BN', cBN_REL, d.concept_id, 0, d.invalid_reason, d.vocabulary_id, TRUE
		FROM o
		JOIN rxegap_attrdict d ON d.concept_class_id = 'Brand Name'
			AND d.nm = o.brand
		WHERE o.concept_class_id LIKE '%Branded%' OR o.concept_class_id = 'Marketed Product'
		UNION ALL
		-- supplier (Marketed Product)
		-- (exact name, or the shortened name; a shortened match is accepted only when it is unambiguous)
		-- (reviewed choice for an ambiguous shortened name: the supplier used by more drugs wins)
		SELECT o.concept_id, 'MF', cMF_REL, d.concept_id, 0, d.invalid_reason, d.vocabulary_id, (d.nm = o.sup OR pick.id IS NOT NULL)
		FROM o
		LEFT JOIN (VALUES ('altan', 40755723)) pick (nm, id) ON pick.nm = o.sup -- Altan Pharma Ltd (RxE, 38 drugs) over Altan Pharma (RxE, 29 drugs)
		JOIN rxegap_attrdict d ON d.concept_class_id = 'Supplier'
			AND (d.nm = o.sup OR d.nm2 = o.sup)
			AND (pick.id IS NULL OR d.concept_id = pick.id)
		WHERE o.concept_class_id = 'Marketed Product'
		) y
		) x
	WHERE (x.exact OR x.cnt = 1)
		AND NOT EXISTS ( -- only what the orphan does not have yet
			SELECT 1
			FROM rxegap_cr r
			JOIN rxegap_concept t ON t.concept_id = r.concept_id_2
				AND t.concept_class_id = CASE x.kind WHEN 'DF' THEN 'Dose Form' WHEN 'BN' THEN 'Brand Name' ELSE 'Supplier' END
			WHERE r.concept_id_1 = x.orphan_id
				AND r.relationship_id = x.rel
				AND r.invalid_reason IS NULL
			)
	ORDER BY x.orphan_id, x.kind, x.exact DESC, x.len DESC, (x.invalid_reason IS NULL) DESC, (x.vocabulary_id = 'RxNorm') DESC, x.attr_id;
	RAISE NOTICE 'attribute links inferred from names: %', (SELECT COUNT(*) FROM rxegap_infer);

	/*****************************************
	* 3. Attribute resolution: invalid ingredient / dose form / brand name / supplier -> valid replacement
	*    (follow 'Concept replaced by'); if there is none, the attribute is replicated in RxE.
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 3', FALSE);
	RAISE NOTICE '% step 3', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 3');
	DROP TABLE IF EXISTS rxegap_ds_raw;
	CREATE UNLOGGED TABLE rxegap_ds_raw AS
	SELECT ds.*
	FROM drug_strength ds
	JOIN rxegap_concept d ON d.concept_id = ds.drug_concept_id
		AND d.vocabulary_id IN ('RxNorm', 'RxNorm Extension');
	-- (rows of deprecated concepts are kept on purpose: they are the source for replicas)
	CREATE INDEX idx_rxegap_ds_raw ON rxegap_ds_raw (drug_concept_id);

	DROP TABLE IF EXISTS rxegap_attr_ids;
	CREATE UNLOGGED TABLE rxegap_attr_ids AS
	SELECT DISTINCT ingredient_concept_id AS attr_id FROM rxegap_ds_raw
	UNION
	SELECT attr_id FROM rxegap_infer
	UNION
	SELECT DISTINCT r.concept_id_2
	FROM rxegap_cr r
	JOIN rxegap_concept d ON d.concept_id = r.concept_id_1
		AND d.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND d.concept_class_id IN (
			'Clinical Drug Form', 'Branded Drug Form', 'Clinical Drug', 'Branded Drug', 'Quant Clinical Drug', 'Quant Branded Drug',
			'Clinical Drug Box', 'Branded Drug Box', 'Quant Clinical Box', 'Quant Branded Box', 'Marketed Product',
			'Branded Drug Comp'
			)
	WHERE r.invalid_reason IS NULL
		AND r.relationship_id IN (cDF_REL, cBN_REL, cMF_REL);

	DROP TABLE IF EXISTS rxegap_res;
	CREATE UNLOGGED TABLE rxegap_res AS
	WITH RECURSIVE chain AS (
		SELECT a.attr_id AS id, a.attr_id AS cur, 0 AS depth
		FROM rxegap_attr_ids a
		UNION ALL
		SELECT ch.id, r.concept_id_2, ch.depth + 1
		FROM chain ch
		JOIN rxegap_concept c ON c.concept_id = ch.cur AND c.invalid_reason IS NOT NULL
		JOIN rxegap_cr r ON r.concept_id_1 = ch.cur
			AND r.relationship_id = 'Concept replaced by'
			AND r.invalid_reason IS NULL
		WHERE ch.depth < 10
		)
	SELECT DISTINCT ON (ch.id) ch.id AS attr_id,
		ch.cur AS resolved_id
	FROM chain ch
	JOIN rxegap_concept o ON o.concept_id = ch.id
	JOIN rxegap_concept t ON t.concept_id = ch.cur
		AND t.invalid_reason IS NULL
		AND t.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND t.concept_class_id = o.concept_class_id
	ORDER BY ch.id, ch.depth;
	CREATE UNIQUE INDEX idx_rxegap_res ON rxegap_res (attr_id);

	-- reviewed manual replacements of deprecated ingredients / suppliers that have no 'Concept replaced by' (source name -> valid RxNorm Ingredient / Supplier)
	DELETE FROM rxegap_res
	WHERE attr_id IN (SELECT c.concept_id FROM rxegap_concept c JOIN (VALUES ('efanesoctocog alfa'), ('insulin, pork'), ('landiolol hydrochloride'),
			('l-arginine'), ('l-alanine'), ('l-cysteine'), ('dl-methionine'), ('l-glutamine'), ('glycopyrrolate'), ('doxorubicin liposome'), ('amphotericin b liposomal'), ('lacticaseibacillus rhamnosus gg'), ('colistimethate'), ('special order')) v (nm) ON LOWER(c.concept_name) = v.nm
		WHERE c.vocabulary_id IN ('RxNorm', 'RxNorm Extension') AND ((c.concept_class_id = 'Ingredient' AND c.invalid_reason IS NOT NULL) OR c.concept_class_id = 'Precise Ingredient' OR (c.concept_class_id = 'Supplier' AND c.invalid_reason IS NOT NULL)));
	INSERT INTO rxegap_res (attr_id, resolved_id)
	SELECT a.attr_id, v.target_id
	FROM rxegap_attr_ids a
	JOIN rxegap_concept c ON c.concept_id = a.attr_id
		AND c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND ((c.concept_class_id = 'Ingredient' AND c.invalid_reason IS NOT NULL) OR c.concept_class_id = 'Precise Ingredient' OR (c.concept_class_id = 'Supplier' AND c.invalid_reason IS NOT NULL)) -- a deprecated Ingredient or a Precise Ingredient (salt/form of the valid Ingredient)
	JOIN (VALUES
		('efanesoctocog alfa', 1301841), -- antihemophilic factor (recombinant), Fc-VWF-XTEN fusion protein
		('insulin, pork', 1586346), -- insulin, regular, pork
		('landiolol hydrochloride', 1466064), -- landiolol
		('l-arginine', 19006410), -- arginine
		('l-alanine', 19052489), -- alanine
		('l-cysteine', 19010955), -- cysteine
		('dl-methionine', 19004724), -- methionine
		('l-glutamine', 19060985), -- glutamine
		('glycopyrrolate', 45775571), -- glycopyrronium
		('doxorubicin liposome', 902725), -- Doxorubicin pegylated liposomal
		('amphotericin b liposomal', 1717240), -- amphotericin B
		('lacticaseibacillus rhamnosus gg', 19000811), -- Lacticaseibacillus rhamnosus
		('colistimethate', 901845), -- colistin
		('special order', 35742083) -- Drug Tariff Special Order (a deprecated supplier without replacement; do not replicate it)
		) v (nm, target_id) ON LOWER(c.concept_name) = v.nm
	JOIN rxegap_concept t ON t.concept_id = v.target_id
		AND t.invalid_reason IS NULL
		AND t.concept_class_id = CASE c.concept_class_id WHEN 'Supplier' THEN 'Supplier' ELSE 'Ingredient' END;

	-- attributes without valid replacement: candidate RxE replicas (deprecated RxNorm attributes are copied as they are)
	DROP TABLE IF EXISTS rxegap_new_attr;
	CREATE UNLOGGED TABLE rxegap_new_attr AS
	SELECT c.concept_id AS attr_id,
		c.concept_name,
		c.concept_class_id,
		dev_rxnorm.compare_custom_english(REGEXP_REPLACE(c.concept_name, '\mInhalant\M', 'Inhalation', 'gi')) AS norm,
		NULL::INT AS dup_of -- existing valid concept with the same name and class
	FROM rxegap_attr_ids a
	JOIN rxegap_concept c ON c.concept_id = a.attr_id
		AND c.concept_class_id IN ('Ingredient', 'Dose Form', 'Brand Name', 'Supplier')
	WHERE NOT EXISTS (SELECT 1 FROM rxegap_res r WHERE r.attr_id = a.attr_id);

	-- normalized names of all valid RxNorm/RxE concepts: computed ONCE (the function is slow), indexed, reused below
	DROP TABLE IF EXISTS rxegap_uname;
	CREATE UNLOGGED TABLE rxegap_uname AS
	SELECT c.concept_id,
		c.concept_class_id,
		c.vocabulary_id,
		dev_rxnorm.compare_custom_english(REGEXP_REPLACE(c.concept_name, '\mInhalant\M', 'Inhalation', 'gi')) AS norm
	FROM rxegap_concept c
	WHERE c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND c.invalid_reason IS NULL;
	CREATE INDEX idx_rxegap_uname ON rxegap_uname (concept_class_id, norm);
	ANALYZE rxegap_uname;

	-- duplicate guard for attributes: same class and name as an existing valid RxNorm/RxE concept
	UPDATE rxegap_new_attr na
	SET dup_of = u.concept_id
	FROM (
		SELECT concept_class_id, norm, MIN(concept_id) AS concept_id
		FROM rxegap_uname
		GROUP BY concept_class_id, norm
		) u
	WHERE u.concept_class_id = na.concept_class_id
		AND u.norm = na.norm;
	INSERT INTO rxegap_res
	SELECT attr_id, dup_of FROM rxegap_new_attr WHERE dup_of IS NOT NULL;
	DELETE FROM rxegap_new_attr WHERE dup_of IS NOT NULL;

	-- duplicates inside the batch: keep one replica per (class, name)
	DELETE FROM rxegap_new_attr na
	USING rxegap_new_attr k
	WHERE k.concept_class_id = na.concept_class_id
		AND k.norm = na.norm
		AND k.attr_id < na.attr_id;

	-- remaining attributes resolve to themselves (virtual: will become new RxE concepts); batch duplicates -> the kept one
	INSERT INTO rxegap_res
	SELECT a.attr_id,
		COALESCE(k.attr_id, a.attr_id)
	FROM rxegap_attr_ids a
	LEFT JOIN rxegap_concept c ON c.concept_id = a.attr_id
	LEFT JOIN rxegap_new_attr k ON k.concept_class_id = c.concept_class_id
		AND k.norm = dev_rxnorm.compare_custom_english(REGEXP_REPLACE(c.concept_name, '\mInhalant\M', 'Inhalation', 'gi'))
	WHERE NOT EXISTS (SELECT 1 FROM rxegap_res r WHERE r.attr_id = a.attr_id);

	-- a valid RxE Brand Name that has a same-named valid RxNorm Brand Name is the same brand (e.g. RxE and RxNorm 'Andembry'):
	-- resolve it to the RxNorm one, so that signatures of RxE concepts match RxNorm Comps/Drugs and those are reused instead of duplicated
	UPDATE rxegap_res rs
	SET resolved_id = pick.concept_id
	FROM rxegap_uname cur
	JOIN (
		SELECT norm, MIN(concept_id) AS concept_id
		FROM rxegap_uname
		WHERE concept_class_id = 'Brand Name'
			AND vocabulary_id = 'RxNorm'
		GROUP BY norm
		) pick ON pick.norm = cur.norm
	WHERE cur.concept_id = rs.resolved_id
		AND cur.concept_class_id = 'Brand Name'
		AND cur.vocabulary_id = 'RxNorm Extension'
		AND pick.concept_id <> rs.resolved_id;

	/*****************************************
	* 4. Attribute table for every RxNorm/RxE hierarchy concept (valid and invalid: invalid ones are replica sources)
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 4', FALSE);
	RAISE NOTICE '% step 4', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 4');
	DROP TABLE IF EXISTS rxegap_ds;
	CREATE UNLOGGED TABLE rxegap_ds AS
	SELECT s.drug_concept_id,
		s.ing_id,
		-- strength token, 3 significant digits (as BuildRxE rounds)
		CASE
			WHEN s.amount_value IS NOT NULL
				THEN 'a' || TRIM(TRAILING '.' FROM TO_CHAR(s.amt3, 'FM9999999999999999999990.999999999999999999999')) || ':' || COALESCE(s.amount_unit_concept_id, 0)
			WHEN s.numerator_value IS NOT NULL
				THEN 'n' || TRIM(TRAILING '.' FROM TO_CHAR(s.num3, 'FM9999999999999999999990.999999999999999999999')) || ':' || COALESCE(s.numerator_unit_concept_id, 0) || '/' || COALESCE(s.denominator_unit_concept_id, 0)
			ELSE ''
			END AS tok,
		CASE
			WHEN s.denominator_value IS NOT NULL
				THEN TRIM(TRAILING '.' FROM TO_CHAR(ROUND(s.denominator_value, GREATEST(0, 2 - FLOOR(LOG(s.denominator_value))::INT)), 'FM9999999999999999999990.999999999999999999999')) || ':' || COALESCE(s.denominator_unit_concept_id, 0)
			ELSE ''
			END AS qtok,
		COALESCE(s.box_size, 0) AS bs
	FROM (
		SELECT ds.drug_concept_id,
			COALESCE(r.resolved_id, ds.ingredient_concept_id) AS ing_id,
			ds.amount_value,
			ds.amount_unit_concept_id,
			ds.numerator_value,
			ds.numerator_unit_concept_id,
			ds.denominator_value,
			ds.denominator_unit_concept_id,
			ds.box_size,
			CASE WHEN ds.amount_value > 0
				THEN ROUND(ds.amount_value, GREATEST(0, 2 - FLOOR(LOG(ds.amount_value))::INT))
				ELSE ds.amount_value END AS amt3,
			CASE
				WHEN ds.numerator_value IS NULL THEN NULL
				WHEN ds.numerator_unit_concept_id IN (8554, 9325, 9324) -- %, D, X: not divided by the denominator
					THEN ROUND(ds.numerator_value, GREATEST(0, 2 - FLOOR(LOG(NULLIF(ds.numerator_value, 0)))::INT))
				WHEN ds.numerator_value / COALESCE(NULLIF(ds.denominator_value, 0), 1) > 0
					THEN ROUND(ds.numerator_value / COALESCE(NULLIF(ds.denominator_value, 0), 1),
						GREATEST(0, 2 - FLOOR(LOG(ds.numerator_value / COALESCE(NULLIF(ds.denominator_value, 0), 1)))::INT))
				ELSE 0
				END AS num3
		FROM rxegap_ds_raw ds
		LEFT JOIN rxegap_res r ON r.attr_id = ds.ingredient_concept_id
		) s;
	CREATE INDEX idx_rxegap_ds ON rxegap_ds (drug_concept_id);
	ANALYZE rxegap_ds; -- fresh table: without statistics the self-join below gets a bad plan
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 4: rxegap_ds built');

	-- Quant / Box / Marketed Product have a total amount per quantity (e.g. 10.1 MG per 1.5 ML), so their concentration is derived and rounded
	-- (10.1 / 1.5 = 6.73), while the Clinical / Branded Drug they are a form of carries the labelled strength (6.7 MG/ML).
	-- The closure would then build Comp / Drug nodes with 6.73, miss the existing 6.7 Comp / Drug and create a near duplicate.
	-- Where the valid parent Drug has the same ingredient and units and the strength differs by at most 2% (rounding), the parent's strength token is used.
	DROP TABLE IF EXISTS rxegap_ds_ovr;
	CREATE UNLOGGED TABLE rxegap_ds_ovr AS
	SELECT DISTINCT ON (x.drug_concept_id, x.ing_id) x.drug_concept_id, x.ing_id, p.tok,
		SUBSTRING(p.tok FROM '^n([0-9.]+):')::NUMERIC AS conc
	FROM rxegap_ds x
	JOIN rxegap_cr r ON r.concept_id_1 = x.drug_concept_id
		AND r.relationship_id IN ('Marketed form of', 'Quantified form of')
		AND r.invalid_reason IS NULL
	JOIN rxegap_concept pc ON pc.concept_id = r.concept_id_2
		AND pc.invalid_reason IS NULL
		AND pc.standard_concept = 'S'
		AND pc.concept_class_id IN ('Clinical Drug', 'Branded Drug', 'Clinical Drug Box', 'Branded Drug Box') -- a Quant Box links to the Box only
	JOIN rxegap_ds p ON p.drug_concept_id = pc.concept_id
		AND p.ing_id = x.ing_id
		AND p.qtok = ''
	WHERE x.qtok <> ''
		AND x.tok LIKE 'n%'
		AND p.tok LIKE 'n%'
		AND p.tok <> x.tok
		AND SUBSTRING(x.tok FROM ':.*$') = SUBSTRING(p.tok FROM ':.*$')
		AND ABS(SUBSTRING(x.tok FROM '^n([0-9.]+):')::NUMERIC - SUBSTRING(p.tok FROM '^n([0-9.]+):')::NUMERIC) <= 0.02 * SUBSTRING(p.tok FROM '^n([0-9.]+):')::NUMERIC
	ORDER BY x.drug_concept_id, x.ing_id, p.drug_concept_id;
	UPDATE rxegap_ds x
	SET tok = o.tok
	FROM rxegap_ds_ovr o
	WHERE o.drug_concept_id = x.drug_concept_id
		AND o.ing_id = x.ing_id;
	RAISE NOTICE '% strength tokens aligned with the parent Drug: %', clock_timestamp(), (SELECT COUNT(*) FROM rxegap_ds_ovr);
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 4: strength tokens aligned');

	-- orphan Branded Drug Forms without drug_strength rows: ingredients of their valid child Branded Drugs (only when all children agree)
	-- (built apart and analyzed, a join of the big concept_relationship with fresh tables inside rxegap_attr gets a bad plan)
	ANALYZE rxegap_orphan;
	ANALYZE rxegap_ds;
	DROP TABLE IF EXISTS rxegap_form_orphan;
	CREATE UNLOGGED TABLE rxegap_form_orphan AS
	SELECT o.concept_id
	FROM rxegap_orphan o
	WHERE o.concept_class_id = 'Branded Drug Form'
		AND NOT EXISTS (SELECT 1 FROM rxegap_ds s WHERE s.drug_concept_id = o.concept_id);
	CREATE UNIQUE INDEX idx_rxegap_form_orphan ON rxegap_form_orphan (concept_id);
	ANALYZE rxegap_form_orphan;
	DROP TABLE IF EXISTS rxegap_form_child;
	CREATE UNLOGGED TABLE rxegap_form_child AS
	SELECT DISTINCT fo.concept_id AS form_id, r.concept_id_2 AS child_id
	FROM rxegap_form_orphan fo
	JOIN rxegap_cr r ON r.concept_id_1 = fo.concept_id
		AND r.relationship_id = 'RxNorm inverse is a'
		AND r.invalid_reason IS NULL
	JOIN rxegap_concept dc ON dc.concept_id = r.concept_id_2
		AND dc.concept_class_id = 'Branded Drug'
		AND dc.invalid_reason IS NULL
		AND dc.standard_concept = 'S';
	CREATE INDEX idx_rxegap_form_child ON rxegap_form_child (child_id);
	ANALYZE rxegap_form_child;
	DROP TABLE IF EXISTS rxegap_form_ing;
	CREATE UNLOGGED TABLE rxegap_form_ing AS
	SELECT x.form_id,
		x.ing_ids,
		(SELECT ARRAY_AGG(i || '~' ORDER BY i) FROM UNNEST(x.ing_ids) i) AS comps
	FROM (
		SELECT fc.form_id,
			MIN(ch.ing_ids::TEXT)::INT[] AS ing_ids
		FROM rxegap_form_child fc
		JOIN (
			SELECT s.drug_concept_id, ARRAY_AGG(DISTINCT s.ing_id ORDER BY s.ing_id) AS ing_ids
			FROM rxegap_ds s
			WHERE s.drug_concept_id IN (SELECT child_id FROM rxegap_form_child)
			GROUP BY s.drug_concept_id
			) ch ON ch.drug_concept_id = fc.child_id
		GROUP BY fc.form_id
		HAVING COUNT(DISTINCT ch.ing_ids::TEXT) = 1
		) x;
	-- Branded Drug Forms have no drug_strength of their own: the reviewed ingredient exclusion applies to the ingredients derived from the children
	DELETE FROM rxegap_orphan o
	USING rxegap_form_ing fi
	WHERE fi.form_id = o.concept_id
		AND EXISTS (
			SELECT 1
			FROM UNNEST(fi.ing_ids) i
			JOIN rxegap_concept xi ON xi.concept_id = i
			WHERE LOWER(xi.concept_name) IN (SELECT nm FROM rxegap_excl_ing)
			);
	DELETE FROM rxegap_form_ing fi
	WHERE NOT EXISTS (SELECT 1 FROM rxegap_orphan o WHERE o.concept_id = fi.form_id);

	DROP TABLE IF EXISTS rxegap_attr;
	CREATE UNLOGGED TABLE rxegap_attr AS
	SELECT c.concept_id,
		c.concept_name,
		c.concept_class_id,
		c.vocabulary_id,
		c.standard_concept,
		c.invalid_reason,
		c.valid_end_date,
		d.ing_ids,
		d.comps,
		COALESCE(d.q, '') AS q,
		COALESCE(d.bs, 0) AS bs,
		COALESCE((SELECT COALESCE(rs.resolved_id, r.concept_id_2) FROM rxegap_cr r JOIN rxegap_concept t ON t.concept_id = r.concept_id_2 AND t.concept_class_id = 'Dose Form' LEFT JOIN rxegap_res rs ON rs.attr_id = r.concept_id_2 WHERE r.concept_id_1 = c.concept_id AND r.relationship_id = cDF_REL AND r.invalid_reason IS NULL ORDER BY r.concept_id_2 LIMIT 1), 0) AS df,
		COALESCE((SELECT COALESCE(rs.resolved_id, r.concept_id_2) FROM rxegap_cr r JOIN rxegap_concept t ON t.concept_id = r.concept_id_2 AND t.concept_class_id = 'Brand Name' LEFT JOIN rxegap_res rs ON rs.attr_id = r.concept_id_2 WHERE r.concept_id_1 = c.concept_id AND r.relationship_id = cBN_REL AND r.invalid_reason IS NULL ORDER BY r.concept_id_2 LIMIT 1), 0) AS bn,
		-- the supplier belongs to Marketed Products only: a supplier link on any other class (stale data) must not turn the node into a Marketed Product
		COALESCE((SELECT COALESCE(rs.resolved_id, r.concept_id_2) FROM rxegap_cr r JOIN rxegap_concept t ON t.concept_id = r.concept_id_2 AND t.concept_class_id = 'Supplier' LEFT JOIN rxegap_res rs ON rs.attr_id = r.concept_id_2 WHERE c.concept_class_id = 'Marketed Product' AND r.concept_id_1 = c.concept_id AND r.relationship_id = cMF_REL AND r.invalid_reason IS NULL ORDER BY r.concept_id_2 LIMIT 1), 0) AS mf
	FROM rxegap_concept c
	JOIN (
		SELECT drug_concept_id,
			ARRAY_AGG(DISTINCT ing_id ORDER BY ing_id) AS ing_ids,
			ARRAY_AGG(ing_id || '~' || tok ORDER BY ing_id, tok) AS comps,
			MAX(qtok) AS q,
			MAX(bs) AS bs
		FROM rxegap_ds
		GROUP BY drug_concept_id
		UNION ALL
			-- orphan Branded Drug Forms without drug_strength rows: ingredients of their valid child Branded Drugs (only when all children agree)
			SELECT fi.form_id, fi.ing_ids, fi.comps, '', 0
			FROM rxegap_form_ing fi
			) d ON d.drug_concept_id = c.concept_id
	WHERE c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND c.concept_class_id IN (
			'Ingredient', 'Clinical Drug Comp', 'Branded Drug Comp', 'Clinical Drug Form', 'Branded Drug Form',
			'Clinical Drug', 'Branded Drug', 'Quant Clinical Drug', 'Quant Branded Drug',
			'Clinical Drug Box', 'Branded Drug Box', 'Quant Clinical Box', 'Quant Branded Box', 'Marketed Product'
			);
	-- Comps and Forms keep the strength token, but Forms/Ingredients have none: tokens are already '' there
	CREATE UNIQUE INDEX idx_rxegap_attr ON rxegap_attr (concept_id);

	-- inferred attributes (2b): resolved like the others, then applied where the orphan has no link
	UPDATE rxegap_infer i
	SET resolved_id = COALESCE(rs.resolved_id, i.attr_id)
	FROM rxegap_res rs
	WHERE rs.attr_id = i.attr_id;

	UPDATE rxegap_attr a
	SET df = CASE WHEN a.df = 0 THEN COALESCE((SELECT i.resolved_id FROM rxegap_infer i WHERE i.orphan_id = a.concept_id AND i.kind = 'DF'), 0) ELSE a.df END,
		bn = CASE WHEN a.bn = 0 THEN COALESCE((SELECT i.resolved_id FROM rxegap_infer i WHERE i.orphan_id = a.concept_id AND i.kind = 'BN'), 0) ELSE a.bn END,
		mf = CASE WHEN a.mf = 0 THEN COALESCE((SELECT i.resolved_id FROM rxegap_infer i WHERE i.orphan_id = a.concept_id AND i.kind = 'MF'), 0) ELSE a.mf END
	WHERE a.concept_id IN (SELECT orphan_id FROM rxegap_infer);

	-- attribute names (existing or virtual)
	DROP TABLE IF EXISTS rxegap_attrname;
	CREATE UNLOGGED TABLE rxegap_attrname AS
	SELECT c.concept_id AS id, c.concept_name AS name
	FROM rxegap_concept c
	WHERE c.concept_id IN (SELECT resolved_id FROM rxegap_res);
	CREATE UNIQUE INDEX idx_rxegap_attrname ON rxegap_attrname (id);

	/*****************************************
	* 5. Hierarchy closure for every orphan: drop one attribute at a time (supplier, box, brand, quantity),
	*    split Drug into Comp / Form, take Ingredients from Comp / Form.
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 5', FALSE);
	RAISE NOTICE '% step 5', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 5');
	DROP TABLE IF EXISTS rxegap_node;
	CREATE UNLOGGED TABLE rxegap_node (
		key TEXT PRIMARY KEY,
		concept_class_id TEXT,
		ing_ids INT[],
		comps TEXT[],
		df INT,
		q TEXT,
		bn INT,
		bs INT,
		mf INT,
		name TEXT,
		depth INT,
		concept_id INT, -- matched existing valid concept
		src_concept_id INT, -- deprecated concept replicated
		norm TEXT,
		canon_key TEXT -- batch duplicate -> kept node
		);
	DROP TABLE IF EXISTS rxegap_edge;
	CREATE UNLOGGED TABLE rxegap_edge (
		child_key TEXT,
		parent_key TEXT,
		op TEXT
		);
	DROP TABLE IF EXISTS rxegap_cand;
	CREATE UNLOGGED TABLE rxegap_cand (
		child_key TEXT,
		child_class TEXT,
		op TEXT,
		concept_class_id TEXT,
		ing_ids INT[],
		comps TEXT[],
		df INT,
		q TEXT,
		bn INT,
		bs INT,
		mf INT,
		name TEXT
		);
	DROP TABLE IF EXISTS rxegap_seed;
	CREATE UNLOGGED TABLE rxegap_seed (
		orphan_id INT,
		key TEXT
		);

	-- seeds
	INSERT INTO rxegap_node (key, concept_class_id, ing_ids, comps, df, q, bn, bs, mf, name, depth, concept_id)
	SELECT DISTINCT ON (k.key) k.key, c.concept_class_id, c.ing_ids, c.comps, c.df, c.q, c.bn, c.bs, c.mf, c.concept_name, 0, o.concept_id
	FROM rxegap_orphan o
	JOIN rxegap_attr c ON c.concept_id = o.concept_id
	CROSS JOIN LATERAL (
		SELECT c.concept_class_id || '|' || ARRAY_TO_STRING(c.comps, ',') || '|' || c.df || '|' || c.q || '|' || c.bn || '|' || c.bs || '|' || c.mf AS key
		) k
	WHERE o.concept_class_id NOT LIKE '%Pack%'
	ORDER BY k.key, o.concept_id;

	INSERT INTO rxegap_seed
	SELECT o.concept_id,
		c.concept_class_id || '|' || ARRAY_TO_STRING(c.comps, ',') || '|' || c.df || '|' || c.q || '|' || c.bn || '|' || c.bs || '|' || c.mf
	FROM rxegap_orphan o
	JOIN rxegap_attr c ON c.concept_id = o.concept_id
	WHERE o.concept_class_id NOT LIKE '%Pack%';
	TRUNCATE rxegap_cand;

	LOOP
		PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 5 iter ' || iter, FALSE);
		TRUNCATE rxegap_cand;

		-- drop supplier / box / quantity / brand from drug-type nodes; brand from Comp and Form
		INSERT INTO rxegap_cand
		SELECT c.key, c.concept_class_id, 'MF', NULL, c.ing_ids, c.comps, c.df, c.q, c.bn, c.bs, 0,
			NULLIF(REGEXP_REPLACE(c.name, ' by .*$', ''), c.name)
		FROM rxegap_node c
		WHERE c.depth = iter AND c.mf <> 0
		UNION ALL
		SELECT c.key, c.concept_class_id, 'BS', NULL, c.ing_ids, c.comps, c.df, c.q, c.bn, 0, c.mf,
			NULLIF(REPLACE(c.name, ' Box of ' || c.bs, ''), c.name)
		FROM rxegap_node c
		WHERE c.depth = iter AND c.bs <> 0 AND c.concept_class_id <> 'Marketed Product' -- a Marketed Product only loses its supplier
		UNION ALL
		SELECT c.key, c.concept_class_id, 'Q', NULL, c.ing_ids, c.comps, c.df, '', c.bn, c.bs, c.mf,
			NULLIF(REGEXP_REPLACE(c.name, '^[0-9]*\.?[0-9]+ [^ ]+ ', ''), c.name)
		FROM rxegap_node c
		WHERE c.depth = iter AND c.q <> '' AND c.concept_class_id <> 'Marketed Product'
		UNION ALL
		SELECT c.key, c.concept_class_id, 'BN', NULL, c.ing_ids, c.comps, c.df, c.q, 0, c.bs, c.mf,
			NULLIF(REGEXP_REPLACE(c.name, ' \[[^\]]*\]', ''), c.name)
		FROM rxegap_node c
		JOIN rxegap_attrname bn ON bn.id = c.bn
		WHERE c.depth = iter AND c.bn <> 0 AND c.concept_class_id <> 'Marketed Product'
			AND NOT (c.concept_class_id = 'Branded Drug Comp' AND CARDINALITY(c.comps) > 1); -- multi-ingredient BDC is split below

		-- multi-ingredient Branded Drug Comp -> one single-ingredient Clinical Drug Comp per ingredient (as RxNorm: 'Tradename of')
		INSERT INTO rxegap_cand
		SELECT c.key, c.concept_class_id, 'BN', 'Clinical Drug Comp',
			ARRAY[SPLIT_PART(t.tok, '~', 1)::INT],
			ARRAY[t.tok],
			0, '', 0, 0, 0,
			(
				SELECT seg
				FROM REGEXP_SPLIT_TO_TABLE(REGEXP_REPLACE(c.name, ' \[[^\]]*\]', ''), ' / ') AS seg
				JOIN rxegap_attrname ing ON ing.id = SPLIT_PART(t.tok, '~', 1)::INT
				WHERE LOWER(seg) LIKE LOWER(ing.name) || ' %'
				LIMIT 1
			)
		FROM rxegap_node c
		CROSS JOIN LATERAL UNNEST(c.comps) AS t (tok)
		LEFT JOIN rxegap_attrname bn ON bn.id = NULLIF(c.bn, 0)
		WHERE c.depth = iter AND c.concept_class_id = 'Branded Drug Comp' AND CARDINALITY(c.comps) > 1;

		-- Drug -> Drug Form (ingredients + dose form [+ brand])
		INSERT INTO rxegap_cand
		SELECT c.key, c.concept_class_id, 'FORM',
			CASE c.concept_class_id WHEN 'Branded Drug' THEN 'Branded Drug Form' ELSE 'Clinical Drug Form' END,
			c.ing_ids,
			(SELECT ARRAY_AGG(i || '~' ORDER BY i) FROM UNNEST(c.ing_ids) i),
			c.df, '', c.bn, 0, 0,
			(SELECT STRING_AGG(n.name, ' / ' ORDER BY UPPER(n.name) COLLATE "C") FROM UNNEST(c.ing_ids) i JOIN rxegap_attrname n ON n.id = i)
				|| ' ' || dfn.name || COALESCE(' [' || bn.name || ']', '')
		FROM rxegap_node c
		JOIN rxegap_attrname dfn ON dfn.id = c.df
		LEFT JOIN rxegap_attrname bn ON bn.id = NULLIF(c.bn, 0)
		WHERE c.depth = iter AND c.concept_class_id IN ('Clinical Drug', 'Branded Drug') AND c.df <> 0;

		-- Drug -> Drug Comp (one per ingredient component, no dose form)
		INSERT INTO rxegap_cand
		SELECT c.key, c.concept_class_id, 'COMP',
			CASE c.concept_class_id WHEN 'Branded Drug' THEN 'Branded Drug Comp' ELSE 'Clinical Drug Comp' END,
			ARRAY[SPLIT_PART(t.tok, '~', 1)::INT],
			ARRAY[t.tok],
			0, '', c.bn, 0, 0,
			(
				SELECT seg || COALESCE(' [' || bn.name || ']', '')
				FROM REGEXP_SPLIT_TO_TABLE(
					CASE WHEN RIGHT(base.nm, LENGTH(' ' || dfn.name)) = ' ' || dfn.name
						THEN LEFT(base.nm, LENGTH(base.nm) - LENGTH(' ' || dfn.name)) END, ' / ') AS seg
				JOIN rxegap_attrname ing ON ing.id = SPLIT_PART(t.tok, '~', 1)::INT
				WHERE LOWER(seg) LIKE LOWER(ing.name) || ' %'
				LIMIT 1
			)
		FROM rxegap_node c
		CROSS JOIN LATERAL UNNEST(c.comps) AS t (tok)
		JOIN rxegap_attrname dfn ON dfn.id = c.df
		LEFT JOIN rxegap_attrname bn ON bn.id = NULLIF(c.bn, 0)
		CROSS JOIN LATERAL (SELECT REGEXP_REPLACE(REGEXP_REPLACE(c.name, ' \[[^\]]*\]', ''), '\mInhalant\M', 'Inhalation', 'g') AS nm) base -- brand stripped whatever its spelling; Inhalant = Inhalation
		WHERE c.depth = iter AND c.concept_class_id = 'Clinical Drug' AND c.df <> 0;

		-- Branded Drug -> Branded Drug Comp: ONE comp with all ingredients (multi-ingredient, e.g. 'abacavir 60 MG / dolutegravir 5 MG / lamivudine 30 MG [Triumeq]')
		INSERT INTO rxegap_cand
		SELECT c.key, c.concept_class_id, 'COMP', 'Branded Drug Comp',
			c.ing_ids, c.comps,
			0, '', c.bn, 0, 0,
			CASE WHEN RIGHT(base.nm, LENGTH(' ' || dfn.name)) = ' ' || dfn.name
				THEN LEFT(base.nm, LENGTH(base.nm) - LENGTH(' ' || dfn.name)) || COALESCE(' [' || bn.name || ']', '')
				END
		FROM rxegap_node c
		JOIN rxegap_attrname dfn ON dfn.id = c.df
		LEFT JOIN rxegap_attrname bn ON bn.id = NULLIF(c.bn, 0)
		CROSS JOIN LATERAL (SELECT REGEXP_REPLACE(REGEXP_REPLACE(c.name, ' \[[^\]]*\]', ''), '\mInhalant\M', 'Inhalation', 'g') AS nm) base -- brand stripped whatever its spelling; Inhalant = Inhalation
		WHERE c.depth = iter AND c.concept_class_id = 'Branded Drug' AND c.df <> 0;

		-- Comp / Form -> Ingredient
		INSERT INTO rxegap_cand
		SELECT c.key, c.concept_class_id, 'ING', 'Ingredient', ARRAY[i], ARRAY[i || '~'], 0, '', 0, 0, 0, n.name
		FROM rxegap_node c
		CROSS JOIN LATERAL UNNEST(c.ing_ids) AS i
		JOIN rxegap_attrname n ON n.id = i
		WHERE c.depth = iter AND c.concept_class_id IN ('Clinical Drug Comp', 'Clinical Drug Form');

		-- classes of the dropped-attribute candidates
		UPDATE rxegap_cand
		SET concept_class_id = CASE
				WHEN child_class = 'Branded Drug Comp' AND op = 'BN' THEN 'Clinical Drug Comp'
				WHEN child_class = 'Branded Drug Form' AND op = 'BN' THEN 'Clinical Drug Form'
				WHEN mf <> 0 THEN 'Marketed Product'
				WHEN bs <> 0 THEN CASE WHEN q <> '' THEN CASE WHEN bn <> 0 THEN 'Quant Branded Box' ELSE 'Quant Clinical Box' END
					ELSE CASE WHEN bn <> 0 THEN 'Branded Drug Box' ELSE 'Clinical Drug Box' END END
				ELSE CASE WHEN q <> '' THEN CASE WHEN bn <> 0 THEN 'Quant Branded Drug' ELSE 'Quant Clinical Drug' END
					ELSE CASE WHEN bn <> 0 THEN 'Branded Drug' ELSE 'Clinical Drug' END END
				END
		WHERE concept_class_id IS NULL;

		iter := iter + 1;

		-- new nodes (name may be NULL = could not be derived; it is resolved later: replica or manual)
		INSERT INTO rxegap_node (key, concept_class_id, ing_ids, comps, df, q, bn, bs, mf, name, depth)
		SELECT DISTINCT ON (k.key) k.key, c.concept_class_id, c.ing_ids, c.comps, c.df, c.q, c.bn, c.bs, c.mf, c.name, iter
		FROM rxegap_cand c
		CROSS JOIN LATERAL (
			SELECT c.concept_class_id || '|' || ARRAY_TO_STRING(c.comps, ',') || '|' || c.df || '|' || c.q || '|' || c.bn || '|' || c.bs || '|' || c.mf AS key
			) k
		ORDER BY k.key, (c.name IS NULL)
		ON CONFLICT (key) DO NOTHING;
		GET DIAGNOSTICS n = ROW_COUNT;

		INSERT INTO rxegap_edge
		SELECT DISTINCT c.child_key, c.concept_class_id || '|' || ARRAY_TO_STRING(c.comps, ',') || '|' || c.df || '|' || c.q || '|' || c.bn || '|' || c.bs || '|' || c.mf, c.op
		FROM rxegap_cand c;

		EXIT WHEN n = 0 OR iter > 12;
	END LOOP;

	/*****************************************
	* 6. Match nodes to existing valid concepts (exact name, then signature), to deprecated replica sources (signature), then by name
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 6', FALSE);
	RAISE NOTICE '% step 6', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 6');
	-- exact name first: a valid concept of the same class with the same (normalized) name as the node wins over a signature match.
	-- The signature ignores ingredients that are not in drug_strength (herbs / extracts etc.), so e.g. the Form 'Artemisia absinthium extract / Ascorbic Acid Oral Capsule'
	-- has the same signature as 'ascorbic acid Oral Capsule' and must not be taken for it
	UPDATE rxegap_node n
	SET concept_id = x.concept_id
	FROM (
		SELECT nn.key,
			(ARRAY_AGG(u.concept_id ORDER BY (u.vocabulary_id = 'RxNorm') DESC, u.concept_id))[1] AS concept_id
		FROM rxegap_node nn
		CROSS JOIN LATERAL (SELECT dev_rxnorm.compare_custom_english(REGEXP_REPLACE(nn.name, '\mInhalant\M', 'Inhalation', 'gi')) AS norm) nm
		JOIN rxegap_uname u ON u.concept_class_id = nn.concept_class_id
			AND u.norm = nm.norm
		WHERE nn.concept_id IS NULL
			AND nn.name IS NOT NULL
			AND nn.concept_class_id <> 'Ingredient'
		GROUP BY nn.key
		) x
	WHERE x.key = n.key
		AND n.concept_id IS NULL;

	UPDATE rxegap_node n
	SET concept_id = m.concept_id
	FROM (
		SELECT a.concept_class_id || '|' || ARRAY_TO_STRING(a.comps, ',') || '|' || a.df || '|' || a.q || '|' || a.bn || '|' || a.bs || '|' || a.mf AS key,
			-- RxNorm first, then lowest id
			(ARRAY_AGG(a.concept_id ORDER BY (a.vocabulary_id = 'RxNorm') DESC, a.concept_id))[1] AS concept_id
		FROM rxegap_attr a
		WHERE a.invalid_reason IS NULL
		GROUP BY 1
		) m
	WHERE m.key = n.key
		AND n.concept_id IS NULL;

	-- Clinical / Branded Drug Forms have no drug_strength rows, so the signature match above cannot see them and only the name could match.
	-- A Form whose ingredient was replaced (e.g. deprecated 'insulin, pork' -> 'insulin, regular, pork') has a different name than the node and would be duplicated.
	-- Match them by attributes: the same (resolved) ingredient set, dose form and brand name as the node.
	DROP TABLE IF EXISTS rxegap_formattr;
	CREATE UNLOGGED TABLE rxegap_formattr AS
	SELECT f.concept_id,
		f.concept_class_id,
		f.vocabulary_id,
		(SELECT ARRAY_AGG(DISTINCT COALESCE(rs.resolved_id, r.concept_id_2) ORDER BY COALESCE(rs.resolved_id, r.concept_id_2))
			FROM rxegap_cr r
			JOIN rxegap_concept t ON t.concept_id = r.concept_id_2 AND t.concept_class_id = 'Ingredient'
			LEFT JOIN rxegap_res rs ON rs.attr_id = r.concept_id_2
			WHERE r.concept_id_1 = f.concept_id AND r.relationship_id = 'RxNorm has ing' AND r.invalid_reason IS NULL) AS ing_ids,
		COALESCE((SELECT COALESCE(rs.resolved_id, r.concept_id_2) FROM rxegap_cr r JOIN rxegap_concept t ON t.concept_id = r.concept_id_2 AND t.concept_class_id = 'Dose Form' LEFT JOIN rxegap_res rs ON rs.attr_id = r.concept_id_2 WHERE r.concept_id_1 = f.concept_id AND r.relationship_id = cDF_REL AND r.invalid_reason IS NULL ORDER BY r.concept_id_2 LIMIT 1), 0) AS df,
		COALESCE((SELECT COALESCE(rs.resolved_id, r.concept_id_2) FROM rxegap_cr r JOIN rxegap_concept t ON t.concept_id = r.concept_id_2 AND t.concept_class_id = 'Brand Name' LEFT JOIN rxegap_res rs ON rs.attr_id = r.concept_id_2 WHERE r.concept_id_1 = f.concept_id AND r.relationship_id = cBN_REL AND r.invalid_reason IS NULL ORDER BY r.concept_id_2 LIMIT 1), 0) AS bn
	FROM rxegap_concept f
	WHERE f.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND f.concept_class_id IN ('Clinical Drug Form', 'Branded Drug Form')
		AND f.invalid_reason IS NULL;
	DELETE FROM rxegap_formattr WHERE ing_ids IS NULL;
	CREATE INDEX idx_rxegap_formattr ON rxegap_formattr (concept_class_id, df, bn);
	ANALYZE rxegap_formattr;

	UPDATE rxegap_node n
	SET concept_id = m.concept_id
	FROM (
		SELECT nn.key,
			(ARRAY_AGG(fa.concept_id ORDER BY (fa.vocabulary_id = 'RxNorm') DESC, fa.concept_id))[1] AS concept_id
		FROM rxegap_node nn
		JOIN rxegap_formattr fa ON fa.concept_class_id = nn.concept_class_id
			AND fa.df = nn.df
			AND fa.bn = nn.bn
			AND fa.ing_ids = nn.ing_ids
		WHERE nn.concept_id IS NULL
			AND nn.concept_class_id IN ('Clinical Drug Form', 'Branded Drug Form')
		GROUP BY nn.key
		) m
	WHERE m.key = n.key
		AND n.concept_id IS NULL;

	-- Ingredient nodes: the (resolved) ingredient id IS the concept when it is a valid Ingredient.
	-- (valid Ingredients have no drug_strength rows, so the signature match above cannot find them; without this the node
	--  would fall through to a deprecated lookalike and replicate its name, e.g. a misspelled one)
	UPDATE rxegap_node n
	SET concept_id = n.ing_ids[1]
	FROM rxegap_concept c
	WHERE n.concept_class_id = 'Ingredient'
		AND n.concept_id IS NULL
		AND c.concept_id = n.ing_ids[1]
		AND c.concept_class_id = 'Ingredient'
		AND c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
		AND c.invalid_reason IS NULL;

	UPDATE rxegap_node n
	SET src_concept_id = m.concept_id,
		name = m.concept_name
	FROM (
		SELECT a.concept_class_id || '|' || ARRAY_TO_STRING(a.comps, ',') || '|' || a.df || '|' || a.q || '|' || a.bn || '|' || a.bs || '|' || a.mf AS key,
			(ARRAY_AGG(a.concept_id ORDER BY (a.vocabulary_id = 'RxNorm') DESC, a.valid_end_date DESC, a.concept_id))[1] AS concept_id,
			(ARRAY_AGG(a.concept_name ORDER BY (a.vocabulary_id = 'RxNorm') DESC, a.valid_end_date DESC, a.concept_id))[1] AS concept_name
		FROM rxegap_attr a
		WHERE a.invalid_reason IS NOT NULL
		GROUP BY 1
		) m
	WHERE m.key = n.key
		AND n.concept_id IS NULL;

	-- naming convention check (derived or replicated names must match the class):
	--   Ingredient = ingredient; Comp = ingredient + dose [+ brand]; Form = ingredient + form [+ brand];
	--   Drug = ingredient + dose + form [+ brand]; Quant = volume + Drug; Box = Drug + 'Box of N'; Quant Box = Quant + 'Box of N'.
	--   Brand '[...]' only in Branded classes; 'Box of N' only in Box classes; leading volume only in Quant classes.
	-- A violating name is dropped (the orphan goes to MANUAL_NAME_NOT_DERIVED) and listed in rxe_gap2_name_issue.
	DROP TABLE IF EXISTS rxe_gap2_name_issue;
	CREATE TABLE rxe_gap2_name_issue AS
	SELECT n.key AS node_key, n.concept_class_id, n.name AS concept_name, n.src_concept_id, v.reason
	FROM rxegap_node n
	CROSS JOIN LATERAL (
		SELECT CASE
			WHEN n.concept_class_id NOT LIKE 'Branded%' AND n.concept_class_id NOT LIKE 'Quant Branded%' AND n.concept_class_id <> 'Marketed Product'
				AND n.name ~ '\[[^\]]*\]'
				THEN 'brand in a non-branded name'
			WHEN (n.concept_class_id LIKE 'Branded%' OR n.concept_class_id LIKE 'Quant Branded%')
				AND n.name !~ '\[[^\]]+\]'
				THEN 'brand missing in a branded name'
			WHEN n.concept_class_id IN ('Clinical Drug Box', 'Branded Drug Box', 'Quant Clinical Box', 'Quant Branded Box')
				AND n.name !~ ' Box of [0-9]+'
				THEN 'box quantity missing'
			WHEN n.concept_class_id IN ('Clinical Drug Comp', 'Branded Drug Comp', 'Clinical Drug Form', 'Branded Drug Form', 'Clinical Drug', 'Branded Drug', 'Quant Clinical Drug', 'Quant Branded Drug')
				AND n.name ~ ' Box of [0-9]+'
				THEN 'box quantity in a non-box name'
			WHEN n.concept_class_id LIKE 'Quant%' AND n.name !~ '^[0-9]*\.?[0-9]+ '
				THEN 'volume missing in a quant name'
			WHEN n.concept_class_id IN ('Clinical Drug Comp', 'Branded Drug Comp', 'Clinical Drug Form', 'Branded Drug Form', 'Clinical Drug', 'Branded Drug', 'Clinical Drug Box', 'Branded Drug Box')
				AND n.name ~ '^[0-9]*\.?[0-9]+ [A-Z]+ '
				THEN 'volume in a non-quant name'
			WHEN n.concept_class_id IN ('Clinical Drug Form', 'Branded Drug Form')
				AND n.name ~ '[0-9] (MG|MCG|ML|G|L|UNT|MEQ|MMOL|IU|%)( |/)'
				THEN 'strength in a form name'
			WHEN n.concept_class_id IN ('Clinical Drug Comp', 'Branded Drug Comp')
				AND n.name !~ '[0-9]'
				THEN 'strength missing in a component name'
			WHEN n.concept_class_id = 'Ingredient'
				AND n.name ~ '\[|Box of'
				THEN 'attributes in an ingredient name'
			WHEN n.name LIKE '%...%'
				THEN 'truncated name (contains ...): ingredients and strengths are incomplete'
			WHEN LENGTH(n.name) > 255
				THEN 'name longer than 255 characters (concept_name limit)'
			WHEN n.concept_class_id <> 'Marketed Product'
				AND n.name ~ ' by [^\]]*$'
				THEN 'supplier in a non-marketed name'
			END AS reason
		) v
	WHERE n.concept_id IS NULL
		AND n.name IS NOT NULL
		AND v.reason IS NOT NULL;

	UPDATE rxegap_node n
	SET name = NULL,
		src_concept_id = NULL
	FROM rxe_gap2_name_issue i
	WHERE i.node_key = n.key;

	-- duplicate guard by name (same rule as RxECleanUP)
	UPDATE rxegap_node
	SET norm = dev_rxnorm.compare_custom_english(REGEXP_REPLACE(name, '\mInhalant\M', 'Inhalation', 'gi'))
	WHERE concept_id IS NULL
		AND name IS NOT NULL;

	-- rxegap_uname (built in step 3) is reused here

	UPDATE rxegap_node n
	SET concept_id = (
			SELECT (ARRAY_AGG(u.concept_id ORDER BY (u.vocabulary_id = 'RxNorm') DESC, u.concept_id))[1]
			FROM rxegap_uname u
			WHERE u.concept_class_id = n.concept_class_id
				AND u.norm = n.norm
			)
	WHERE n.concept_id IS NULL
		AND n.norm IS NOT NULL;

	-- duplicates inside the batch: nodes with the same class and name collapse into one
	UPDATE rxegap_node n
	SET canon_key = k.key
	FROM (
		SELECT concept_class_id, norm, MIN(key) AS key
		FROM rxegap_node
		WHERE concept_id IS NULL AND norm IS NOT NULL
		GROUP BY concept_class_id, norm
		) k
	WHERE n.concept_id IS NULL
		AND k.concept_class_id = n.concept_class_id
		AND k.norm = n.norm
		AND k.key <> n.key;

	/*****************************************
	* 6b. [variant 2] The edges of the orphans that were linked from their descendants (step 2c) point to the chosen candidate
	*     instead of a parent derived from the name; the candidate is a healthy existing concept, the closure stops there
	*****************************************/
	INSERT INTO rxegap_node (key, concept_class_id, concept_id, name)
	SELECT DISTINCT 'EX|' || l.candidate_id, c.concept_class_id, c.concept_id, c.concept_name
	FROM rxe_gap2_desc_link l
	JOIN rxegap_concept c ON c.concept_id = l.candidate_id
	WHERE l.status = 'LINK'
	ON CONFLICT (key) DO NOTHING;

	UPDATE rxegap_edge e
	SET parent_key = 'EX|' || x.candidate_id
	FROM (
		SELECT DISTINCT s.key AS child_key, l.candidate_id, l.missing_parent_class
		FROM rxe_gap2_desc_link l
		JOIN rxegap_seed s ON s.orphan_id = l.orphan_concept_id
		WHERE l.status = 'LINK'
		) x
	JOIN rxegap_node pn ON pn.concept_class_id = x.missing_parent_class
	WHERE e.child_key = x.child_key
		AND e.parent_key = pn.key
		AND pn.key <> 'EX|' || x.candidate_id;

	-- [variant 2] orphans that already have a valid, healthy parent of the required class (e.g. a manual link): the edge points to it
	-- instead of a parent derived from the name, which would be created as a new concept or give a second parent of the same class
	INSERT INTO rxegap_node (key, concept_class_id, concept_id, name)
	SELECT DISTINCT 'EX|' || h.parent_id, p.concept_class_id, p.concept_id, p.concept_name
	FROM rxegap_orphan o
	JOIN rxegap_req_parent rp ON rp.child_class = o.concept_class_id
	JOIN rxegap_hedge h ON h.child_id = o.concept_id AND h.parent_class = rp.parent_class
	JOIN rxegap_concept p ON p.concept_id = h.parent_id
	WHERE NOT EXISTS (SELECT 1 FROM rxegap_orphan o2 WHERE o2.concept_id = p.concept_id)
		AND NOT EXISTS (SELECT 1 FROM rxegap_broken b WHERE b.concept_id = p.concept_id)
		AND EXISTS (
			SELECT 1
			FROM concept_ancestor ca
			JOIN rxegap_concept i ON i.concept_id = ca.ancestor_concept_id
				AND i.concept_class_id = 'Ingredient'
				AND i.invalid_reason IS NULL
			WHERE ca.descendant_concept_id = p.concept_id
			)
	ON CONFLICT (key) DO NOTHING;

	UPDATE rxegap_edge e
	SET parent_key = 'EX|' || x.parent_id
	FROM (
		SELECT s.key AS child_key, rp.parent_class, MIN(h.parent_id) AS parent_id
		FROM rxegap_orphan o
		JOIN rxegap_seed s ON s.orphan_id = o.concept_id
		JOIN rxegap_req_parent rp ON rp.child_class = o.concept_class_id
		JOIN rxegap_hedge h ON h.child_id = o.concept_id AND h.parent_class = rp.parent_class
		JOIN rxegap_node ex ON ex.key = 'EX|' || h.parent_id
		GROUP BY s.key, rp.parent_class
		) x
	JOIN rxegap_node pn ON pn.concept_class_id = x.parent_class
	WHERE e.child_key = x.child_key
		AND e.parent_key = pn.key
		AND pn.key <> 'EX|' || x.parent_id;

	/*****************************************
	* 7. Which orphans are repairable
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 7', FALSE);
	RAISE NOTICE '% step 7', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 7');
	-- nodes that are existing healthy concepts (not orphans, already below a valid Ingredient): the closure stops there,
	-- everything above them is already in place and must neither be created nor linked
	DROP TABLE IF EXISTS rxegap_healthy;
	CREATE UNLOGGED TABLE rxegap_healthy AS
	SELECT n.key
	FROM rxegap_node n
	WHERE n.concept_id IS NOT NULL
		AND NOT EXISTS (SELECT 1 FROM rxegap_orphan o WHERE o.concept_id = n.concept_id)
		AND NOT EXISTS (SELECT 1 FROM rxegap_broken b WHERE b.concept_id = n.concept_id)
		AND EXISTS (
			SELECT 1
			FROM concept_ancestor ca
			JOIN rxegap_concept i ON i.concept_id = ca.ancestor_concept_id
			WHERE ca.descendant_concept_id = n.concept_id
				AND i.concept_class_id = 'Ingredient'
				AND i.invalid_reason IS NULL);
	CREATE UNIQUE INDEX idx_rxegap_healthy ON rxegap_healthy (key);

	-- closure of every orphan over the edges
	DROP TABLE IF EXISTS rxegap_member;
	CREATE UNLOGGED TABLE rxegap_member AS
	WITH RECURSIVE cl AS (
		SELECT s.orphan_id, s.key FROM rxegap_seed s
		UNION
		SELECT cl.orphan_id, e.parent_key
		FROM cl
		JOIN rxegap_edge e ON e.child_key = cl.key
		WHERE NOT EXISTS (SELECT 1 FROM rxegap_healthy h WHERE h.key = cl.key)
		)
	SELECT DISTINCT orphan_id, key FROM cl;
	CREATE INDEX idx_rxegap_member ON rxegap_member (orphan_id, key);

	-- existing relationship pairs (valid) and RxNorm-RxNorm pairs that this tool is not allowed to create
	DROP TABLE IF EXISTS rxegap_edge_x;
	CREATE UNLOGGED TABLE rxegap_edge_x AS
	SELECT e.child_key,
		e.parent_key,
		cn.concept_id AS child_id,
		pn.concept_id AS parent_id,
		cn.concept_class_id AS child_class,
		pn.concept_class_id AS parent_class,
		rl.rel,
		CASE
			WHEN cn.concept_id IS NOT NULL AND pn.concept_id IS NOT NULL AND EXISTS (
					SELECT 1 FROM rxegap_cr r
					WHERE r.concept_id_1 = pn.concept_id AND r.concept_id_2 = cn.concept_id
						AND r.relationship_id = rl.rel AND r.invalid_reason IS NULL)
				THEN 'EXISTS'
			-- the child is an existing healthy concept (not an orphan, already below a valid Ingredient): nothing above it needs repair.
			-- Its own parents may legitimately differ from the derived ones (e.g. a salt-form Comp instead of the base-ingredient Comp)
			WHEN cn.concept_id IS NOT NULL
				AND NOT EXISTS (SELECT 1 FROM rxegap_orphan o WHERE o.concept_id = cn.concept_id)
				AND NOT EXISTS (SELECT 1 FROM rxegap_broken b WHERE b.concept_id = cn.concept_id)
				AND EXISTS (
					SELECT 1
					FROM concept_ancestor ca
					JOIN rxegap_concept i ON i.concept_id = ca.ancestor_concept_id
					WHERE ca.descendant_concept_id = cn.concept_id
						AND i.concept_class_id = 'Ingredient'
						AND i.invalid_reason IS NULL)
				THEN 'HEALTHY'
			WHEN cn.concept_id IS NOT NULL AND pn.concept_id IS NOT NULL
				AND (SELECT vocabulary_id FROM rxegap_concept WHERE concept_id = cn.concept_id) = 'RxNorm'
				AND (SELECT vocabulary_id FROM rxegap_concept WHERE concept_id = pn.concept_id) = 'RxNorm'
				THEN 'RXN_RXN'
			ELSE 'NEW'
			END AS status
	FROM (SELECT DISTINCT child_key, parent_key FROM rxegap_edge) e
	JOIN (SELECT key, concept_class_id, COALESCE((SELECT concept_id FROM rxegap_node k WHERE k.key = x.canon_key), x.concept_id) AS concept_id FROM rxegap_node x) cn ON cn.key = e.child_key
	JOIN (SELECT key, concept_class_id, COALESCE((SELECT concept_id FROM rxegap_node k WHERE k.key = x.canon_key), x.concept_id) AS concept_id FROM rxegap_node x) pn ON pn.key = e.parent_key
	JOIN rxegap_rl rl ON rl.parent_class = pn.concept_class_id
		AND rl.child_class = cn.concept_class_id;

	DROP TABLE IF EXISTS rxe_gap2_plan;
	CREATE TABLE rxe_gap2_plan AS
	WITH info AS (
		SELECT o.concept_id AS orphan_concept_id,
			o.concept_code AS orphan_concept_code,
			o.concept_name AS orphan_concept_name,
			o.concept_class_id AS orphan_class,
			o.vocabulary_id AS orphan_vocabulary_id,
			COUNT(*) FILTER (WHERE n.concept_id IS NULL AND n.canon_key IS NULL AND n.name IS NOT NULL) AS nodes_to_create,
			COUNT(*) FILTER (WHERE n.concept_id IS NULL AND n.name IS NULL) AS nodes_unresolved,
			COUNT(*) FILTER (WHERE n.concept_id IS NULL AND n.canon_key IS NULL AND n.concept_class_id = 'Ingredient') AS ingredient_to_create,
			COUNT(*) FILTER (WHERE n.concept_class_id = 'Ingredient' OR h.key IS NOT NULL) AS ingredient_nodes -- a healthy node already reaches an Ingredient
		FROM rxegap_orphan o
		LEFT JOIN rxegap_member m ON m.orphan_id = o.concept_id
		LEFT JOIN rxegap_node n ON n.key = m.key
		LEFT JOIN rxegap_healthy h ON h.key = n.key
		GROUP BY o.concept_id, o.concept_code, o.concept_name, o.concept_class_id, o.vocabulary_id
		),
	edges AS (
		SELECT m.orphan_id,
			COUNT(*) FILTER (WHERE x.status = 'NEW') AS links_to_create,
			COUNT(*) FILTER (WHERE x.status = 'RXN_RXN') AS links_rxn_rxn,
			COUNT(*) FILTER (WHERE x.status = 'EXISTS') AS links_existing
		FROM (SELECT DISTINCT orphan_id, key FROM rxegap_member) m
		JOIN rxegap_edge_x x ON x.child_key = m.key
		GROUP BY m.orphan_id
		)
	SELECT i.orphan_concept_id, i.orphan_concept_code, i.orphan_concept_name, i.orphan_class, i.orphan_vocabulary_id,
		CASE
			WHEN i.orphan_class LIKE '%Pack%' THEN 'MANUAL_PACK'
			WHEN NOT EXISTS (SELECT 1 FROM rxegap_seed s WHERE s.orphan_id = i.orphan_concept_id) THEN 'MANUAL_NO_DRUG_STRENGTH'
			WHEN i.nodes_unresolved > 0 THEN 'MANUAL_NAME_NOT_DERIVED'
			-- the chain never reaches an Ingredient (e.g. no dose form could be found): rebuilding concept_ancestor would not help
			WHEN i.ingredient_nodes = 0 THEN 'MANUAL_NO_INGREDIENT_PATH'
			WHEN COALESCE(e.links_rxn_rxn, 0) > 0 THEN 'MANUAL_RXN_RXN_LINK'
			WHEN i.ingredient_to_create > 0 THEN 'CREATE_INGREDIENT'
			WHEN i.nodes_to_create > 0 THEN 'CREATE_NODES'
			WHEN COALESCE(e.links_to_create, 0) > 0 THEN 'REPAIR_LINK_ONLY'
			ELSE 'ANCESTOR_REBUILD_ONLY'
		END AS scenario,
		i.nodes_to_create,
		COALESCE(e.links_to_create, 0) AS links_to_create,
		COALESCE(e.links_rxn_rxn, 0) AS links_rxn_rxn,
		(SELECT COUNT(*) FROM rxe_gap2_desc_link d WHERE d.orphan_concept_id = i.orphan_concept_id AND d.status = 'LINK') AS links_from_descendants
	FROM info i
	LEFT JOIN edges e ON e.orphan_id = i.orphan_concept_id;

	-- review table: attribute links restored on the orphans themselves (from the names, step 2b)
	DROP TABLE IF EXISTS rxe_gap2_attr_link;
	CREATE TABLE rxe_gap2_attr_link AS
	SELECT i.orphan_id AS orphan_concept_id,
		o.concept_name AS orphan_concept_name,
		p.scenario,
		i.kind,
		i.rel AS relationship_id,
		i.attr_id AS inferred_attr_id,
		ai.concept_name AS inferred_attr_name,
		ai.invalid_reason AS inferred_attr_invalid_reason,
		i.resolved_id,
		ar.concept_name AS resolved_attr_name
	FROM rxegap_infer i
	JOIN rxegap_concept o ON o.concept_id = i.orphan_id
	JOIN rxegap_concept ai ON ai.concept_id = i.attr_id
	JOIN rxegap_concept ar ON ar.concept_id = i.resolved_id
	JOIN rxe_gap2_plan p ON p.orphan_concept_id = i.orphan_id;

	-- needed nodes: closure of the repairable orphans
	DROP TABLE IF EXISTS rxegap_needed;
	CREATE UNLOGGED TABLE rxegap_needed AS
	SELECT DISTINCT m.key, MIN(m.orphan_id) AS rep_orphan_id
	FROM rxegap_member m
	JOIN rxe_gap2_plan p ON p.orphan_concept_id = m.orphan_id
		AND p.scenario IN ('CREATE_INGREDIENT', 'CREATE_NODES', 'REPAIR_LINK_ONLY')
	GROUP BY m.key;

	-- review table: concepts to be created
	DROP TABLE IF EXISTS rxe_gap2_new_concept;
	CREATE TABLE rxe_gap2_new_concept AS
	SELECT n.key AS node_key,
		n.concept_class_id,
		n.name AS concept_name,
		n.src_concept_id AS replicated_from_concept_id,
		nd.rep_orphan_id AS representative_orphan_id,
		'node'::TEXT AS kind,
		NULL::INT AS attr_id
	FROM rxegap_node n
	JOIN rxegap_needed nd ON nd.key = n.key
	WHERE n.concept_id IS NULL AND n.canon_key IS NULL AND n.name IS NOT NULL
	UNION ALL
	SELECT NULL, na.concept_class_id, na.concept_name, na.attr_id, NULL, 'attribute', na.attr_id
	FROM rxegap_new_attr na
	WHERE na.concept_class_id <> 'Ingredient' -- Ingredients are created as nodes
		AND EXISTS (
			SELECT 1 FROM rxegap_node n JOIN rxegap_needed nd ON nd.key = n.key
			WHERE na.attr_id = ANY (n.ing_ids) OR na.attr_id IN (n.df, n.bn, n.mf)
			);

	IF pDryRun THEN
		RAISE NOTICE 'Dry run: review rxe_gap2_plan and rxe_gap2_new_concept. Nothing was written to the stage tables.';
		RETURN;
	END IF;

	/*****************************************
	* 8. Write the stage tables (real run)
	*****************************************/
	PERFORM set_config('application_name', 'RxEFillHierarchyGaps step 8', FALSE);
	RAISE NOTICE '% step 8', clock_timestamp();
	INSERT INTO rxe_gap2_run_log VALUES (runTs, clock_timestamp(), 'step 8');
	IF NOT pAppend THEN
	PERFORM vocabulary_pack.SetLatestUpdate(
		pVocabularyName => 'RxNorm Extension',
		pVocabularyDate => CURRENT_DATE,
		pVocabularyVersion => 'RxNorm Extension ' || CURRENT_DATE,
		pVocabularyDevSchema => 'DEV_RXNORM'
		);

	TRUNCATE TABLE concept_stage;
	TRUNCATE TABLE concept_relationship_stage;
	TRUNCATE TABLE concept_synonym_stage;
	TRUNCATE TABLE pack_content_stage;
	TRUNCATE TABLE drug_strength_stage;
	END IF;

	SELECT COALESCE(MAX(REPLACE(concept_code, 'OMOP', '')::INT4), 0) INTO iMaxOmop
	FROM rxegap_concept
	WHERE concept_code ~ '^OMOP[0-9]+$';

	-- codes for new concepts: attributes first, then nodes (deepest levels first)
	DROP TABLE IF EXISTS rxegap_code;
	CREATE UNLOGGED TABLE rxegap_code AS
	SELECT ref, 'OMOP' || (iMaxOmop + ROW_NUMBER() OVER (ORDER BY ord, ref)) AS concept_code
	FROM (
		SELECT 'a' || na.attr_id AS ref, 0 AS ord FROM rxe_gap2_new_concept na WHERE na.kind = 'attribute'
		UNION ALL
		SELECT 'n' || nc.node_key, 1 FROM rxe_gap2_new_concept nc WHERE nc.kind = 'node'
		) s;
	CREATE UNIQUE INDEX idx_rxegap_code ON rxegap_code (ref);

	-- standard_concept follows the convention of RxNorm for each class (most frequent value among valid RxNorm concepts)
	DROP TABLE IF EXISTS rxegap_std;
	CREATE UNLOGGED TABLE rxegap_std AS
	SELECT concept_class_id,
		NULLIF(MODE() WITHIN GROUP (ORDER BY COALESCE(standard_concept, '-')), '-') AS standard_concept
	FROM rxegap_concept
	WHERE vocabulary_id = 'RxNorm'
		AND invalid_reason IS NULL
		AND domain_id = 'Drug'
	GROUP BY concept_class_id;

	-- classes that RxNorm does not have (e.g. Marketed Product): the convention of the valid RxNorm Extension concepts of the class
	INSERT INTO rxegap_std
	SELECT concept_class_id,
		NULLIF(MODE() WITHIN GROUP (ORDER BY COALESCE(standard_concept, '-')), '-')
	FROM rxegap_concept
	WHERE vocabulary_id = 'RxNorm Extension'
		AND invalid_reason IS NULL
		AND domain_id = 'Drug'
		AND concept_class_id NOT IN (SELECT concept_class_id FROM rxegap_std)
	GROUP BY concept_class_id;

	INSERT INTO concept_stage (concept_id, concept_name, domain_id, vocabulary_id, concept_class_id, standard_concept, concept_code, valid_start_date, valid_end_date, invalid_reason)
	SELECT NULL,
		nc.concept_name,
		'Drug',
		'RxNorm Extension',
		nc.concept_class_id,
		s.standard_concept,
		cd.concept_code,
		CURRENT_DATE,
		cEND,
		NULL
	FROM rxe_gap2_new_concept nc
	JOIN rxegap_code cd ON cd.ref = CASE nc.kind WHEN 'attribute' THEN 'a' || nc.attr_id ELSE 'n' || nc.node_key END
	LEFT JOIN rxegap_std s ON s.concept_class_id = nc.concept_class_id;

	-- reference table: node / attribute -> concept_code, vocabulary_id
	DROP TABLE IF EXISTS rxegap_ref;
	CREATE UNLOGGED TABLE rxegap_ref AS
	SELECT 'n' || n.key AS ref, c.concept_code, c.vocabulary_id, c.concept_class_id
	FROM rxegap_node n
	JOIN rxegap_concept c ON c.concept_id = n.concept_id
	UNION ALL
	SELECT 'n' || n.key, cs.concept_code, cs.vocabulary_id, cs.concept_class_id
	FROM rxegap_node n
	JOIN rxegap_code cd ON cd.ref = 'n' || COALESCE(n.canon_key, n.key)
	JOIN concept_stage cs ON cs.concept_code = cd.concept_code
	WHERE n.concept_id IS NULL
	UNION ALL
	SELECT 'i' || c.concept_id, c.concept_code, c.vocabulary_id, c.concept_class_id
	FROM rxegap_concept c
	WHERE c.concept_id IN (SELECT resolved_id FROM rxegap_res)
		AND c.concept_id NOT IN (SELECT attr_id FROM rxegap_new_attr) -- virtual attributes are replicated, not referenced
	UNION ALL
	SELECT 'i' || na.attr_id, cs.concept_code, cs.vocabulary_id, cs.concept_class_id
	FROM rxe_gap2_new_concept na
	JOIN rxegap_code cd ON cd.ref = 'a' || na.attr_id
	JOIN concept_stage cs ON cs.concept_code = cd.concept_code
	WHERE na.kind = 'attribute';

	-- newly created Ingredients are referenced by their (virtual) attribute id as well
	INSERT INTO rxegap_ref
	SELECT 'i' || n.ing_ids[1], r.concept_code, r.vocabulary_id, r.concept_class_id
	FROM rxegap_node n
	JOIN rxegap_ref r ON r.ref = 'n' || n.key
	WHERE n.concept_class_id = 'Ingredient'
		AND n.concept_id IS NULL
		AND n.ing_ids[1] IN (SELECT attr_id FROM rxegap_new_attr);
	CREATE INDEX idx_rxegap_ref ON rxegap_ref (ref);

	-- hierarchy relationships (both directions) for every needed edge that does not exist yet
	INSERT INTO concept_relationship_stage (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT DISTINCT a.concept_code, b.concept_code, a.vocabulary_id, b.vocabulary_id, x.rel, CURRENT_DATE, cEND, NULL
	FROM rxegap_edge_x x
	JOIN rxegap_needed n1 ON n1.key = x.child_key
	JOIN rxegap_needed n2 ON n2.key = x.parent_key
	JOIN rxegap_ref a ON a.ref = 'n' || x.parent_key
	JOIN rxegap_ref b ON b.ref = 'n' || x.child_key
	WHERE x.status = 'NEW'
		AND (a.vocabulary_id, b.vocabulary_id) <> ('RxNorm', 'RxNorm') -- never write RxNorm-RxNorm relationships
	UNION
	SELECT DISTINCT b.concept_code, a.concept_code, b.vocabulary_id, a.vocabulary_id, r.reverse_relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxegap_edge_x x
	JOIN rxegap_needed n1 ON n1.key = x.child_key
	JOIN rxegap_needed n2 ON n2.key = x.parent_key
	JOIN rxegap_ref a ON a.ref = 'n' || x.parent_key
	JOIN rxegap_ref b ON b.ref = 'n' || x.child_key
	JOIN relationship r ON r.relationship_id = x.rel
	WHERE x.status = 'NEW'
		AND (a.vocabulary_id, b.vocabulary_id) <> ('RxNorm', 'RxNorm')
	ON CONFLICT DO NOTHING;

	-- attribute links of the NEW concepts: dose form, brand name, supplier (+ reverse)
	INSERT INTO concept_relationship_stage (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT DISTINCT dr.concept_code, att.concept_code, dr.vocabulary_id, att.vocabulary_id, v.rel, CURRENT_DATE, cEND, NULL
	FROM rxe_gap2_new_concept nc
	JOIN rxegap_node n ON n.key = nc.node_key
	JOIN rxegap_ref dr ON dr.ref = 'n' || n.key
	CROSS JOIN LATERAL (
		VALUES (n.df, cDF_REL), (n.bn, cBN_REL), (n.mf, cMF_REL)
		) v (attr_id, rel)
	JOIN rxegap_ref att ON att.ref = 'i' || v.attr_id
	WHERE nc.kind = 'node'
		AND v.attr_id <> 0
	UNION ALL
	SELECT DISTINCT att.concept_code, dr.concept_code, att.vocabulary_id, dr.vocabulary_id, r.reverse_relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxe_gap2_new_concept nc
	JOIN rxegap_node n ON n.key = nc.node_key
	JOIN rxegap_ref dr ON dr.ref = 'n' || n.key
	CROSS JOIN LATERAL (
		VALUES (n.df, cDF_REL), (n.bn, cBN_REL), (n.mf, cMF_REL)
		) v (attr_id, rel)
	JOIN relationship r ON r.relationship_id = v.rel
	JOIN rxegap_ref att ON att.ref = 'i' || v.attr_id
	WHERE nc.kind = 'node'
		AND v.attr_id <> 0
	ON CONFLICT DO NOTHING;

	-- [variant 2] links from the descendants (step 2c): candidate <-> orphan, both directions, for the repairable orphans
	INSERT INTO concept_relationship_stage (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT DISTINCT a.concept_code, b.concept_code, a.vocabulary_id, b.vocabulary_id, l.relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxe_gap2_desc_link l
	JOIN rxe_gap2_plan p ON p.orphan_concept_id = l.orphan_concept_id AND p.scenario IN ('CREATE_INGREDIENT', 'CREATE_NODES', 'REPAIR_LINK_ONLY', 'ANCESTOR_REBUILD_ONLY')
	JOIN rxegap_concept a ON a.concept_id = l.candidate_id
	JOIN rxegap_concept b ON b.concept_id = l.orphan_concept_id
	WHERE l.status = 'LINK'
		AND (a.vocabulary_id, b.vocabulary_id) <> ('RxNorm', 'RxNorm')
	UNION
	SELECT DISTINCT b.concept_code, a.concept_code, b.vocabulary_id, a.vocabulary_id, rr.reverse_relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxe_gap2_desc_link l
	JOIN rxe_gap2_plan p ON p.orphan_concept_id = l.orphan_concept_id AND p.scenario IN ('CREATE_INGREDIENT', 'CREATE_NODES', 'REPAIR_LINK_ONLY', 'ANCESTOR_REBUILD_ONLY')
	JOIN rxegap_concept a ON a.concept_id = l.candidate_id
	JOIN rxegap_concept b ON b.concept_id = l.orphan_concept_id
	JOIN relationship rr ON rr.relationship_id = l.relationship_id
	WHERE l.status = 'LINK'
		AND (a.vocabulary_id, b.vocabulary_id) <> ('RxNorm', 'RxNorm')
	ON CONFLICT DO NOTHING;

	-- attribute links restored on the orphans (dose form, brand name, supplier; + reverse), never RxNorm-RxNorm
	INSERT INTO concept_relationship_stage (concept_code_1, concept_code_2, vocabulary_id_1, vocabulary_id_2, relationship_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT DISTINCT o.concept_code, att.concept_code, o.vocabulary_id, att.vocabulary_id, i.rel, CURRENT_DATE, cEND, NULL
	FROM rxegap_infer i
	JOIN rxe_gap2_plan p ON p.orphan_concept_id = i.orphan_id
		AND p.scenario IN ('CREATE_INGREDIENT', 'CREATE_NODES', 'REPAIR_LINK_ONLY', 'ANCESTOR_REBUILD_ONLY')
	JOIN rxegap_concept o ON o.concept_id = i.orphan_id
	JOIN rxegap_ref att ON att.ref = 'i' || i.resolved_id
	WHERE (o.vocabulary_id, att.vocabulary_id) <> ('RxNorm', 'RxNorm')
	UNION
	SELECT DISTINCT att.concept_code, o.concept_code, att.vocabulary_id, o.vocabulary_id, r.reverse_relationship_id, CURRENT_DATE, cEND, NULL
	FROM rxegap_infer i
	JOIN rxe_gap2_plan p ON p.orphan_concept_id = i.orphan_id
		AND p.scenario IN ('CREATE_INGREDIENT', 'CREATE_NODES', 'REPAIR_LINK_ONLY', 'ANCESTOR_REBUILD_ONLY')
	JOIN rxegap_concept o ON o.concept_id = i.orphan_id
	JOIN rxegap_ref att ON att.ref = 'i' || i.resolved_id
	JOIN relationship r ON r.relationship_id = i.rel
	WHERE (o.vocabulary_id, att.vocabulary_id) <> ('RxNorm', 'RxNorm')
	ON CONFLICT DO NOTHING;

	-- drug_strength_stage for new Comp / Drug / Quant / Box / Marketed Product nodes,
	-- derived from the drug_strength of the representative orphan (units and values are never invented)
	INSERT INTO drug_strength_stage (drug_concept_code, vocabulary_id_1, ingredient_concept_code, vocabulary_id_2, amount_value, amount_unit_concept_id,
		numerator_value, numerator_unit_concept_id, denominator_value, denominator_unit_concept_id, valid_start_date, valid_end_date, invalid_reason)
	SELECT dr.concept_code,
		dr.vocabulary_id,
		ing.concept_code,
		ing.vocabulary_id,
		ds.amount_value,
		ds.amount_unit_concept_id,
		CASE
			WHEN n.q = '' AND ovr.conc IS NOT NULL -- strength of the parent Drug (see rxegap_ds_ovr), not the rounded total / quantity
				THEN ovr.conc
			WHEN n.q = '' AND ds.denominator_value IS NOT NULL AND ds.numerator_unit_concept_id NOT IN (8554, 9325, 9324) AND ds.numerator_value > 0
				THEN ROUND(ds.numerator_value / ds.denominator_value, GREATEST(0, 2 - FLOOR(LOG(ds.numerator_value / ds.denominator_value))::INT))
			ELSE ds.numerator_value
		END,
		ds.numerator_unit_concept_id,
		CASE WHEN n.q = '' THEN NULL ELSE ds.denominator_value END,
		ds.denominator_unit_concept_id,
		CURRENT_DATE,
		cEND,
		NULL
	FROM rxe_gap2_new_concept nc
	JOIN rxegap_node n ON n.key = nc.node_key
	JOIN rxegap_ref dr ON dr.ref = 'n' || n.key
	JOIN rxegap_ds_raw ds ON ds.drug_concept_id = nc.representative_orphan_id
	JOIN rxegap_ref ing ON ing.ref = 'i' || COALESCE((SELECT resolved_id FROM rxegap_res WHERE attr_id = ds.ingredient_concept_id), ds.ingredient_concept_id)
	LEFT JOIN rxegap_ds_ovr ovr ON ovr.drug_concept_id = ds.drug_concept_id
		AND ovr.ing_id = COALESCE((SELECT resolved_id FROM rxegap_res WHERE attr_id = ds.ingredient_concept_id), ds.ingredient_concept_id)
	WHERE nc.kind = 'node'
		AND n.concept_class_id NOT IN ('Ingredient', 'Clinical Drug Form', 'Branded Drug Form') -- built by pConceptAncestor
		AND COALESCE((SELECT resolved_id FROM rxegap_res WHERE attr_id = ds.ingredient_concept_id), ds.ingredient_concept_id) = ANY (n.ing_ids);

	ANALYZE concept_stage;
	ANALYZE concept_relationship_stage;
	ANALYZE drug_strength_stage;

	-- the usual mapping pipeline for the new concepts
	PERFORM vocabulary_pack.CheckReplacementMappings();
	PERFORM vocabulary_pack.AddFreshMAPSTO();
	PERFORM vocabulary_pack.DeprecateWrongMAPSTO();

	-- clean up
	DROP TABLE rxegap_ds_ovr;
	DROP TABLE rxegap_infer, rxegap_attrdict, rxegap_orphan, rxegap_rl, rxegap_ds_raw, rxegap_attr_ids, rxegap_res, rxegap_new_attr, rxegap_ds, rxegap_form_orphan, rxegap_form_child, rxegap_form_ing, rxegap_excl_ing, rxegap_attr,
		rxegap_attrname, rxegap_node, rxegap_edge, rxegap_cand, rxegap_seed, rxegap_uname, rxegap_member, rxegap_healthy, rxegap_edge_x,
		rxegap_needed, rxegap_code, rxegap_std, rxegap_ref, rxegap_concept, rxegap_cr, rxegap_req_parent, rxegap_hedge, rxegap_missing, rxegap_desc, rxegap_up;
END;
$BODY$;
