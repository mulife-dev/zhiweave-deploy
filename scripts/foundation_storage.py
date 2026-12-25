"""Prepare foundation namespaces before Base starts; never alter existing passwords."""
import json
from pathlib import Path
import re
import subprocess
import sys

from deployment_toml import tomllib


IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,62}\Z")


def contracts(config_root, expected_database):
    root = Path(config_root)
    base = tomllib.loads((root / 'base/application.toml').read_text())['database']
    values = [base]
    for path in sorted((root / 'base/bootstrap').glob('*/app.json')):
        app = json.loads(path.read_text())
        if not isinstance(app, dict):
            raise ValueError('invalid bootstrap application contract')
        if type(app.get('storageRequired')) is not bool:
            raise ValueError('bootstrap storage requirement is missing')
        if app['storageRequired']:
            values.append(app['database'])
        elif app.get('database') is not None:
            raise ValueError('storage-free bootstrap declares a database')
    credentials, schemas = {}, {}
    for value in values:
        if not isinstance(value, dict):
            raise ValueError('invalid foundation database contract')
        if value.get('dbServer') not in ('postgres:5432', 'postgres') or value.get('dbName') != expected_database:
            raise ValueError('foundation storage must target the deployed PostgreSQL database')
        for field in ('dbName', 'schemaName', 'username'):
            if not isinstance(value.get(field), str) or not IDENTIFIER.fullmatch(value[field]):
                raise ValueError('invalid foundation storage identity')
        password = value.get('password')
        if not isinstance(password, str) or not password or any(c in password for c in '\n\r\x00'):
            raise ValueError('foundation account credentials are unavailable')
        user, schema = value['username'], value['schemaName']
        if user in credentials and credentials[user] != password:
            raise ValueError('one foundation account has conflicting credentials')
        if schema in schemas and schemas[schema] != user:
            raise ValueError('one foundation schema has conflicting owners')
        if schema.lower().startswith('pg_') or schema.lower() in ('public', 'information_schema'):
            raise ValueError('foundation must declare an explicit non-system schema')
        credentials[user], schemas[schema] = password, user
    return credentials, schemas


def quoted(value):
    # Identities have already passed IDENTIFIER; quoting still preserves case.
    return '"' + value.replace('"', '""') + '"'


def literal(value):
    return "'" + value.replace("'", "''") + "'"


def execute(command, payload):
    result = subprocess.run(command, input=payload, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError('foundation database preparation failed; verify provisioned accounts and grants')
    return result.stdout.strip()


def account_query(database, user, password, query, run):
    # Password travels on stdin, never in argv, SQL text, output or a disk file.
    command = ['docker', 'exec', '-i', 'postgres', 'sh', '-c',
               'IFS= read -r PGPASSWORD; export PGPASSWORD; exec psql -X -q -v ON_ERROR_STOP=1 -h postgres -U "$1" -d "$2" -Atqc "$3"',
               'foundation-account-check', user, database, query]
    return run(command, password + '\n')


def prepare(config_root, expected_database, run=execute):
    credentials, schemas = contracts(config_root, expected_database)
    # Existing accounts/passwords must work before any namespace is changed.
    # Initial deployment accounts/database are prepared by the PostgreSQL image;
    # external/custom accounts must also be provisioned before this step.
    for user, password in sorted(credentials.items()):
        if account_query(expected_database, user, password, 'SELECT 1', run) != '1':
            raise RuntimeError('foundation account authentication was not confirmed')
    statements = ['BEGIN;', "SET LOCAL lock_timeout = '10s';",
                  "SELECT pg_advisory_xact_lock(hashtextextended(current_database() || ':foundation-storage', 0));"]
    for schema, user in sorted(schemas.items()):
        statements.append('CREATE SCHEMA IF NOT EXISTS ' + quoted(schema) + ' AUTHORIZATION ' + quoted(user) + ';')
        check = ('has_schema_privilege(' + literal(user) + ', ' + literal(schema) + ", 'USAGE') AND "
                 'has_schema_privilege(' + literal(user) + ', ' + literal(schema) + ", 'CREATE')")
        statements.append('DO $$ BEGIN IF NOT (' + check + ") THEN RAISE EXCEPTION 'foundation schema grants mismatch'; END IF; END $$;")
    statements.append('CREATE EXTENSION IF NOT EXISTS pg_stat_statements;')
    statements.append('COMMIT;')
    command = ['docker', 'exec', '-i', 'postgres', 'sh', '-c',
               'exec psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$1"',
               'foundation-schema-prepare', expected_database]
    run(command, '\n'.join(statements) + '\n')
    if expected_database != 'postgres':
        ext_command = ['docker', 'exec', '-i', 'postgres', 'sh', '-c',
                       'exec psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$1"',
                       'foundation-extension-prepare', 'postgres']
        run(ext_command, 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements;\n')
    # Verify through the actual application identity after the owner transaction.
    for schema, user in sorted(schemas.items()):
        query = ('SELECT has_schema_privilege(current_user, ' + literal(schema) + ", 'USAGE') AND "
                 'has_schema_privilege(current_user, ' + literal(schema) + ", 'CREATE')")
        if account_query(expected_database, user, credentials[user], query, run) != 't':
            raise RuntimeError('foundation schema access was not confirmed')


if __name__ == '__main__':
    try:
        if len(sys.argv) != 3:
            raise ValueError('usage: foundation_storage.py <rendered-config-root> <database>')
        prepare(sys.argv[1], sys.argv[2])
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        # Parser exceptions may contain source excerpts with credentials.
        print('foundation storage preparation failed; verify rendered contracts, accounts and grants', file=sys.stderr)
        sys.exit(1)
