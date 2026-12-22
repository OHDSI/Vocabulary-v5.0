-- Register new concept_class and relationship valid for clinical phenotyping, Regimen derivation and/or filtering to support HemOnc v55 model representation in OHDSI
DO $_$
BEGIN
	IF NOT EXISTS (SELECT 1 FROM concept_class WHERE concept_class_id = 'Intent') THEN
		PERFORM vocabulary_pack.AddNewConceptClass(
			pConcept_class_id => 'Intent',
			pConcept_class_name => 'Intent'
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM concept_class WHERE concept_class_id = 'Salt Form') THEN
		PERFORM vocabulary_pack.AddNewConceptClass(
			pConcept_class_id => 'Salt Form',
			pConcept_class_name => 'Salt Form'
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM concept_class WHERE concept_class_id = 'Setting') THEN
		PERFORM vocabulary_pack.AddNewConceptClass(
			pConcept_class_id => 'Setting',
			pConcept_class_name => 'Setting'
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM concept_class WHERE concept_class_id = 'Synthetic Regimen') THEN
		PERFORM vocabulary_pack.AddNewConceptClass(
			pConcept_class_id => 'Synthetic Regimen',
			pConcept_class_name => 'Synthetic Regimen'
		);
	END IF;

	-- shortened / new relationship_id from load_stage CASE (varchar(20)) + reverses
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has allo suppressor') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has allograft suppressor (HemOnc)',
			pRelationship_id => 'Has allo suppressor',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'Allo suppressor of',
			pRelationship_name_rev => 'Allograft suppressor of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
	-- exact source id: 'Has allo suppr Rx' (spaces, not underscore)
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has allo suppr Rx') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has allograft suppressor Rx (HemOnc)',
			pRelationship_id => 'Has allo suppr Rx',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'Allo suppr Rx of',
			pRelationship_name_rev => 'Allograft suppressor Rx of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has alt route form') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has alternate route formulation (HemOnc)',
			pRelationship_id => 'Has alt route form',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'Alt route form of',
			pRelationship_name_rev => 'Alternate route formulation of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has MFDS indication') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has MFDS indication (HemOnc)',
			pRelationship_id => 'Has MFDS indication',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'MFDS indication of',
			pRelationship_name_rev => 'MFDS indication of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has restorative Rx') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has restorative therapy Rx (HemOnc)',
			pRelationship_id => 'Has restorative Rx',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'Restorative Rx of',
			pRelationship_name_rev => 'Restorative therapy Rx of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has restorative tx') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has restorative therapy (HemOnc)',
			pRelationship_id => 'Has restorative tx',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'Restorative tx of',
			pRelationship_name_rev => 'Restorative therapy of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
	IF NOT EXISTS (SELECT 1 FROM relationship WHERE relationship_id = 'Has salt form') THEN
		PERFORM vocabulary_pack.AddNewRelationship(
			pRelationship_name => 'Has salt form (HemOnc)',
			pRelationship_id => 'Has salt form',
			pIs_hierarchical => 0,
			pDefines_ancestry => 0,
			pReverse_relationship_id => 'Salt form of',
			pRelationship_name_rev => 'Salt form of (HemOnc)',
			pIs_hierarchical_rev => 0,
			pDefines_ancestry_rev => 0
		);
	END IF;
END $_$;
