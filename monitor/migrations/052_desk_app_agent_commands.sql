-- The commands of an app the owner lets agents run (Agent mode, MCP clients), a
-- JSON list of ids: none until allowed, and one an update adds asks again.
ALTER TABLE desk_app_package ADD COLUMN agent_commands TEXT;
