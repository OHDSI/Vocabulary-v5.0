JNHI_Drug — Japanese MHLW Drug Price List

- vocabulary_id: JNHI_Drug
- vocabulary_name: Japanese MHLW Drug Price List

Source
- Publisher: Ministry of Health, Labour and Welfare, Japan (厚生労働省, MHLW)
- Dataset: 薬価基準収載品目リスト (NHI Drug Price Standard listed products)
- URL: https://www.mhlw.go.jp/topics/2026/04/tp20260401-01.html
  (FY2026 page; the URL changes with each fiscal-year price revision, while
  mid-year listings are added to the same page as new tpYYYYMMDD-01_NN.xlsx files)
- License: Public Data License 1.0 (PDL1.0) — attribution to MHLW
  MHLW (Health Insurance Bureau, Medical Economics Division) confirmed in writing in December 2026
  that the drug price listing codes published on its website have no usage restrictions and
  need no permission to use. The website is updated frequently, so check it on each update.
- Update frequency: several times a year (on each NHI price listing / revision)

Code
- 薬価基準収載医薬品コード (MHLW drug price listing code), 12 characters, e.g. 6131001M1088
- Structure: therapeutic category (4) + route and ingredient (3) + dosage form (1)
  + strength number within the category (1) + brand number (2) + check digit (1)
- Unique per row within a release, but not per product: for products listed under a
  unified generic name (統一名収載品), several manufacturers share one code (メーカー名 is empty)
- YJ code, HOT code and receipt-system (レセプト電算) codes are NOT included:
  they have separate rights holders and need permission before redistribution.

Source files
File names follow tpYYYYMMDD-01_NN.xlsx (YYYYMMDD = publication date), one sheet "ＨＰ用".
- _01: 内用薬 (oral)
- _02: 注射薬 (injection)
- _03: 外用薬 (topical)
- _04: 歯科用薬剤 (dental) — published less often; may keep an older date than _01–_03

All files share the same 15 columns (A-O); columns E-G have no header.
See create_source_tables.sql for the column-by-column description.

Raw files are kept locally under data/<publication date>/ and are not committed (see JNHI_Drug/.gitignore).

Scope
Discussed in https://github.com/OHDSI/Vocabulary-v5.0/issues/1320
- Phase 1: non-standard concepts only. English concept_name (JAN + strength + dosage form,
  brand names romanized); official Japanese name as concept_synonym (language_concept_id = 4181524).
  Codes removed from the price list are deprecated, not deleted.
- Curated English attributes (ingredient, dose form, brand name, strength with units) are the input
  for the Vocabulary Team's LLM-supported pilot (early 2027), which produces "Maps to" relationships
  to RxNorm / RxNorm Extension and new RxE concepts where needed.
- Attribution (PDL1.0): vocabulary_reference = MHLW listing URL + PDL1.0 + retrieval date;
  English names, OMOP formatting and mappings are added by OHDSI contributors.

Update of JNHI_Drug

Prerequisites:
- Schema DevV5 with copies of tables concept, concept_relationship and concept_synonym from ProdV5, fully indexed.
- The vocabulary JNHI_Drug registered with VOCABULARY_PACK.AddNewVocabulary (first release only).
- English names for all codes in concept_manual (concept_name, with vocabulary_id = 'JNHI_Drug').
  load_stage.sql stops with an error if a concept still has only its Japanese name.
- Working directory JNHI_Drug.

1. Run create_source_tables.sql
2. Download the latest source files (_01 to _04) and load them into sources.jnhi_drug,
   filling source_file, vocabulary_date (publication date) and vocabulary_version (e.g. 'JNHI_Drug 2026-12-04')
3. Run load_stage.sql
4. Run generic_update: devv5.GenericUpdate();
