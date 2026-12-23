# CIEL Refresh Runbook

This runbook describes the OMOP CIEL refresh for release `v2026-11-25`.

An edge represents a single typed concept relationship, identified by the source concept, target vocabulary, target concept code, and relationship ID.

## Prerequisites

- A dedicated development schema prepared using the vocabulary team's `FastRecreateSchema` procedure, with the matching vocabulary baseline, stage tables, indexes, manual relationships, metadata tables, and `vocabulary_pack` / `qa_tests` utilities.
- The released CIEL source snapshot in `sources` (concepts, names, mappings, source versions and retirement history).
- The approved `concept_relationship_manual_updated.csv`, prepared as described in [Manual work](manual_work/readme.md).
- For API source loading: an OCL token, PostgreSQL `plpython3u` and Python `requests` available to the PostgreSQL service account.

Export existing manual relationships before resetting the development schema. Use a fresh database session and select the working development schema through the search path.

## Source loading

Source data dictionary: [CIEL source tables](https://docs.google.com/spreadsheets/d/1SEPF6SWBtQT5RCjy5UdnBTB_5HdqD-GY/edit).

Run the following scripts from `load_source_tables` in order if the source loader needs to be installed:

1. `create_source_tables.sql`
2. `addtional_functions.sql`
3. `load_ciel_concepts.sql`
4. `load_ciel_mappings.sql`
5. `load_ciel_source_versions.sql`
6. `get_ciel_concept_retired_version.sql`
7. `load_ciel_all.sql`

Use the prepared November snapshot for this refresh. To retrieve the release again, execute:

```sql
SELECT * FROM sources.load_ciel_all(
    p_token          := 'YOUR_TOKEN',
    p_source_version := 'v2026-11-25',
    p_clear          := true
);
```

Supply the token securely. Verify the release and completeness of the downloaded source tables before staging. `p_source_version := NULL` selects HEAD; `'latest'` selects the latest published release. Explicit and latest published releases require `p_clear := true`. HEAD also supports incremental upserts with `p_clear := false`.

## Refresh sequence

1. Prepare the development schema and import the approved CSV using [Manual work](manual_work/readme.md). Run `vocab_specific_checks/crm_qa.sql` and resolve input errors.
2. Run `stage_refresh.psql` using psql in the prepared schema. It captures the active mapping baseline for metadata and executes `maps_for_load_stage.sql`, `manual_work/crm_changes.sql`, `load_stage.sql` and `vocab_specific_checks/load_stage_qa.sql` transactionally. See [Mapping ranking](maps_for_load_stage_README.md).
3. Run `vocab_specific_checks/maps_for_load_stage_qa.sql` and inspect the stage QA results. Resolve blocking findings and review flagged mapping families, domains, validity intervals, synonyms and structural relationships.
4. Run the vocabulary team's installed GenericUpdate procedure in the same working schema and database session after stage acceptance.
5. Run `metadata.sql` in that same session to populate metadata for newly active mappings while preserving existing metadata.
6. Run `vocab_specific_checks/after_generic_qa.sql` and the standard vocabulary QA procedures. Review the results before release.

If a stage execution fails, roll back the failed transaction and resolve the error before restarting in a fresh session. Preserve the session after successful staging so the metadata baseline remains available.

## Load stage logic

1. Set the release date and recreate the staging contents. Derive names, concept classes, validity dates and retirement status from the source. Assign a deterministic class-based domain as the initial domain because the final mapping set is still being assembled.
2. Normalize synonyms and stage automatic clinical mappings from ranks 1 and 2. Preserve validity dates for retained relationships.
3. Apply exact deprecations and approved manual relationships, then preserve eligible structural and replacement relationships from CIEL.
4. Validate replacements, derive eligible fresh Maps to relationships, process deprecated or ambiguous mappings and reapply exact deprecations after the helper functions. Stage historical retirement for eligible missing relationships.
5. Recalculate the domain from the final active Standard Maps to relationships where the target domain is unique. Unmapped and mixed-domain concepts retain the deterministic class fallback. This ordering bases clinical domains on the reconciled mapping set rather than intermediate candidates.

## Vocabulary-specific rules

- An active Standard Maps to target determines the source domain when all eligible targets share one domain. Unmapped and mixed-domain concepts use a deterministic CIEL class fallback; review mixed-domain cases.
- Structural source relationships are processed separately in `load_stage.sql`: `Q-AND-A` becomes `Has Answer`; eligible Dose Form Group `CONCEPT-SET` and `Route of administration` become `Has component` and `Has route of admin`. `REPLACED BY` supplies concept replacement links.
- The pipeline preserves active question/value mapping families and applies manual decisions by exact typed relationship.

Further documentation: [CIEL refresh logic](https://docs.google.com/document/d/1f2D-YDlSYS0OG6qTuqdcaSPnra1tjNBVrgmat2-MN1k/edit?usp=drive_link).
