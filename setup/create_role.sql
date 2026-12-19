-- Read-only role for backups: it can dump the data but not modify or drop anything.
-- Run as a superuser: sudo -u postgres psql -d boutique -f setup/create_role.sql
-- The password is typed at the prompt, so it never appears in the shell history,
-- the psql history or the server logs.

CREATE ROLE backup_ro LOGIN;
\password backup_ro

-- pg_read_all_data reads every database of the cluster, not only this one.
-- If the cluster hosts other databases, grant only what this one needs instead:
--   GRANT USAGE ON SCHEMA public TO backup_ro;
--   GRANT SELECT ON ALL TABLES IN SCHEMA public TO backup_ro;
--   GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO backup_ro;
--   ALTER DEFAULT PRIVILEGES FOR ROLE <table_owner> IN SCHEMA public
--     GRANT SELECT ON TABLES TO backup_ro;
-- A table the role cannot read then makes the backup fail with an alert.
GRANT pg_read_all_data TO backup_ro;
