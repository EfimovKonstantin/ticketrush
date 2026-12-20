BEGIN;
CREATE TABLE IF NOT EXISTS roles (
    name text PRIMARY KEY,
    permissions text[] NOT NULL CHECK (permissions <@ ARRAY['users.manage','events.write','status.read'])
);
INSERT INTO roles VALUES ('user','{}'), ('admin','{users.manage,events.write,status.read}')
ON CONFLICT DO NOTHING;
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_role_check;
ALTER TABLE users ADD COLUMN IF NOT EXISTS blocked boolean NOT NULL DEFAULT false;
ALTER TABLE users ADD COLUMN IF NOT EXISTS session_version bigint NOT NULL DEFAULT 0;
DO $$ BEGIN
 IF NOT EXISTS (SELECT FROM pg_constraint WHERE conrelid='users'::regclass AND conname='users_role_fk') THEN
   ALTER TABLE users ADD CONSTRAINT users_role_fk FOREIGN KEY(role) REFERENCES roles(name);
 END IF;
END $$;
GRANT SELECT, INSERT, UPDATE(permissions) ON roles TO tickets_api;
GRANT UPDATE(role, blocked, session_version) ON users TO tickets_api;
COMMIT;
