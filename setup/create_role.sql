-- Read-only role for backups: it can dump the data but not modify or drop anything.
-- Run as a superuser. Replace the password before use.

CREATE ROLE backup_ro LOGIN PASSWORD 'CHANGE_ME';
GRANT CONNECT ON DATABASE boutique TO backup_ro;
GRANT pg_read_all_data TO backup_ro;
