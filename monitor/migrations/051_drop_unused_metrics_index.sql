-- No query asks for a host's samples by its name: a database holds one host's.
-- It took a tenth of the database, and a page of every sample written.
DROP INDEX IF EXISTS idx_system_metrics_server_name;
