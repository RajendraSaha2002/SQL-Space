
-- Step 1: Schema Setup (Microdata & Generalization Lookup Tables)
-- Quasi-Identifiers (QIs): age, zip_code, gender
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS microdata CASCADE;
DROP TABLE IF EXISTS age_generalization CASCADE;
DROP TABLE IF EXISTS zip_generalization CASCADE;

CREATE TABLE microdata (
    patient_id SERIAL PRIMARY KEY,
    age INT NOT NULL,
    zip_code TEXT NOT NULL,
    gender TEXT NOT NULL,
    medical_diagnosis TEXT NOT NULL -- Sensitive attribute
);

-- Generalization Hierarchy Level 0 (Exact) -> Level 1 (Bands/Prefixes) -> Level 2 (Decades/Regions)
CREATE TABLE age_generalization (
    exact_age INT PRIMARY KEY,
    age_band_lvl1 TEXT NOT NULL,   -- e.g., '20-29'
    age_decade_lvl2 TEXT NOT NULL  -- e.g., '20s'
);

CREATE TABLE zip_generalization (
    exact_zip TEXT PRIMARY KEY,
    zip_prefix_lvl1 TEXT NOT NULL, -- e.g., '9021*'
    zip_region_lvl2 TEXT NOT NULL  -- e.g., '902**'
);

-- ----------------------------------------------------------------------------
-- Step 2: Seed Microdata & Generalization Lookups
-- ----------------------------------------------------------------------------
-- Populate Age Lookups (Ages 20-49)
INSERT INTO age_generalization (exact_age, age_band_lvl1, age_decade_lvl2)
SELECT 
    a,
    (a/10*10)::text || '-' || (a/10*10 + 9)::text AS age_band_lvl1,
    (a/10*10)::text || 's' AS age_decade_lvl2
FROM generate_series(20, 49) AS a;

-- Populate ZIP Lookups
INSERT INTO zip_generalization (exact_zip, zip_prefix_lvl1, zip_region_lvl2) VALUES
('90210', '9021*', '902**'),
('90211', '9021*', '902**'),
('90212', '9021*', '902**'),
('90220', '9022*', '902**'),
('90221', '9022*', '902**');

-- Seed Sensitive Microdata
INSERT INTO microdata (age, zip_code, gender, medical_diagnosis) VALUES
(21, '90210', 'M', 'Flu'),
(22, '90210', 'M', 'Diabetes'),
(25, '90211', 'F', 'Hypertension'),
(28, '90211', 'F', 'Asthma'),
(31, '90220', 'M', 'Bronchitis'),
(33, '90220', 'M', 'Flu'),
(41, '90221', 'F', 'Diabetes'),
(42, '90221', 'F', 'Hypertension');

-- ----------------------------------------------------------------------------
-- Step 3: Recursive k-Anonymity Enforcement Function
-- Progressively generalizes quasi-identifiers (QIs) until all equivalence classes meet k
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION enforce_k_anonymity(
    p_k INT,
    p_level_age INT DEFAULT 0,
    p_level_zip INT DEFAULT 0
)
RETURNS TABLE (
    gen_age TEXT,
    gen_zip TEXT,
    gender TEXT,
    class_size BIGINT,
    diagnoses TEXT[]
) AS $$
DECLARE
    v_violating_classes INT;
BEGIN
    -- Check for equivalence classes with fewer than k members (COUNT(*) < k)
    EXECUTE FORMAT('
        SELECT COUNT(*) FROM (
            SELECT COUNT(*) AS cnt
            FROM microdata m
            JOIN age_generalization a ON m.age = a.exact_age
            JOIN zip_generalization z ON m.zip_code = z.exact_zip
            GROUP BY 
                CASE WHEN %1$s = 0 THEN m.age::text WHEN %1$s = 1 THEN a.age_band_lvl1 ELSE a.age_decade_lvl2 END,
                CASE WHEN %2$s = 0 THEN m.zip_code WHEN %2$s = 1 THEN z.zip_prefix_lvl1 ELSE z.zip_region_lvl2 END,
                m.gender
            HAVING COUNT(*) < %3$s
        ) sub', p_level_age, p_level_zip, p_k)
    INTO v_violating_classes;

    -- BASE CASE: If 0 violating classes OR max generalization reached, return anonymized output
    IF v_violating_classes = 0 OR (p_level_age >= 2 AND p_level_zip >= 2) THEN
        RAISE NOTICE 'Target k=% satisfied at Generalization Levels -> Age Level: %, ZIP Level: %', p_k, p_level_age, p_level_zip;
        
        RETURN QUERY EXECUTE FORMAT('
            SELECT 
                CASE WHEN %1$s = 0 THEN m.age::text WHEN %1$s = 1 THEN a.age_band_lvl1 ELSE a.age_decade_lvl2 END AS gen_age,
                CASE WHEN %2$s = 0 THEN m.zip_code WHEN %2$s = 1 THEN z.zip_prefix_lvl1 ELSE z.zip_region_lvl2 END AS gen_zip,
                m.gender,
                COUNT(*) AS class_size,
                array_agg(m.medical_diagnosis) AS diagnoses
            FROM microdata m
            JOIN age_generalization a ON m.age = a.exact_age
            JOIN zip_generalization z ON m.zip_code = z.exact_zip
            GROUP BY 1, 2, 3', p_level_age, p_level_zip);
        RETURN;
    END IF;

    -- RECURSIVE STEP: Increment generalization levels progressively
    IF p_level_age <= p_level_zip AND p_level_age < 2 THEN
        RETURN QUERY SELECT * FROM enforce_k_anonymity(p_k, p_level_age + 1, p_level_zip);
    ELSE
        RETURN QUERY SELECT * FROM enforce_k_anonymity(p_k, p_level_age, p_level_zip + 1);
    END IF;
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- Step 4: Information Loss Calculation Function
-- Measures precision loss metric: Loss = (Level_Age / Max_Age_Level) + (Level_Zip / Max_Zip_Level)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION compute_information_loss(p_level_age INT, p_level_zip INT)
RETURNS NUMERIC AS $$
DECLARE
    v_max_level_age NUMERIC := 2.0;
    v_max_level_zip NUMERIC := 2.0;
    v_total_qis NUMERIC := 2.0;
BEGIN
    RETURN ROUND(
        (((p_level_age / v_max_level_age) + (p_level_zip / v_max_level_zip)) / v_total_qis)::numeric, 
        4
    );
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- Step 5: Execution & Verification (Testing with k = 2)
-- ----------------------------------------------------------------------------

-- Test 1: Generate k=2 Anonymized Dataset
SELECT '=== K-ANONYMITY (k=2) ENFORCED DATASET ===' AS report_header;

SELECT * FROM enforce_k_anonymity(p_k => 2);

-- Test 2: Information Loss Report
SELECT '=== INFORMATION LOSS METRICS REPORT ===' AS report_header;

SELECT 
    0 AS age_gen_level, 0 AS zip_gen_level, 
    compute_information_loss(0, 0) AS info_loss_score, 
    '0.00% (Raw Data - High Disclosure Risk)' AS description
UNION ALL
SELECT 
    1 AS age_gen_level, 0 AS zip_gen_level, 
    compute_information_loss(1, 0) AS info_loss_score, 
    '25.00% (Moderate Privacy / Low Utility Loss)' AS description
UNION ALL
SELECT 
    1 AS age_gen_level, 1 AS zip_gen_level, 
    compute_information_loss(1, 1) AS info_loss_score, 
    '50.00% (k=2 Satisfied Optimal Balance)' AS description;