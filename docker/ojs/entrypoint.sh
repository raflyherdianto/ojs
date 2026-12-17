#!/bin/sh
set -eu

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

fail() { printf '%s\n' "OJS: $1" >&2; exit 1; }

[ "$(id -u)" = 10001 ] && [ "$(id -g)" = 10001 ] || fail 'Expected runtime UID:GID 10001:10001.'
cd /var/www/ojs

mode=fpm
if [ "$#" -gt 0 ]; then
    mode=$1
    shift
fi
if [ "$mode" = php-fpm ] && [ "$#" -eq 1 ] && [ "$1" = -F ]; then
    mode=fpm
    shift
fi
[ "$#" -eq 0 ] || fail 'Unexpected entrypoint arguments.'

if [ "$mode" = health ]; then
    exec php -d display_errors=0 -d log_errors=0 /usr/local/lib/ojs/healthcheck.php
fi

# PKPContainer and PKPInstall do not forward SSL keys to the Laravel connector.
# Pin libpq before starting the preflight, installer, scheduler or FPM workers.
unset PGSERVICE PGSERVICEFILE PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGPASSWORD PGPASSFILE
unset PGOPTIONS PGSSLCERT PGSSLKEY PGSSLCERTMODE PGSSLNEGOTIATION PGREQUIRESSL
unset PGSSLCRL PGSSLCRLDIR PGSSLMINPROTOCOLVERSION PGSSLMAXPROTOCOLVERSION PGCHANNELBINDING
unset PGTARGETSESSIONATTRS PGLOADBALANCEHOSTS PGSSLKEYLOGFILE
case "$mode" in fpm|scheduler|install|bootstrap) ;; *) fail 'Expected fpm, scheduler, install, or health.' ;; esac
export PGGSSENCMODE=disable PGCONNECT_TIMEOUT=5

case "${OJS_DB_TRANSPORT-verify-full}" in
    verify-full)
        [ "${OJS_DB_HOST-postgres}" = postgres ] && [ "${OJS_DB_PORT-5432}" = 5432 ] \
            || fail 'verify-full requires postgres:5432.'
        case "${OJS_DB_CA_FILE-}" in ''|/run/secrets/ojs_db_ca) ;; *) fail 'Invalid PostgreSQL CA file selection.' ;; esac
        export PGSSLMODE=verify-full PGSSLROOTCERT=/run/secrets/ojs_db_ca
        ;;
    local-plaintext)
        [ "${OJS_DB_HOST-}" = global-postgres ] && [ "${OJS_DB_PORT-}" = 5432 ] \
            || fail 'local-plaintext requires explicit global-postgres:5432.'
        [ -z "${OJS_DB_CA_FILE-}" ] && [ -z "${PGSSLROOTCERT-}" ] && [ ! -e /run/secrets/ojs_db_ca ] && [ ! -L /run/secrets/ojs_db_ca ] \
            || fail 'local-plaintext must not configure or mount a PostgreSQL CA.'
        unset PGSSLROOTCERT
        export PGSSLMODE=disable
        ;;
    *) fail 'Invalid OJS_DB_TRANSPORT.' ;;
esac

case "$mode" in
    install|bootstrap)
        # FD 3 alone carries fixed status messages from our adapter. Do not
        # forward vendor stdout/stderr, which may contain installer details.
        exec php -d display_errors=0 -d log_errors=0 -d zend.exception_ignore_args=1 /usr/local/lib/ojs/setup.php "$mode" 3>&2 >/dev/null 2>&1
        ;;
    fpm)
        php -d display_errors=0 -d log_errors=0 -d zend.exception_ignore_args=1 /usr/local/lib/ojs/config.php
        exec php-fpm -F
        ;;
    scheduler)
        php -d display_errors=0 -d log_errors=0 -d zend.exception_ignore_args=1 /usr/local/lib/ojs/config.php
        exec php -d display_errors=0 -d zend.exception_ignore_args=1 /var/www/ojs/lib/pkp/tools/scheduler.php work
        ;;
esac
