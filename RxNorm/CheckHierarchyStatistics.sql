CREATE OR REPLACE FUNCTION vocabulary_pack.CheckHierarchyStatistics (
	pBaseSchema TEXT DEFAULT 'devv5',
	pDevSchema TEXT DEFAULT NULL
)
RETURNS TABLE (
	check_name TEXT,
	devv5 BIGINT,
	dev BIGINT,
	diff BIGINT
)
	LANGUAGE plpgsql
AS
$BODY$

/*
Compares the drug hierarchy statistics after vocabulary_pack.pConceptAncestor in the development schema with the base schema (devv5).
Nothing is modified (only temporary tables are created and dropped). Run it AFTER GenericUpdate + pConceptAncestor of the development schema:

    SELECT * FROM vocabulary_pack.CheckHierarchyStatistics();                    -- current schema vs devv5
    SELECT * FROM vocabulary_pack.CheckHierarchyStatistics('devv5', 'dev_xyz');  -- explicit schemas

Result columns: check_name, devv5 (value in the base schema), dev (value in the development schema), diff (dev - devv5).

Checks (the three queries are the ones of RxNorm/vocab_specific_checks, executed once per schema; keep them in sync with the files):
 1. Orphans                              - orphan_drug_concepts.sql: valid standard drug concepts without a valid Ingredient ancestor (distinct concepts)
 2. Orphans not orphans in devv5         - orphans of the development schema that are not orphans in the base schema (new problems)
 3. Hierarchy gaps                       - hierarchy_golden_branch.sql: a level of the golden branch is missing
 4. Redundant ancestors                  - hierarchy_golden_branch.sql: a level of the golden branch is present more than once
 5. Redundant, new vs devv5              - redundant (concept, level) pairs that are not redundant in the base schema
 6. Redundant, new and no gap in devv5   - of those, the concepts that have no hierarchy gap in the base schema (really new redundancies)
 7. Drugs with fewer Comps than Ingredients / 8. with more Comps than Ingredients - comp_ingredient_count_direct_links.sql
 9. RxE drugs with a Precise Ingredient in drug_strength - must be 0 (RxE_drug_strength_update, issue #1311)
The 'new vs devv5' rows are 0 in the devv5 column by definition.
*/

DECLARE
	vSearchPath TEXT := CURRENT_SETTING('search_path');
	vDev TEXT := COALESCE(pDevSchema, CURRENT_SCHEMA());
	vSchema TEXT;
	vTag TEXT;
	vPreciseBase BIGINT;
	vPreciseDev BIGINT;
	vPrecise BIGINT;
	cOrphans CONSTANT TEXT := $orphans$

WITH hier (parent_class, rel, child_class) AS (
    VALUES
        ('Ingredient',          'RxNorm ing of',       'Clinical Drug Comp'),
        ('Ingredient',          'RxNorm ing of',       'Clinical Drug Form'),
        ('Clinical Drug Comp',  'Constitutes',         'Clinical Drug'),
        ('Clinical Drug Comp',  'Has tradename',       'Branded Drug Comp'),
        ('Clinical Drug Form',  'RxNorm inverse is a', 'Clinical Drug'),
        ('Clinical Drug Form',  'Has tradename',       'Branded Drug Form'),
        ('Branded Drug Comp',   'Constitutes',         'Branded Drug'),
        ('Branded Drug Form',   'RxNorm inverse is a', 'Branded Drug'),
        ('Clinical Drug',       'Has tradename',       'Branded Drug'),
        ('Clinical Drug',       'Has quantified form', 'Quant Clinical Drug'),
        ('Clinical Drug',       'Available as box',    'Clinical Drug Box'),
        ('Branded Drug',        'Has quantified form', 'Quant Branded Drug'),
        ('Branded Drug',        'Available as box',    'Branded Drug Box'),
        ('Quant Clinical Drug', 'Has tradename',       'Quant Branded Drug'),
        ('Quant Clinical Drug', 'Available as box',    'Quant Clinical Box'),
        ('Quant Branded Drug',  'Available as box',    'Quant Branded Box'),
        ('Clinical Drug Box',   'Has quantified form', 'Quant Clinical Box'),
        ('Clinical Drug Box',   'Has tradename',       'Branded Drug Box'),
        ('Branded Drug Box',    'Has quantified form', 'Quant Branded Box'),
        ('Quant Clinical Box',  'Has tradename',       'Quant Branded Box'),
        ('Clinical Pack',       'Has tradename',       'Branded Pack'),
        ('Clinical Pack',       'Available as box',    'Clinical Pack Box'),
        ('Branded Pack',        'Available as box',    'Branded Pack Box'),
        ('Clinical Pack Box',   'Has tradename',       'Branded Pack Box')
    UNION ALL
    SELECT p.c, 'Contained in', k.c
    FROM (VALUES ('Clinical Drug'), ('Quant Clinical Drug'), ('Branded Drug'), ('Quant Branded Drug')) p (c)
    CROSS JOIN (VALUES ('Clinical Pack'), ('Clinical Pack Box'), ('Branded Pack'), ('Branded Pack Box'), ('Marketed Product')) k (c)
    UNION ALL
    SELECT p.c, 'Has marketed form', 'Marketed Product'
    FROM (VALUES ('Clinical Drug'), ('Branded Drug'), ('Quant Clinical Drug'), ('Quant Branded Drug'),
                 ('Clinical Drug Box'), ('Branded Drug Box'), ('Quant Clinical Box'), ('Quant Branded Box'),
                 ('Clinical Pack'), ('Branded Pack'), ('Clinical Pack Box'), ('Branded Pack Box')) p (c)
),

hier_up AS (
    SELECT h.parent_class,
           h.child_class,
           r.reverse_relationship_id AS rel_up
    FROM hier h
    JOIN relationship r ON r.relationship_id = h.rel
),

attr_classes (concept_class_id) AS (
    VALUES ('Brand Name'), ('Dose Form'), ('Dose Form Group'), ('Clinical Dose Group'),
           ('Branded Dose Group'), ('Supplier'), ('Precise Ingredient')
),

scope AS (
    SELECT c.*
    FROM concept c
    WHERE c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND c.domain_id = 'Drug'
        AND c.standard_concept = 'S'
        AND c.invalid_reason IS NULL
        AND c.concept_class_id <> 'Ingredient'
        AND c.concept_class_id NOT IN (SELECT concept_class_id FROM attr_classes)
        AND c.concept_name !~* '\mvaccines?\M'
        AND c.concept_name !~* '\m(extracts?|leaf|leaves|pollens?|roots?|fruits?|herbs?|preparations?|venoms?)\M'
        AND c.concept_name !~* '\m(immune globulins?|immunoglobulins?|gamma globulins?|antitoxins?|antiven[io]ms?|toxoids?|antigens?|virus|vacc)\M'
        AND NOT EXISTS (
            SELECT 1
            FROM drug_strength xs
            JOIN concept xi ON xi.concept_id = xs.ingredient_concept_id
            WHERE xs.drug_concept_id = c.concept_id
                AND LOWER(xi.concept_name) IN (
                    'almagate', 'botulism antitoxin triv a,b&e', 'calcium chloride, dihydration', 'calcium phosphate dibasic',
                    'cerebral phospholipids', 'fibrinogen concentrate (human)', 'horse antihuman thymocyte gamma globulin',
                    'hyaluronan', 'influenza b virus antigen, hong kong 330-2001', 'interferon type ii',
                    'lymphocyte immune globulin, rabbit', 'magnesium thiosulfate', 'methylrosanilinium chloride',
                    'milk thistle fruit', 'pancrelipase', 'pancrelipase protease', 'penicillin', 'phospholipids', 'proteins',
                    'siberian ginseng root', 'silver preparation', 'sodium thiosulfate', 'thymocyte immunoglobulin',
                    'turpentine oil', 'yellow-fever virus'
                    )
            )
        AND NOT EXISTS (
            SELECT 1
            FROM concept_ancestor va
            JOIN concept vc ON vc.concept_id = va.ancestor_concept_id
                AND (vc.vocabulary_id = 'CVX' OR (vc.vocabulary_id = 'ATC' AND vc.concept_code LIKE 'J07%'))
            WHERE va.descendant_concept_id = c.concept_id
            )
),

orphans AS (
    SELECT s.*
    FROM scope s
    WHERE NOT EXISTS (
            SELECT 1
            FROM concept_ancestor ca
            JOIN concept ing ON ing.concept_id = ca.ancestor_concept_id
                AND ing.concept_class_id = 'Ingredient'
                AND ing.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
                AND ing.invalid_reason IS NULL
            WHERE ca.descendant_concept_id = s.concept_id
            )
),

tops AS (
    SELECT o.concept_id AS orphan_id,
           a.concept_id AS top_id,
           ca.max_levels_of_separation AS levels_up,
           RANK() OVER (PARTITION BY o.concept_id ORDER BY ca.max_levels_of_separation DESC) AS rnk
    FROM orphans o
    JOIN concept_ancestor ca ON ca.descendant_concept_id = o.concept_id
    JOIN concept a ON a.concept_id = ca.ancestor_concept_id
        AND a.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND a.concept_class_id NOT IN (SELECT concept_class_id FROM attr_classes)
),

top_ancestors AS (
    SELECT * FROM tops WHERE rnk = 1
),

parent_links AS (
    SELECT t.top_id,
           r.relationship_id,
           p.concept_id AS parent_id,
           p.concept_name AS parent_name,
           p.concept_class_id AS parent_class,
           p.invalid_reason AS parent_invalid_reason
    FROM (SELECT DISTINCT top_id FROM top_ancestors) t
    JOIN concept tc ON tc.concept_id = t.top_id
    JOIN hier_up hu ON hu.child_class = tc.concept_class_id
    JOIN concept_relationship r ON r.concept_id_1 = t.top_id
        AND r.relationship_id = hu.rel_up
        AND r.invalid_reason IS NULL
    JOIN concept p ON p.concept_id = r.concept_id_2
        AND p.concept_class_id = hu.parent_class
        AND p.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
),

parent_summary AS (
    SELECT top_id,
           BOOL_OR(parent_invalid_reason IS NULL) AS has_valid_parent,
           BOOL_OR(parent_invalid_reason IS NOT NULL) AS has_invalid_parent,
           STRING_AGG(DISTINCT parent_id || ' ' || parent_name || ' [' || parent_class || ', ' || relationship_id
                      || ', invalid_reason=' || COALESCE(parent_invalid_reason, 'NULL') || ']', '; ')
               FILTER (WHERE parent_invalid_reason IS NOT NULL) AS invalid_parents
    FROM parent_links
    GROUP BY top_id
)

SELECT o.concept_id AS orphan_concept_id,
       o.concept_code AS orphan_concept_code,
       o.concept_name AS orphan_concept_name,
       o.concept_class_id AS orphan_class,
       o.vocabulary_id AS orphan_vocabulary_id,
       tc.concept_id AS top_ancestor_id,
       tc.concept_code AS top_ancestor_code,
       tc.concept_name AS top_ancestor_name,
       tc.concept_class_id AS top_ancestor_class,
       tc.invalid_reason AS top_ancestor_invalid_reason,
       t.levels_up,
       CASE
           WHEN COALESCE(ps.has_valid_parent, FALSE) THEN 'VALID_PARENT_LINK_NOT_IN_ANCESTOR'
           WHEN COALESCE(ps.has_invalid_parent, FALSE) THEN 'ONLY_INVALID_PARENT_LINK'
           WHEN tc.concept_class_id = 'Ingredient' THEN 'TOP_IS_INVALID_INGREDIENT'
           ELSE 'NO_PARENT_LINK'
       END AS top_status,
       COALESCE(ps.has_invalid_parent, FALSE) AS has_invalid_further_parent,
       ps.invalid_parents
FROM top_ancestors t
JOIN orphans o ON o.concept_id = t.orphan_id
JOIN concept tc ON tc.concept_id = t.top_id
LEFT JOIN parent_summary ps ON ps.top_id = t.top_id
ORDER BY top_status, o.vocabulary_id, o.concept_class_id, o.concept_id

$orphans$;
	cGolden CONSTANT TEXT := $golden$

WITH req (drug_class, anc_class, rule) AS (
    VALUES
        ('Clinical Drug Form',  'Ingredient',          'ge1'),
        ('Clinical Drug Comp',  'Ingredient',          'ge1'),

        ('Clinical Drug',       'Ingredient',          'ge1'),
        ('Clinical Drug',       'Clinical Drug Comp',  'ing'),
        ('Clinical Drug',       'Clinical Drug Form',  'one'),

        ('Branded Drug Form',   'Ingredient',          'ge1'),
        ('Branded Drug Form',   'Clinical Drug Form',  'one'),

        ('Branded Drug Comp',   'Ingredient',          'ge1'),
        ('Branded Drug Comp',   'Clinical Drug Comp',  'ing'),

        ('Branded Drug',        'Ingredient',          'ge1'),
        ('Branded Drug',        'Clinical Drug Comp',  'ing'),
        ('Branded Drug',        'Clinical Drug Form',  'one'),
        ('Branded Drug',        'Clinical Drug',       'one'),
        ('Branded Drug',        'Branded Drug Comp',   'one'),
        ('Branded Drug',        'Branded Drug Form',   'one'),

        ('Quant Clinical Drug', 'Ingredient',          'ge1'),
        ('Quant Clinical Drug', 'Clinical Drug Comp',  'ing'),
        ('Quant Clinical Drug', 'Clinical Drug Form',  'one'),
        ('Quant Clinical Drug', 'Clinical Drug',       'one'),

        ('Quant Branded Drug',  'Ingredient',          'ge1'),
        ('Quant Branded Drug',  'Clinical Drug Comp',  'ing'),
        ('Quant Branded Drug',  'Clinical Drug Form',  'one'),
        ('Quant Branded Drug',  'Clinical Drug',       'one'),
        ('Quant Branded Drug',  'Quant Clinical Drug', 'one'),
        ('Quant Branded Drug',  'Branded Drug Comp',   'one'),
        ('Quant Branded Drug',  'Branded Drug Form',   'one'),
        ('Quant Branded Drug',  'Branded Drug',        'one'),

        ('Clinical Drug Box',   'Ingredient',          'ge1'),
        ('Clinical Drug Box',   'Clinical Drug Comp',  'ing'),
        ('Clinical Drug Box',   'Clinical Drug Form',  'one'),
        ('Clinical Drug Box',   'Clinical Drug',       'one'),

        ('Branded Drug Box',    'Ingredient',          'ge1'),
        ('Branded Drug Box',    'Clinical Drug Comp',  'ing'),
        ('Branded Drug Box',    'Clinical Drug Form',  'one'),
        ('Branded Drug Box',    'Clinical Drug',       'one'),
        ('Branded Drug Box',    'Clinical Drug Box',   'one'),
        ('Branded Drug Box',    'Branded Drug Comp',   'one'),
        ('Branded Drug Box',    'Branded Drug Form',   'one'),
        ('Branded Drug Box',    'Branded Drug',        'one'),

        ('Quant Clinical Box',  'Ingredient',          'ge1'),
        ('Quant Clinical Box',  'Clinical Drug Comp',  'ing'),
        ('Quant Clinical Box',  'Clinical Drug Form',  'one'),
        ('Quant Clinical Box',  'Clinical Drug',       'one'),
        ('Quant Clinical Box',  'Quant Clinical Drug', 'one'),
        ('Quant Clinical Box',  'Clinical Drug Box',   'one'),

        ('Quant Branded Box',   'Ingredient',          'ge1'),
        ('Quant Branded Box',   'Clinical Drug Comp',  'ing'),
        ('Quant Branded Box',   'Clinical Drug Form',  'one'),
        ('Quant Branded Box',   'Clinical Drug',       'one'),
        ('Quant Branded Box',   'Quant Clinical Drug', 'one'),
        ('Quant Branded Box',   'Quant Branded Drug',  'one'),
        ('Quant Branded Box',   'Clinical Drug Box',   'one'),
        ('Quant Branded Box',   'Branded Drug Comp',   'one'),
        ('Quant Branded Box',   'Branded Drug Form',   'one'),
        ('Quant Branded Box',   'Branded Drug',        'one'),
        ('Quant Branded Box',   'Branded Drug Box',    'one'),
        ('Quant Branded Box',   'Quant Clinical Box',  'one'),

        ('Marketed Product',    'Ingredient',          'ge1'),
        ('Marketed Product',    'Clinical Drug Comp',  'ing'),
        ('Marketed Product',    'Clinical Drug Form',  'one'),
        ('Marketed Product',    'Clinical Drug',       'one'),
        ('Marketed Product',    'Branded Drug Comp',   'br'),
        ('Marketed Product',    'Branded Drug Form',   'br'),
        ('Marketed Product',    'Branded Drug',        'br')
),
drug AS MATERIALIZED (
    SELECT c.concept_id, c.concept_code, c.concept_name, c.concept_class_id, c.vocabulary_id
    FROM concept c
    WHERE c.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND c.domain_id = 'Drug'
        AND c.standard_concept = 'S'
        AND c.invalid_reason IS NULL
        AND c.concept_class_id IN (SELECT DISTINCT drug_class FROM req)
),
anc AS MATERIALIZED (
    SELECT d.concept_id AS drug_id,
        a.concept_class_id AS anc_class,
        a.concept_id AS anc_id,
        a.concept_name AS anc_name
    FROM drug d
    JOIN concept_ancestor ca ON ca.descendant_concept_id = d.concept_id
        AND ca.ancestor_concept_id <> ca.descendant_concept_id
    JOIN concept a ON a.concept_id = ca.ancestor_concept_id
        AND a.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND a.invalid_reason IS NULL
        AND a.concept_class_id IN (SELECT DISTINCT anc_class FROM req)
),
cnt AS (
    SELECT drug_id,
        anc_class,
        COUNT(DISTINCT anc_id) AS n,
        STRING_AGG(DISTINCT anc_id || ' ' || anc_name, '; ') AS ancestors
    FROM anc
    GROUP BY drug_id, anc_class
),
ing AS (
    SELECT drug_id, n AS n_ing FROM cnt WHERE anc_class = 'Ingredient'
),
branded AS (
    SELECT DISTINCT drug_id FROM cnt WHERE anc_class IN ('Branded Drug Comp', 'Branded Drug Form', 'Branded Drug')
),
chk AS (
    SELECT d.concept_id, d.concept_code, d.concept_name, d.concept_class_id, d.vocabulary_id,
        r.anc_class,
        r.rule,
        COALESCE(c.n, 0) AS found,
        CASE r.rule
            WHEN 'one' THEN 1
            WHEN 'ge1' THEN 1
            WHEN 'ing' THEN COALESCE(i.n_ing, 0)
            WHEN 'br' THEN CASE WHEN b.drug_id IS NOT NULL THEN 1 ELSE 0 END
        END AS expected,
        c.ancestors
    FROM drug d
    JOIN req r ON r.drug_class = d.concept_class_id
    LEFT JOIN cnt c ON c.drug_id = d.concept_id AND c.anc_class = r.anc_class
    LEFT JOIN ing i ON i.drug_id = d.concept_id
    LEFT JOIN branded b ON b.drug_id = d.concept_id
)
SELECT CASE WHEN found < expected THEN 'hierarchy gap' ELSE 'redundant ancestor' END AS flag,
    concept_id,
    concept_code,
    concept_name,
    concept_class_id,
    vocabulary_id,
    anc_class AS ancestor_class,
    expected AS expected_count,
    found AS found_count,
    ancestors
FROM chk
WHERE found < expected
    OR (found > expected AND rule <> 'ge1')
ORDER BY flag, concept_class_id, anc_class, concept_id

$golden$;
	cCompIng CONSTANT TEXT := $compIng$

WITH drugs AS (
    SELECT c.concept_id, c.concept_code, c.concept_name, c.concept_class_id, c.vocabulary_id,
           CASE c.concept_class_id WHEN 'Clinical Drug' THEN 'Clinical Drug Comp' ELSE 'Branded Drug Comp' END AS comp_class
    FROM concept c
    WHERE c.concept_class_id IN ('Clinical Drug', 'Branded Drug')
        AND c.vocabulary_id = 'RxNorm Extension'
        AND c.invalid_reason IS NULL
        AND c.standard_concept = 'S'
),
base AS (
    SELECT d.concept_id AS drug_id, d.concept_id AS base_id
    FROM drugs d
    WHERE d.concept_class_id = 'Clinical Drug'
    UNION ALL
    SELECT d.concept_id, cd.concept_id
    FROM drugs d
    JOIN concept_relationship tr ON tr.concept_id_1 = d.concept_id AND tr.relationship_id = 'Tradename of' AND tr.invalid_reason IS NULL
    JOIN concept cd ON cd.concept_id = tr.concept_id_2
        AND cd.concept_class_id = 'Clinical Drug'
        AND cd.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND cd.invalid_reason IS NULL
        AND cd.standard_concept = 'S'
    WHERE d.concept_class_id = 'Branded Drug'
),
ing AS (
    SELECT b.drug_id,
           COUNT(DISTINCT i.concept_id) AS n,
           STRING_AGG(DISTINCT i.concept_id || ' ' || i.concept_name, ' | ') AS list
    FROM base b
    JOIN concept_relationship nr ON nr.concept_id_2 = b.base_id AND nr.relationship_id IN ('Constitutes', 'RxNorm inverse is a') AND nr.invalid_reason IS NULL
    JOIN concept nb ON nb.concept_id = nr.concept_id_1
        AND nb.concept_class_id IN ('Clinical Drug Comp', 'Clinical Drug Form')
        AND nb.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND nb.invalid_reason IS NULL
        AND nb.standard_concept = 'S'
    JOIN concept_relationship r ON r.concept_id_1 = nb.concept_id AND r.relationship_id = 'RxNorm has ing' AND r.invalid_reason IS NULL
    JOIN concept i ON i.concept_id = r.concept_id_2
        AND i.concept_class_id = 'Ingredient'
        AND i.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND i.invalid_reason IS NULL
        AND i.standard_concept = 'S'
    GROUP BY b.drug_id
),
comp AS (
    SELECT d.concept_id AS drug_id,
           COUNT(DISTINCT k.concept_id) AS n,
           STRING_AGG(DISTINCT k.concept_id || ' ' || k.concept_name || ' [' || k.vocabulary_id || ']', ' | ') AS list
    FROM drugs d
    JOIN concept_relationship r ON r.concept_id_2 = d.concept_id AND r.relationship_id = 'Constitutes' AND r.invalid_reason IS NULL
    JOIN concept m ON m.concept_id = r.concept_id_1
        AND m.concept_class_id = d.comp_class
        AND m.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND m.invalid_reason IS NULL
        AND m.standard_concept = 'S'
    LEFT JOIN concept_relationship t ON d.concept_class_id = 'Branded Drug' AND t.concept_id_2 = m.concept_id AND t.relationship_id = 'Has tradename' AND t.invalid_reason IS NULL
    JOIN concept k ON k.concept_id = CASE d.concept_class_id WHEN 'Clinical Drug' THEN m.concept_id ELSE t.concept_id_1 END
        AND k.concept_class_id = 'Clinical Drug Comp'
        AND k.vocabulary_id IN ('RxNorm', 'RxNorm Extension')
        AND k.invalid_reason IS NULL
        AND k.standard_concept = 'S'
    GROUP BY d.concept_id
)
SELECT CASE WHEN COALESCE(k.n, 0) < COALESCE(i.n, 0) THEN 'fewer comps than ingredients' ELSE 'more comps than ingredients' END AS flag,
       d.concept_id, d.concept_code, d.concept_name, d.concept_class_id AS drug_class, d.vocabulary_id,
       COALESCE(i.n, 0) AS ingredients, COALESCE(k.n, 0) AS comps,
       i.list AS ingredient_list, k.list AS comp_list
FROM drugs d
LEFT JOIN ing i ON i.drug_id = d.concept_id
LEFT JOIN comp k ON k.drug_id = d.concept_id
WHERE COALESCE(k.n, 0) <> COALESCE(i.n, 0)
ORDER BY flag, d.concept_class_id, d.concept_name

$compIng$;
BEGIN
	--1. The same three checks in each schema (search_path decides which tables are read)
	FOR vSchema, vTag IN
		SELECT pBaseSchema, 'b'
		UNION ALL
		SELECT vDev, 'd'
	LOOP
		PERFORM SET_CONFIG('search_path', vSchema || ', pg_catalog', TRUE);

		EXECUTE FORMAT('DROP TABLE IF EXISTS pg_temp.rxecs_orph_%1$s, pg_temp.rxecs_gold_%1$s, pg_temp.rxecs_comp_%1$s', vTag);
		EXECUTE FORMAT('CREATE TEMP TABLE rxecs_orph_%s AS ', vTag) || cOrphans;
		EXECUTE FORMAT('CREATE TEMP TABLE rxecs_gold_%s AS ', vTag) || cGolden;
		EXECUTE FORMAT('CREATE TEMP TABLE rxecs_comp_%s AS ', vTag) || cCompIng;

		EXECUTE $$
			SELECT COUNT(DISTINCT ds.drug_concept_id)
			FROM drug_strength ds
			JOIN concept d ON d.concept_id = ds.drug_concept_id
				AND d.vocabulary_id = 'RxNorm Extension'
				AND d.invalid_reason IS NULL
			JOIN concept i ON i.concept_id = ds.ingredient_concept_id
				AND i.concept_class_id = 'Precise Ingredient'
			$$ INTO vPrecise;

		IF vTag = 'b' THEN
			vPreciseBase := vPrecise;
		ELSE
			vPreciseDev := vPrecise;
		END IF;
	END LOOP;

	PERFORM SET_CONFIG('search_path', vSearchPath, TRUE);

	CREATE INDEX rxecs_gold_b_idx ON rxecs_gold_b (flag, concept_id, ancestor_class);
	CREATE INDEX rxecs_gold_d_idx ON rxecs_gold_d (flag, concept_id, ancestor_class);
	ANALYZE rxecs_gold_b;
	ANALYZE rxecs_gold_d;

	--2. Result
	RETURN QUERY
	WITH new_red AS (
		SELECT g.concept_id,
			g.ancestor_class
		FROM rxecs_gold_d g
		WHERE g.flag = 'redundant ancestor'
			AND NOT EXISTS (
				SELECT 1
				FROM rxecs_gold_b b
				WHERE b.flag = 'redundant ancestor'
					AND b.concept_id = g.concept_id
					AND b.ancestor_class = g.ancestor_class
				)
		),
	res AS (
		SELECT 1 AS ord,
			'Orphans' AS nm,
			(SELECT COUNT(DISTINCT orphan_concept_id) FROM rxecs_orph_b)::BIGINT AS b,
			(SELECT COUNT(DISTINCT orphan_concept_id) FROM rxecs_orph_d)::BIGINT AS d
		UNION ALL
		SELECT 2,
			'Orphans that are not orphans in devv5',
			0,
			(SELECT COUNT(DISTINCT o.orphan_concept_id) FROM rxecs_orph_d o WHERE o.orphan_concept_id NOT IN (SELECT orphan_concept_id FROM rxecs_orph_b))
		UNION ALL
		SELECT 3,
			'Hierarchy gaps',
			(SELECT COUNT(*) FROM rxecs_gold_b WHERE flag = 'hierarchy gap'),
			(SELECT COUNT(*) FROM rxecs_gold_d WHERE flag = 'hierarchy gap')
		UNION ALL
		SELECT 4,
			'Redundant ancestors',
			(SELECT COUNT(*) FROM rxecs_gold_b WHERE flag = 'redundant ancestor'),
			(SELECT COUNT(*) FROM rxecs_gold_d WHERE flag = 'redundant ancestor')
		UNION ALL
		SELECT 5,
			'Redundant ancestors, new vs devv5',
			0,
			(SELECT COUNT(*) FROM new_red)
		UNION ALL
		SELECT 6,
			'Redundant ancestors, new vs devv5 and no hierarchy gap in devv5',
			0,
			(SELECT COUNT(*)
				FROM new_red n
				WHERE NOT EXISTS (
						SELECT 1
						FROM rxecs_gold_b b
						WHERE b.flag = 'hierarchy gap'
							AND b.concept_id = n.concept_id
						)
				)
		UNION ALL
		SELECT 7,
			'Drugs with fewer Comps than Ingredients',
			(SELECT COUNT(*) FROM rxecs_comp_b WHERE flag = 'fewer comps than ingredients'),
			(SELECT COUNT(*) FROM rxecs_comp_d WHERE flag = 'fewer comps than ingredients')
		UNION ALL
		SELECT 8,
			'Drugs with more Comps than Ingredients',
			(SELECT COUNT(*) FROM rxecs_comp_b WHERE flag = 'more comps than ingredients'),
			(SELECT COUNT(*) FROM rxecs_comp_d WHERE flag = 'more comps than ingredients')
		UNION ALL
		SELECT 9,
			'RxE drugs with a Precise Ingredient in drug_strength',
			vPreciseBase,
			vPreciseDev
		)
	SELECT r.nm,
		r.b,
		r.d,
		r.d - r.b
	FROM res r
	ORDER BY r.ord;

	DROP TABLE rxecs_orph_b, rxecs_orph_d, rxecs_gold_b, rxecs_gold_d, rxecs_comp_b, rxecs_comp_d;
END;
$BODY$;
