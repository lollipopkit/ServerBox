-- Admin-configured third-party plugin catalog JSON index URLs fetched
-- alongside the official catalog mirrors.
CREATE TABLE IF NOT EXISTS plugin_catalog_source (
    url        TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);
