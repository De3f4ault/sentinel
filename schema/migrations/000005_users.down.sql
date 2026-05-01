DROP FUNCTION IF EXISTS lookup_user_by_email(text);
DROP TRIGGER IF EXISTS users_updated_at ON users;
DROP TABLE IF EXISTS users CASCADE;
