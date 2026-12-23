# Manual mapping updates

## Input

Use the approved [concept_relationship_manual_updated.csv](https://drive.google.com/file/d/1LCnaBEBU8Tj3q562K2cGJIQHra5JisC0/view?usp=sharing) as the single manual update input. Preserve and export the existing `concept_relationship_manual` table before applying updates.

The CSV uses the standard eight columns in this order:

- `concept_code_1`, `concept_code_2`
- `vocabulary_id_1`, `vocabulary_id_2`
- `relationship_id`
- `valid_start_date`, `valid_end_date`
- `invalid_reason`

A blank `invalid_reason` represents an approved active mapping; `D` represents an exact deprecation directive. The relationship key includes both codes, both vocabularies and the relationship type. Supply one decision per key.

Include active manual exceptions and deprecations required to suppress unwanted relationships. Retain existing manual decisions by default; the reconciliation script removes eligible redundant legacy families only when the automatic mapping set and validity dates match.

## Procedure

1. Run `create_inputs.sql` in the prepared development schema.
2. Import the approved CSV into an empty `concept_relationship_manual_updated` table. Use CSV header mode and preserve empty `invalid_reason` as NULL.
3. Run `../vocab_specific_checks/crm_qa.sql`; resolve reported input errors.
4. Follow the [CIEL refresh runbook](../readme.md). The transactional `stage_refresh.psql` executes ranking, manual reconciliation, staging and acceptance checks.
5. Review the final typed relationships and validity intervals, including the required deprecations and Maps to / Maps to value families, before GenericUpdate.

Keep supporting review files separate from the CSV input.
