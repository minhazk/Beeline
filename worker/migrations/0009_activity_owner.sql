-- Which phone and which saved line a Live Activity the server started is for, so a new one for the
-- same line (a Shortcut run again, or a travel time starting) ends the one it replaces.
ALTER TABLE activities ADD COLUMN device TEXT;
ALTER TABLE activities ADD COLUMN alert TEXT;
