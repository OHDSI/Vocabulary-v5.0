-- hierarchy_golden_branch.sql
--
-- Checks that every valid standard RxNorm / RxNorm Extension drug concept has the ancestors of the "golden branch"
-- (Ingredient > Clinical Drug Comp / Clinical Drug Form > Clinical Drug > Branded Drug Comp / Branded Drug Form > Branded Drug
--  > Quant Drug > Box > Quant Box > Marketed Product), exactly once. It complements orphan_drug_concepts.sql:
-- that check only asks "is there an Ingredient above", this one asks "is every level of the branch there, and only once".
--
-- Run it AFTER GenericUpdate + vocabulary_pack.pConceptAncestor in a schema that contains concept and concept_ancestor
-- (e.g. dev_xyz, or devv5/prodv5 for a baseline). Nothing is modified. Only concept and concept_ancestor are read.
--
-- Ancestors are taken from concept_ancestor (any level, the concept itself excluded; do NOT filter on min_levels_of_separation > 0:
-- Has tradename / Has quantified form edges have 0 levels, so e.g. a Clinical Drug above its Branded Drug has min_levels_of_separation = 0) and only VALID RxNorm / RxNorm Extension
-- concepts of the golden-branch classes are counted. For every checked concept and every ancestor class required for its class
-- the number of distinct ancestors of that class is compared with the expected one:
--   found < expected  ->  flag 'hierarchy gap'        (a level of the branch is missing)
--   found > expected  ->  flag 'redundant ancestor'   (e.g. two valid Clinical Drug Forms above one Branded Drug)
--
-- Expected number of ancestors per class (rule in the req list below):
--   'one'  exactly 1                                    (Clinical Drug Form, Clinical Drug, Branded Drug Form, Branded Drug Comp, Branded Drug, ...)
--   'ing'  as many as the concept has valid Ingredient ancestors   (Clinical Drug Comp: one per ingredient; none expected without an Ingredient,
--          that case is reported as a gap of the Ingredient level)
--   'ge1'  at least 1, no upper limit                   (Ingredient: multi-ingredient drugs have several)
--   'br'   Marketed Product only: the branded levels (Branded Drug Form / Comp / Branded Drug) are required together, exactly 1 each, when
--          the Marketed Product has at least one of them; a non-branded Marketed Product has none and is not flagged
--
-- Out of scope: Packs and Pack Boxes (their content is not a single chain), Clinical Drug Comp / Clinical Drug Form (checked for the Ingredient only).
-- Vaccines, extracts, biologics etc. are NOT excluded here (unlike the orphan tool): filter on concept_name if they are noise.
--
-- Result: one row per concept and violated level. For a summary wrap the query, e.g. CREATE TABLE t AS <query>; then GROUP BY flag, concept_class_id, ancestor_class.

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
    -- valid ancestors of the golden-branch classes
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
    -- Marketed Products with at least one branded level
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
ORDER BY flag, concept_class_id, anc_class, concept_id;
