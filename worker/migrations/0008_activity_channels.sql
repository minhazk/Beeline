-- Live Activities the server starts at a saved line's travel times listen on a broadcast channel
-- of their own (apns.ts), so they're kept up to date without the phone handing over a token,
-- which it only does once iOS wakes Beeline. For those, `token` is the server's own reference
-- (64 hex digits, in the Live Activity's attributes as `ref`, for the app to say it was
-- dismissed) and `channel` is the APNs channel. Phone-started ones keep `channel` NULL.
ALTER TABLE activities ADD COLUMN channel TEXT;
