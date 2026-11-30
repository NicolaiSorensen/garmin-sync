-- Provision the `garmin` database and its two roles on Azure Database for PostgreSQL.
--
-- The Azure counterpart of deploy/provision-garmin-db.sql, and the same end state: the
-- database is owned by garmin_ingest, garmin_mcp reads every table the ingester creates and
-- writes nothing. It differs where Azure does:
--   * the server admin is not a superuser, so it is made a member of garmin_ingest before it
--     can hand the database over or set that role's default privileges;
--   * it is idempotent, because the provision job runs on every deploy, and a re-run also
--     re-applies the passwords from Key Vault (that is how they are rotated);
--   * there are no archive_data/nvme_indexes tablespaces to grant on. Migration
--     0002_place_on_tablespaces.sql finds none and leaves everything on the default.
--
-- Run by the provision job (data.bicep) as the server admin, connected to `postgres`, with
-- the two role passwords in the environment. Needs PostgreSQL 16+ (GRANT ... WITH SET).

\getenv ingest_pw INGEST_PW
\getenv mcp_pw MCP_PW

SELECT format('CREATE ROLE %I LOGIN', r)
  FROM unnest(ARRAY['garmin_ingest', 'garmin_mcp']) AS r
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) \gexec

ALTER ROLE garmin_ingest LOGIN PASSWORD :'ingest_pw';
ALTER ROLE garmin_mcp    LOGIN PASSWORD :'mcp_pw';

GRANT garmin_ingest TO CURRENT_USER WITH INHERIT TRUE, SET TRUE;

SELECT 'CREATE DATABASE garmin OWNER garmin_ingest'
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'garmin') \gexec

\connect garmin

-- As the owner: `public` belongs to pg_database_owner, whose one member is garmin_ingest.
SET ROLE garmin_ingest;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO garmin_mcp;

-- Every table the ingester creates is granted SELECT as it is created; `ingest_session` is
-- then revoked by 0001_init.sql, so the session stays unreadable to the MCP process.
ALTER DEFAULT PRIVILEGES FOR ROLE garmin_ingest IN SCHEMA public
  GRANT SELECT ON TABLES TO garmin_mcp;

RESET ROLE;

-- A GRANT the grantor may not make is a warning, not an error, so check what actually holds.
DO $$ BEGIN
  IF NOT has_schema_privilege('garmin_ingest', 'public', 'CREATE')
     OR NOT has_schema_privilege('garmin_mcp', 'public', 'USAGE')
     OR has_schema_privilege('garmin_mcp', 'public', 'CREATE')
     OR has_database_privilege('garmin_mcp', 'garmin', 'CREATE') THEN
    RAISE EXCEPTION 'the grants on database garmin are not what provision.sql intends';
  END IF;
END $$;
