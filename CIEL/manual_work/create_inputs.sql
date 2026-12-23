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
* Authors: Polina Talapova, Maksym Trofymenko, Christian Reich, Timur Vakhitov, Michael Kallfelz
* OpenAI Dot (ChatGPT) assisted with code refactoring, documentation, mapping quality
* assurance, and reproducibility testing; final curation and release decisions
* remain the responsibility of the human authors.
* Date: 2026, 2025, 2021, 2020
**************************************************************************/
-- Prepare manual mapping updates in the working schema.
CREATE TABLE IF NOT EXISTS concept_relationship_manual_updated (
    concept_code_1 varchar(50) NOT NULL,
    concept_code_2 varchar(50) NOT NULL,
    vocabulary_id_1 varchar(20) NOT NULL,
    vocabulary_id_2 varchar(20) NOT NULL,
    relationship_id varchar(20) NOT NULL,
    valid_start_date date NOT NULL,
    valid_end_date date NOT NULL,
    invalid_reason varchar(1)
);
