-- Iceberg JDBC catalog schema V1, catalog identity qt_data. Run by
-- bootstrap.sh as the master user inside the catalog database; :"user" is
-- the catalog application role, which only receives DML on these tables
-- (jdbc.init-catalog-tables=false on the Glue side).
CREATE TABLE IF NOT EXISTS iceberg_tables (
    catalog_name VARCHAR(255) NOT NULL,
    table_namespace VARCHAR(255) NOT NULL,
    table_name VARCHAR(255) NOT NULL,
    metadata_location VARCHAR(1000),
    previous_metadata_location VARCHAR(1000),
    iceberg_type VARCHAR(5),
    PRIMARY KEY (catalog_name, table_namespace, table_name)
);

CREATE TABLE IF NOT EXISTS iceberg_namespace_properties (
    catalog_name VARCHAR(255) NOT NULL,
    namespace VARCHAR(255) NOT NULL,
    property_key VARCHAR(255),
    property_value VARCHAR(1000),
    PRIMARY KEY (catalog_name, namespace, property_key)
);

INSERT INTO iceberg_namespace_properties
    (catalog_name, namespace, property_key, property_value)
VALUES
    ('qt_data', 'silver', 'location', 's3://airflow-lab/iceberg/warehouse/silver.db'),
    ('qt_data', 'gold', 'location', 's3://airflow-lab/iceberg/warehouse/gold.db')
ON CONFLICT (catalog_name, namespace, property_key)
DO UPDATE SET property_value = EXCLUDED.property_value
WHERE iceberg_namespace_properties.property_value IS DISTINCT FROM EXCLUDED.property_value;

GRANT USAGE ON SCHEMA public TO :"user";
GRANT SELECT, INSERT, UPDATE, DELETE ON iceberg_tables, iceberg_namespace_properties TO :"user";
