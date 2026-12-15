#!/bin/sh
# Creates or updates Keycloak's database and login on the shared RDS PostgreSQL.
# Same script as the app deployment repository's charts/ksys-app/files/db-init.sh.
#
# Runs before every deployment (Argo CD Sync hook) and is safe to repeat:
#   - creates the login and database only if missing
#   - sets the login's password to the current ksys-<env>/keycloak/db-password (picks up rotation)
#   - the login owns only its own database; nobody else can connect to it
#
# Input (from the Job): /work/master.json  RDS-managed master secret {"username","password"}
#                       DB_PASSWORD         Keycloak's database password (letters and digits)
#                       DATABASES           "db:login" (here: keycloak:keycloak)
#                       PGHOST PGPORT PGSSLMODE
set -eu

# Read one string field from a small JSON object, handling JSON escapes (\" \\ \/ \n \t).
json_get() {
  awk -v key="$1" '
    { doc = doc $0 "\n" }
    END {
      k = "\"" key "\""
      i = index(doc, k)
      if (i == 0) exit 1
      s = substr(doc, i + length(k))
      sub(/^[ \t\r\n]*:[ \t\r\n]*"/, "", s)
      out = ""
      while (length(s) > 0) {
        c = substr(s, 1, 1)
        if (c == "\\") {
          n = substr(s, 2, 1)
          if (n == "n") out = out "\n"
          else if (n == "t") out = out "\t"
          else out = out n
          s = substr(s, 3)
          continue
        }
        if (c == "\"") break
        out = out c
        s = substr(s, 2)
      }
      printf "%s", out
    }' "$2"
}

PGUSER="$(json_get username /work/master.json)" || { echo "master secret has no username" >&2; exit 1; }
PGPASSWORD="$(json_get password /work/master.json)" || { echo "master secret has no password" >&2; exit 1; }
export PGUSER PGPASSWORD
export PGDATABASE=postgres

case "$DB_PASSWORD" in
  "" | *[!A-Za-z0-9]*)
    echo "ksys-<env>/keycloak/db-password must be set and contain letters and digits only" >&2
    exit 1 ;;
esac

echo "Connecting to ${PGHOST}:${PGPORT} as ${PGUSER} (sslmode=${PGSSLMODE})"
psql -v ON_ERROR_STOP=1 -qAtc "select 'server ' || current_setting('server_version')"

for spec in $DATABASES; do
  db="${spec%%:*}"
  usr="${spec#*:}"
  echo "Database ${db}, login ${usr}"

  psql -v ON_ERROR_STOP=1 -q -v db="$db" -v usr="$usr" -v pw="$DB_PASSWORD" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN', :'usr')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'usr') \gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'usr', :'pw') \gexec
-- RDS: the master user is not a superuser. PostgreSQL 16+ gives the creator of a role only
-- ADMIN on it; making the login a database owner and managing that database's schema also
-- need SET and INHERIT.
SELECT format('GRANT %I TO CURRENT_USER WITH INHERIT TRUE, SET TRUE', :'usr')
 WHERE NOT (pg_has_role(CURRENT_USER, :'usr', 'SET') AND pg_has_role(CURRENT_USER, :'usr', 'USAGE')) \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'db', :'usr')
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db') \gexec
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"db" TO :"usr";
SQL

  psql -v ON_ERROR_STOP=1 -q -d "$db" -v usr="$usr" <<'SQL'
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT ALL ON SCHEMA public TO :"usr";
ALTER SCHEMA public OWNER TO :"usr";
SQL
done

echo "Keycloak database is ready"
