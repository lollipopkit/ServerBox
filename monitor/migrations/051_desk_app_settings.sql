-- What is set of each app's settings (`settings` in its manifest), as JSON. One
-- with no row is at its default.
CREATE TABLE desk_app_setting (
    app_id TEXT NOT NULL,
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    PRIMARY KEY (app_id, key)
);

-- The ones declared `secret`: sealed (`db::sealed`), and in a table of their
-- own for a settings backup to leave out.
CREATE TABLE desk_app_secret (
    app_id TEXT NOT NULL,
    key TEXT NOT NULL,
    secret TEXT NOT NULL,
    PRIMARY KEY (app_id, key)
);
