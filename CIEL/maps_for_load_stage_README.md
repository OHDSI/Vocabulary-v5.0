# CIEL mapping ranking

## Purpose and inputs

`maps_for_load_stage.sql` builds the automated CIEL to OMOP Standard mapping candidates for `load_stage.sql`. It uses the released CIEL source tables in `sources` and the matching OMOP `concept`, `concept_relationship` and `concept_ancestor` tables. Prepare the manual input before ranking so approved value families are preserved.

## Ranking strategy

| Route | Rank | Selection |
| --- | --- | --- |
| D1 | 1 | Explicit CIEL `MAPS TO` to an active Standard concept. |
| D2 | 2 | Explicit CIEL `MAPS TO` through one eligible active Standard crosswalk endpoint. The intermediate target must have zero active Maps to value relationships on the release date. |
| Legacy | 1 | Direct Standard targets via `SAME-AS`, `NARROWER-THAN` or `BROADER-THAN`. |
| Legacy | 2 | OMOP crosswalks from nonstandard targets, including supplementary drug ingredients. |

Explicit CIEL `MAPS TO` takes precedence when the full bundle resolves. Numeric codes in `OMOP-Standard` are OMOP concept IDs; Extension targets use vocabulary-specific concept codes. Preserve existing legacy or manual Maps to / Maps to value families when present, since the current source release supplies explicit Maps to only. Legacy ranking also applies to codes lacking supported explicit source references.

Legacy rules consider the CIEL class, target vocabulary, combination drugs and parent-child relationships. The detailed rule definitions are in the SQL. Incomplete explicit bundles and ambiguous alias pairs are held for manual review; eligible distinct targets are preserved.

## Execution order

1. Normalize supported source vocabulary labels and resolve legacy SAME-AS, NARROWER-THAN and BROADER-THAN references against OMOP.
2. Build the deterministic legacy rank 1 and rank 2 candidates. This establishes a fallback and detects the existing Maps to / Maps to value families before applying the explicit mapping policy.
3. Apply legacy ingredient and parent-child cleanup; collect unresolved legacy cases.
4. Resolve active explicit MAPS TO references. Select direct Standard targets (D1), then eligible single-endpoint OMOP crosswalks (D2). Require complete explicit bundles and preserve active value families. Explicit candidates replace eligible legacy candidates at this step.
5. Report incomplete bundles, alias pairs and multiple ingredients; deduplicate by exact typed relationship. The final table is ready for manual reconciliation.

The SQL computes the legacy candidates first so the explicit overlay can compare against the existing mapping families. Explicit mappings still receive precedence in the final selection, subject to those safeguards.

## Output and review

The consolidated `maps_for_load_stage` table contains the following fields:

- `source_code`, `source_name`, `source_class`: CIEL concept identity.
- `map_type`: CIEL source relationship used as mapping evidence.
- `target_concept_id`, `target_concept_code`, `target_concept_name`, `target_vocabulary_id`: OMOP target identity.
- `target_domain_id`, `target_concept_class_id`, `target_standard_concept`, `target_invalid_reason`: OMOP target attributes.
- `relationship_id`: resulting OMOP Maps to or Maps to value relationship.
- `rank_num`: selection route priority (1 or 2); `rule_applied`: rule used to select the mapping.

A source concept may produce several typed rows. Review the reported legacy unmapped/problematic candidates, incomplete explicit bundles, alias pairs and multiple ingredient targets. Run `vocab_specific_checks/maps_for_load_stage_qa.sql` from the CIEL folder and resolve BLOCK findings; REVIEW findings require assessment.

Follow the [CIEL refresh runbook](readme.md) for execution order. `stage_refresh.psql` incorporates ranking, manual reconciliation and staging; the ranking script recreates its intermediate tables and removes them after processing.
