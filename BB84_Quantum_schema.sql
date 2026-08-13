DROP TABLE IF EXISTS bb84_simulations CASCADE;

-- Table to store raw simulation outputs from C++
CREATE TABLE bb84_simulations (
    id SERIAL PRIMARY KEY,
    trial_id INT NOT NULL,
    eve_rate DOUBLE PRECISION NOT NULL,
    num_qubits INT NOT NULL,
    sifted_key_length INT NOT NULL,
    sample_size INT NOT NULL,
    qber DOUBLE PRECISION NOT NULL,
    eve_detected BOOLEAN NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX idx_eve_rate ON bb84_simulations(eve_rate);

-- SQL Analytical View for Python to query
CREATE OR REPLACE VIEW qkd_detection_stats AS
SELECT 
    eve_rate,
    COUNT(*) AS total_trials,
    ROUND(AVG(sifted_key_length)::numeric, 2) AS avg_sifted_length,
    ROUND(AVG(qber)::numeric, 4) AS avg_qber,
    ROUND(STDDEV(qber)::numeric, 4) AS stddev_qber,
    COUNT(CASE WHEN eve_detected THEN 1 END) AS detected_count,
    ROUND((COUNT(CASE WHEN eve_detected THEN 1 END)::numeric / COUNT(*)) * 100, 2) AS detection_accuracy_pct
FROM bb84_simulations
GROUP BY eve_rate
ORDER BY eve_rate ASC;