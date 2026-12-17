#!/usr/bin/env bash
set -euo pipefail
umask 077

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
php_image=${OJS_TEST_PHP_IMAGE:?Set OJS_TEST_PHP_IMAGE to a local candidate PHP image}
nginx_image=${OJS_TEST_NGINX_IMAGE:?Set OJS_TEST_NGINX_IMAGE to a local candidate Nginx image}
pg_image=${OJS_TEST_PG_IMAGE:-postgres:17}
case "$pg_image" in
    postgres:17|postgres:17@sha256:*|docker.io/library/postgres:17|docker.io/library/postgres:17@sha256:*) ;;
    *) printf '%s\n' 'Only the official PostgreSQL 17 fixture image is accepted.' >&2; exit 2 ;;
esac
for tool in docker openssl python3; do command -v "$tool" >/dev/null; done
docker_endpoint=$(docker context inspect "$(docker context show)" --format '{{.Endpoints.docker.Host}}')
# DOCKER_CONTEXT takes priority over DOCKER_HOST when both are present.
if [[ ! ${DOCKER_CONTEXT-} && ${DOCKER_HOST-} ]]; then docker_endpoint=$DOCKER_HOST; fi
case "$docker_endpoint" in
    unix://*) ;;
    *) printf '%s\n' 'Refusing a non-local Docker endpoint.' >&2; exit 2 ;;
esac
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES COMPOSE_REMOVE_ORPHANS
docker compose version
for image in "$php_image" "$nginx_image"; do
    docker image inspect --format 'candidate={{.Id}} architecture={{.Architecture}}' "$image"
done
if ! docker image inspect "$pg_image" >/dev/null 2>&1; then docker pull "$pg_image"; fi

project="ojs-smoke-$(date +%s)-$(openssl rand -hex 5)"
work=$(mktemp -d -- /tmp/ojs-smoke.XXXXXXXX)
dbnet="${project}_db"
edge="${project}_edge"
pg="${project}-postgres"
pgvol="${project}_pg17"
created_net=0
created_pg=0
created_vol=0
compose_ready=0
step=initialization
checks=0

fixture_compose() {
    docker compose --project-name "$project" --env-file "$work/empty.env" \
        -f "$work/compose.json" "$@"
}
cleanup() {
    local rc=$? cleaned=0
    trap - EXIT
    set +e
    if (( compose_ready )); then fixture_compose --profile tools down -v --timeout 5 >/dev/null 2>&1 || cleaned=1; fi
    if (( created_pg )); then docker rm -f "$pg" >/dev/null 2>&1 || cleaned=1; fi
    if (( created_vol )); then docker volume rm "$pgvol" >/dev/null 2>&1 || cleaned=1; fi
    if (( created_net )); then docker network rm "$dbnet" >/dev/null 2>&1 || cleaned=1; fi
    if [[ $work =~ ^/tmp/ojs-smoke\.[a-zA-Z0-9]+$ ]]; then
        rm -rf -- "$work" || cleaned=1
    else
        cleaned=1
    fi
    printf 'CLEANUP scoped=%s result=%s\n' "$project" "$cleaned"
    if (( rc != 0 )); then printf 'FAIL step=%s exit=%s\n' "$step" "$rc" >&2; fi
    if (( cleaned != 0 )); then exit 1; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
pass() { ((checks+=1)); printf 'PASS %s\n' "$*"; }
fail() { printf '%s\n' "$*" >&2; exit 1; }
safe_install_status() {
    # Only reviewed fixed operator messages from our wrapper, no raw vendor log.
    local log=$1
    grep -xFf - "$log" >&2 <<'SAFE' || true
OJS: A required section is missing in the OJS config template.
OJS: Another OJS installation process holds the database setup lock.
OJS: Could not write private runtime config.
OJS: Duplicate key in the OJS config template.
OJS: Expected runtime UID:GID 10001:10001.
OJS: Installation failed. Do not rerun on partial data; inspect using a restricted, redacted procedure.
OJS: OJS app key must be canonical base64: followed by 32 encoded bytes.
OJS: OJS config template is inaccessible.
OJS: OJS schema does not match the pinned release.
OJS: OJS schema is absent, partial or does not match release 3.5.0-7. Use only the explicit install or approved upgrade procedure.
OJS: OJS_BASE_URL must be one HTTPS origin without a subdirectory.
OJS: OJS_DB_NAME and OJS_DB_USER must be lowercase PostgreSQL identifiers.
OJS: OJS_LOCALE must be a locale included in this release.
OJS: OJS_TIME_ZONE must be a supported IANA identifier.
OJS: PostgreSQL CA bundle contains an invalid CA certificate.
OJS: PostgreSQL CA file unavailable.
OJS: PostgreSQL CA must be a bounded PEM certificate bundle.
OJS: PostgreSQL TLS defaults not enforced by the entrypoint.
OJS: PostgreSQL connection or TLS verification failed.
OJS: PostgreSQL must use an unprivileged OJS role and the dedicated public schema.
OJS: Private files, public files and cache mounts must be provisioned for OJS.
OJS: Private runtime config could not be verified or published.
OJS: Refused an unexpected runtime config target link.
OJS: Refused control characters in a runtime config value.
OJS: Runtime config mount or image config link is not correctly provisioned.
OJS: Set a valid OJS_INSTALL_ADMIN_USERNAME and OJS_INSTALL_ADMIN_EMAIL.
OJS: The database is not empty. Install will not overwrite existing or partial data.
OJS: Unexpected OJS config template header.
OJS: Unexpected entrypoint arguments.
SAFE
    grep -E '^OJS: (Missing or invalid file|Invalid one-line secret format) for OJS_[A-Z_]+_FILE\.$' "$log" >&2 || true
    if grep -Fq 'permission denied' "$log"; then printf '%s\n' 'Fixture engine or container reported permission denied.' >&2; fi
}

step=fixture-material
mkdir -m 0700 "$work/secrets" "$work/pg"
: > "$work/empty.env"
# External role regression: 12 printable bytes including space and punctuation.
printf '%s #$!\n' "$(openssl rand -hex 4)" > "$work/secrets/db_password"
openssl rand -hex 24 > "$work/secrets/install_admin_password"
openssl rand -hex 24 > "$work/pg/owner-password"
openssl rand -hex 32 > "$work/secrets/salt"
printf 'base64:%s\n' "$(openssl rand -base64 32)" > "$work/secrets/app_key"
# Both CAs are syntactically valid; only "good" issued the postgres certificate.
for ca in good wrong; do
    openssl req -x509 -sha256 -newkey rsa:2048 -nodes -days 2 \
        -subj "/CN=OJS $project $ca fixture CA" -addext basicConstraints=critical,CA:TRUE \
        -addext keyUsage=critical,keyCertSign,cRLSign \
        -keyout "$work/$ca-ca.key" -out "$work/$ca-ca.crt" >/dev/null 2>&1
done
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=postgres' \
    -keyout "$work/pg/server.key" -out "$work/server.csr" >/dev/null 2>&1
cat > "$work/server.ext" <<'TLS'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:postgres
TLS
openssl x509 -req -days 2 -sha256 -in "$work/server.csr" -CA "$work/good-ca.crt" \
    -CAkey "$work/good-ca.key" -CAcreateserial -extfile "$work/server.ext" \
    -out "$work/pg/server.crt" >/dev/null 2>&1
cp -- "$work/wrong-ca.crt" "$work/secrets/db_ca.pem"
# Fixture only: parent dir 0700, mounts are read-only, process UID 10001.
# Production secrets must use the actual UID/GID and narrow ownership/ACL.
chmod 0444 "$work/secrets/"*
cat > "$work/pg/pg_hba.conf" <<'HBA'
local     all      all             trust
hostssl   ojs      ojs  all        scram-sha-256
host      all      all  all        reject
HBA
cat > "$work/pg/init.sql" <<SQL
CREATE ROLE ojs LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD '$(< "$work/secrets/db_password")';
CREATE DATABASE ojs TEMPLATE template0;
REVOKE ALL ON DATABASE ojs FROM PUBLIC;
GRANT CONNECT ON DATABASE ojs TO ojs;
\connect ojs
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO ojs;
SQL
# postgres reads this synthetic init SQL after the official entrypoint drops root.
chmod 0444 "$work/pg/init.sql"
cat > "$work/compose.env" <<EOF
OJS_SECRET_DIR=$work/secrets
OJS_DB_NAME=ojs
OJS_DB_USER=ojs
OJS_HTTP_PORT=8080
OJS_INSTALL_ADMIN_USERNAME=fixtureadmin
OJS_INSTALL_ADMIN_EMAIL=fixture-admin@example.invalid
OJS_PHP_BASE=php-base
OJS_PHP_IMAGE=$php_image
OJS_NGINX_IMAGE=$nginx_image
EOF

step=compose-isolation
# Render the production model as data only. All app images are overridden.
# No Docker resources are created until the resolved model passes the scope check.
env -u OJS_SECRET_DIR -u OJS_DB_NAME -u OJS_DB_USER -u OJS_HTTP_PORT \
    -u OJS_INSTALL_ADMIN_USERNAME -u OJS_INSTALL_ADMIN_EMAIL -u OJS_PHP_BASE \
    -u OJS_PHP_IMAGE -u OJS_NGINX_IMAGE \
    docker compose --project-name "$project" --env-file "$work/compose.env" --profile tools \
    -f "$root/compose.yml" config --format json \
    | python3 "$root/validation/derive-compose.py" "$project" "$work/secrets" "$php_image" "$nginx_image" \
        > "$work/compose.json"
fixture_compose --profile tools config -q
pass 'Compose: loopback production binding; isolated fixture uses no published port or shared-network'

step=pg17-fixture
# Docker's create APIs are never pointed at the production names.
if docker network inspect "$dbnet" >/dev/null 2>&1 || docker network inspect "$edge" >/dev/null 2>&1 \
    || docker container inspect "$pg" >/dev/null 2>&1 || docker volume inspect "$pgvol" >/dev/null 2>&1; then
    fail 'Refusing pre-existing fixture resource names.'
fi
docker network create --internal --label "org.opencontainers.ojs.validation=$project" "$dbnet" >/dev/null
created_net=1
docker volume create --label "org.opencontainers.ojs.validation=$project" "$pgvol" >/dev/null
created_vol=1
docker run -d --name "$pg" --network "$dbnet" --network-alias postgres --network-alias wrong-postgres \
    --label "org.opencontainers.ojs.validation=$project" \
    --mount type=volume,src="$pgvol",dst=/var/lib/postgresql/data \
    --mount type=bind,src="$work/pg",dst=/fixture,readonly \
    --mount type=bind,src="$work/pg/init.sql",dst=/docker-entrypoint-initdb.d/01-ojs.sql,readonly \
    --env POSTGRES_USER=fixture_owner --env POSTGRES_PASSWORD_FILE=/fixture/owner-password \
    --env POSTGRES_DB=postgres --env POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
    --entrypoint bash "$pg_image" -euc '
        install -d -o postgres -g postgres -m 0700 /tmp/pg-fixture
        install -o postgres -g postgres -m 0600 /fixture/server.key /tmp/pg-fixture/server.key
        install -o postgres -g postgres -m 0644 /fixture/server.crt /tmp/pg-fixture/server.crt
        install -o postgres -g postgres -m 0644 /fixture/pg_hba.conf /tmp/pg-fixture/pg_hba.conf
        exec docker-entrypoint.sh postgres -c ssl=on \
            -c ssl_cert_file=/tmp/pg-fixture/server.crt \
            -c ssl_key_file=/tmp/pg-fixture/server.key \
            -c hba_file=/tmp/pg-fixture/pg_hba.conf
    ' >/dev/null
created_pg=1
compose_ready=1
dbquery() {
    docker exec --user postgres "$pg" psql -U fixture_owner -d ojs -XAtq -v ON_ERROR_STOP=1 -c "$1"
}
pg_ready=
for ((i=0; i<90; i++)); do
    if docker exec "$pg" pg_isready -q -h 127.0.0.1 -p 5432; then pg_ready=yes; break; fi
    sleep 1
done
[[ $pg_ready ]] || fail 'Disposable PostgreSQL did not open its private listener.'
[[ $(dbquery 'SELECT current_setting('\''server_version_num'\'')::int / 10000') == 17 ]] \
    || fail 'Unexpected fixture server major version.'
table_count_sql="SELECT count(*) FROM pg_tables WHERE schemaname = 'public'"
[[ $(dbquery "$table_count_sql") == 0 ]] || fail 'Synthetic schema unexpectedly nonempty.'
[[ $(dbquery "SELECT count(*) FROM pg_roles WHERE rolname='ojs' AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)") == 1 ]] \
    || fail 'Synthetic app DB role is overly privileged.'
pass 'PostgreSQL 17 isolated, empty synthetic schema, constrained role, TLS-only host rule'

step=reject-wrong-ca
# The file is valid PEM, but not the trust root for the fixture.
rc=0
fixture_compose --profile tools run --rm --no-deps install > "$work/wrong-ca.log" 2>&1 || rc=$?
[[ $rc != 0 ]] || fail 'Installer accepted a wrong CA.'
grep -Fq 'OJS: PostgreSQL connection or TLS verification failed.' "$work/wrong-ca.log" \
    || { safe_install_status "$work/wrong-ca.log"; fail "Wrong-CA failure was not the documented TLS path (exit $rc)."; }
[[ $(dbquery "$table_count_sql") == 0 ]] || fail 'TLS failure touched the synthetic schema.'
pass "Installer rejected wrong CA (exit $rc; schema unchanged)"

step=install
# Replace this fixture's mount source only; no permission changes outside /tmp.
rm -- "$work/secrets/db_ca.pem"
cp -- "$work/good-ca.crt" "$work/secrets/db_ca.pem"
chmod 0444 "$work/secrets/db_ca.pem"
if ! fixture_compose --profile tools run --rm --no-deps install > "$work/install.log" 2>&1; then
    if grep -Fq 'OJS: PostgreSQL connection or TLS verification failed.' "$work/install.log"; then
        fail 'Explicit synthetic install: PostgreSQL connection/TLS failure.'
    fi
    safe_install_status "$work/install.log"
    fail 'Explicit synthetic install failed (raw log suppressed).'
fi
tables=$(dbquery "$table_count_sql")
(( tables > 0 )) || fail 'Install produced no tables.'
[[ $(dbquery 'SELECT count(*) FROM site') == 1 ]] || fail 'Install did not create one site row.'
pass "CLI install created one site and $tables tables (no web listener involved)"

step=refuse-reinstall
rc=0
fixture_compose --profile tools run --rm --no-deps install > "$work/reinstall.log" 2>&1 || rc=$?
[[ $rc != 0 && $(dbquery "$table_count_sql") == "$tables" && $(dbquery 'SELECT count(*) FROM site') == 1 ]] \
    || fail 'Installer did not fail closed on an existing schema.'
pass "Reinstall refused (exit $rc), schema and site row unchanged"

step=boot
fixture_compose up -d --no-build --pull never --wait --wait-timeout 150 php nginx scheduler
pass 'Stack started; PHP-FPM and canonical Nginx health checks passed'

step=runtime-probe
fixture_compose exec -T php php /dev/stdin < "$root/validation/runtime-probe.php"
pass 'Read-only app, writable data, verified TLS app identity, non-TLS and wrong hostname rejected'

step=http-probe
docker run --rm -i --name "$project-probe" --label "org.opencontainers.ojs.validation=$project" \
    --network "$edge" --read-only --cap-drop ALL --security-opt no-new-privileges \
    --entrypoint php "$php_image" /dev/stdin < "$root/validation/http-probe.php"
pass 'HTTP host/path-info, static plugin assets, uploads and denied paths'

printf 'SMOKE_RESULT checks=%s status=passed\n' "$checks"
