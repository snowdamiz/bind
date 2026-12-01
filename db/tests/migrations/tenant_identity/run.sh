#!/usr/bin/env bash
set -euo pipefail

test_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
migration_dir="$test_dir/../../../migrations/postgres"
pg_bin=${PG_BINDIR:-$(pg_config --bindir)}
cluster=$(mktemp -d /tmp/bind-tenant-identity.XXXXXXXX)
cleanup() {
    if [[ -f "$cluster/data/postmaster.pid" ]]; then
        "$pg_bin/pg_ctl" -D "$cluster/data" -m immediate -w stop >/dev/null
    fi
    rm -rf -- "$cluster"
}
trap cleanup EXIT

db_user=bind_migration_test
"$pg_bin/initdb" -D "$cluster/data" --username="$db_user" --auth=trust --no-locale --encoding=UTF8 >/dev/null

# The private socket directory isolates the port even when other tests run concurrently.
port=$((49152 + RANDOM % 16384))
if ! "$pg_bin/pg_ctl" -D "$cluster/data" -l "$cluster/postgres.log" -w -t 15 \
    -o "-p $port -c listen_addresses= -c unix_socket_directories=$cluster -c statement_timeout=15000" \
    start >/dev/null; then
    cat "$cluster/postgres.log" >&2
    exit 1
fi

sql() {
    env -i PATH="$PATH" PGCONNECT_TIMEOUT=5 "$pg_bin/psql" -X -q -w -v ON_ERROR_STOP=1 \
        -h "$cluster" -p "$port" -U "$db_user" -d postgres "$@"
}

apply() {
    sql -1 -c 'SET LOCAL ROLE bind_test_migrator' -f "$1"
}

migrations=(
    20261126193942_accounts
    20261126193943_projects_and_ingest
    20261126193944_audit_log
    20261201184507_audit_log_account_retention
)
apply_up() {
    local migration
    for migration in "${migrations[@]}"; do
        apply "$migration_dir/$migration.up.sql"
    done
}
apply_down() {
    local index
    for ((index = ${#migrations[@]} - 1; index >= 0; index--)); do
        apply "$migration_dir/${migrations[index]}.down.sql"
    done
}
check_down() {
    sql <<'SQL'
DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_class WHERE relnamespace = 'public'::regnamespace)
       OR EXISTS (SELECT FROM pg_proc WHERE pronamespace = 'public'::regnamespace) THEN
        RAISE EXCEPTION 'down left public schema objects behind';
    END IF;
END;
$$;
SQL
}

printf 'Testing %s on disposable port %s\n' "$("$pg_bin/postgres" --version)" "$port"
sql -1 -c 'CREATE ROLE bind_test_migrator NOLOGIN' -c 'GRANT CREATE ON SCHEMA public TO bind_test_migrator'
apply_up
sql -1 -f "$test_dir/up.sql"

# Separate transactions append to the same organization while also writing multi-row batches.
sql -1 -f "$test_dir/append.sql" &
first_writer=$!
sql -1 -f "$test_dir/append.sql" &
second_writer=$!
writer_status=0
wait "$first_writer" || writer_status=1
wait "$second_writer" || writer_status=1
if ((writer_status)); then
    exit 1
fi
sql -1 -f "$test_dir/check_chain.sql"
sql -1 -f "$test_dir/purge.sql"
sql -1 -f "$test_dir/check_chain.sql"

apply_down
check_down
apply_up
apply_down
check_down
printf 'Tenant identity migrations passed up, behavior, concurrent append, account purge, down, and reapply checks.\n'
