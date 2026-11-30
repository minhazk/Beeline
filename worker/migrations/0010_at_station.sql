-- The watched station the phone last said it's at (`{"id","since"}`), for saved lines that start
-- their next trains there: a travel time that begins while you're already there starts it then.
ALTER TABLE devices ADD COLUMN at_station TEXT;
