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
**************************************************************************/

-- One row per line of the MHLW 薬価基準収載品目リスト (tpYYYYMMDD-01_NN.xlsx, sheet "ＨＰ用").
-- All four files (_01 内用薬, _02 注射薬, _03 外用薬, _04 歯科用薬剤) share the same 15 columns (A-O)
-- and are loaded into this single table. Columns E-G have no header in the source.
DROP TABLE IF EXISTS SOURCES.JNHI_DRUG;
CREATE TABLE SOURCES.JNHI_DRUG
(
    CATEGORY                 VARCHAR (20),   -- A 区分: 内用薬 / 注射薬 / 外用薬 / 歯科用薬剤
    DRUG_CODE                VARCHAR (12),   -- B 薬価基準収載医薬品コード (unique within a release)
    INGREDIENT_NAME          VARCHAR (255),  -- C 成分名
    STRENGTH                 VARCHAR (255),  -- D 規格 (full-width text, e.g. １ｍｇ１錠)
    JP_FLAG                  VARCHAR (5),    -- E (no header) '局' = 日本薬局方 (Japanese Pharmacopoeia)
    NARCOTIC_FLAG            VARCHAR (5),    -- F (no header) '麻' = 麻薬 (narcotic)
    ASTERISK_FLAG            VARCHAR (5),    -- G (no header) '※'; meaning TBC (seen on maker-specific 局方品, e.g. アスピリン（山善）)
    PRODUCT_NAME             VARCHAR (255),  -- H 品名
    MANUFACTURER             VARCHAR (255),  -- I メーカー名 (empty for 統一名収載品)
    GENERIC_FLAG             VARCHAR (10),   -- J 診療報酬において加算等の算定対象となる後発医薬品: '後発品' / '★'
    BRAND_FLAG               VARCHAR (10),   -- K 先発医薬品: '先発品' / '準先発品'
    BRAND_WITH_GENERIC_FLAG  VARCHAR (5),    -- L 同一剤形・規格の後発医薬品がある先発医薬品: '○'
    PRICE                    NUMERIC,        -- M 薬価 (JPY)
    TRANSITIONAL_EXPIRY      VARCHAR (50),   -- N 経過措置による使用期限, Japanese era text, e.g. 'R9.3.31まで'
    REMARKS                  VARCHAR (255),  -- O 備考, e.g. 'R8.12.4収載', 'R8.11.1新薬価適用'
    SOURCE_FILE              VARCHAR (50),   -- file the row came from, e.g. tp20261204-01_01.xlsx
    VOCABULARY_DATE          DATE,
    VOCABULARY_VERSION       VARCHAR (200)
);
