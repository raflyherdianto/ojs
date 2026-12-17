# syntax=docker/dockerfile:1
# OJS 3.5.0-7 bundles libraries that do not declare PHP 8.5 support.
# Install modular PHP without SQLite. The deployment uses PostgreSQL.
ARG PHP_IMAGE=alpine:3.25
ARG OJS_PHP_BASE=php-base
ARG NGINX_IMAGE=alpine:3.25

FROM ${PHP_IMAGE} AS php-base
RUN set -eux; set -o pipefail; \
    apk upgrade --no-cache; \
    apk add --no-cache ca-certificates coreutils fcgi icu-data-full tzdata \
        php84 php84-fpm php84-pdo php84-pdo_pgsql php84-pgsql php84-pdo_mysql \
        php84-mysqli php84-bcmath php84-ctype php84-curl php84-dom php84-exif \
        php84-fileinfo php84-ftp php84-gd php84-iconv php84-intl php84-mbstring \
        php84-openssl php84-opcache php84-pcntl php84-phar php84-session php84-simplexml \
        php84-tokenizer php84-xml php84-xmlreader php84-xmlwriter php84-xsl php84-zip \
        php84-sodium php84-posix php84-sockets; \
    ln -sf /usr/bin/php84 /usr/bin/php; \
    ln -s /usr/sbin/php-fpm84 /usr/sbin/php-fpm; \
    if apk info -e sqlite-libs >/dev/null 2>&1; then exit 1; fi; \
    for tool in gcc g++ cc make autoconf re2c; do if command -v "$tool"; then exit 1; fi; done; \
    php -r '$m=["bcmath","ctype","curl","dom","exif","fileinfo","filter","ftp","gd","hash","iconv","intl","json","libxml","mbstring","mysqli","openssl","pcntl","pdo_mysql","pdo_pgsql","pgsql","session","SimpleXML","tokenizer","xml","xmlreader","xmlwriter","xsl","Zend OPcache","zip","zlib"]; foreach ($m as $s) if (!extension_loaded($s)) { fwrite(STDERR, "Missing PHP module: $s\n"); $missing=true; } exit(empty($missing) ? 0 : 1);'; \
    test -x /usr/bin/cgi-fcgi; test -x /usr/bin/timeout; \
    /usr/bin/timeout 2 sh -c "exit 0"; \
    addgroup -S -g 10001 ojs; \
    adduser -S -D -H -u 10001 -G ojs -h /nonexistent -s /sbin/nologin ojs
USER 10001:10001

# An explicit allowlist prevents root configuration from entering any layer.
# .dockerignore also keeps local configuration and runtime data out of the context.
FROM composer:2@sha256:872f2298b722b665f5f3e6d8589d77fdc37f509da946e6835e59d08b86d0f9d6 AS composer-bin
FROM ${OJS_PHP_BASE} AS security-deps
RUN set -eu; \
    if ! test -f /etc/alpine-release || ! test -x /usr/bin/cgi-fcgi || ! test -x /usr/bin/timeout || ! command -v php-fpm >/dev/null || ! php -r 'exit(PHP_MAJOR_VERSION === 8 && PHP_MINOR_VERSION === 4 && extension_loaded("pdo_pgsql") && extension_loaded("intl") ? 0 : 1);'; then \
        echo 'OJS_PHP_BASE must be a compatible OJS PHP 8.4 FPM Alpine base with required extensions and health binaries.' >&2; exit 1; \
    fi
WORKDIR /opt/patched
COPY --chown=10001:10001 docker/security/core.json core/composer.json
COPY --chown=10001:10001 lib/pkp/lib/vendor/ core/lib/vendor/
COPY --chown=10001:10001 plugins/paymethod/paypal/composer.json paypal/
COPY --chown=10001:10001 plugins/paymethod/paypal/vendor/ paypal/vendor/
COPY --chown=10001:10001 docker/security/core.lock core/composer.lock
COPY --chown=10001:10001 docker/security/paypal.lock paypal/composer.lock
USER 10001:10001
RUN --mount=type=bind,from=composer-bin,source=/usr/bin/composer,target=/tmp/composer,readonly \
    --mount=type=cache,target=/tmp/composer-cache,uid=10001,gid=10001,sharing=locked \
    set -eu; export COMPOSER_HOME=/tmp/composer-home COMPOSER_CACHE_DIR=/tmp/composer-cache; \
    for project in core paypal; do \
        php /tmp/composer --working-dir="$project" --no-plugins --no-scripts --no-interaction install --no-dev --prefer-dist --no-progress; \
        php /tmp/composer --working-dir="$project" --no-plugins --no-scripts check-platform-reqs --no-dev; \
    done

FROM ${NGINX_IMAGE} AS ojs-library
RUN --mount=type=bind,source=lib,target=/input-lib,readonly \
    --mount=type=bind,from=security-deps,source=/opt/patched/core,target=/core-patch,readonly \
    set -eux; mkdir -p /release/lib; cp -a /input-lib/. /release/lib/; \
    rm -rf /release/lib/pkp/lib/vendor; \
    cp -R /core-patch/lib/vendor /release/lib/pkp/lib/; \
    cp /core-patch/composer.json /release/lib/pkp/composer.json; \
    cp /core-patch/composer.lock /release/lib/pkp/composer.lock; \
    find /release -type d -exec chmod 0755 {} +; \
    find /release -type f -exec chmod 0644 {} +

FROM ${NGINX_IMAGE} AS ojs-release
WORKDIR /release
COPY api/ api/
COPY classes/ classes/
COPY controllers/ controllers/
COPY dbscripts/ dbscripts/
COPY docs/ docs/
COPY jobs/ jobs/
COPY js/ js/
COPY locale/ locale/
COPY pages/ pages/
COPY plugins/ plugins/
RUN --mount=type=bind,from=security-deps,source=/opt/patched/paypal,target=/paypal-patch,readonly \
    set -eu; rm -rf plugins/paymethod/paypal/vendor; \
    cp -R /paypal-patch/vendor plugins/paymethod/paypal/; \
    cp /paypal-patch/composer.lock plugins/paymethod/paypal/composer.lock
COPY public/index.html public/index.html
COPY registry/ registry/
COPY schemas/ schemas/
COPY styles/ styles/
COPY templates/ templates/
COPY tools/ tools/
COPY config.TEMPLATE.inc.php favicon.ico index.php README.md robots.txt SECURITY.md ./
RUN set -eux; \
    find /release -type d -exec chmod 0755 {} +; \
    find /release -type f -exec chmod 0644 {} +

# Select an already built, checked php-base by digest with OJS_PHP_BASE if needed.
FROM ${OJS_PHP_BASE} AS php
USER root
WORKDIR /var/www/ojs
COPY --from=ojs-library /release/lib/ lib/
COPY --from=ojs-release /release/ ./
COPY --chmod=0644 docker/php/php-fpm.conf /etc/php84/php-fpm.conf
COPY --chmod=0644 docker/php/ojs.ini /etc/php84/conf.d/99-ojs.ini
COPY --chmod=0755 docker/ojs/entrypoint.sh /usr/local/bin/ojs-entrypoint
RUN install -d -m 0755 /usr/local/lib/ojs
COPY --chmod=0644 docker/ojs/config.php docker/ojs/setup.php docker/ojs/healthcheck.php /usr/local/lib/ojs/
RUN set -eux; \
    test ! -e config.inc.php; \
    ln -s /run/ojs-config/config.inc.php config.inc.php; \
    install -d -o 10001 -g 10001 -m 0750 \
        /run/ojs-fpm /var/ojs/files public \
        cache cache/_db cache/t_cache cache/t_compile cache/t_config; \
    install -d -o 10001 -g 10001 -m 0700 /run/ojs-config; \
    test -f lib/pkp/lib/vendor/autoload.php; \
    test -f js/pkp.min.js; \
    test -f styles/build.css
USER 10001:10001
RUN --mount=type=bind,source=validation/php-constraints.php,target=/tmp/php-constraints.php,readonly \
    php /tmp/php-constraints.php /var/www/ojs \
    && php -r 'require "/var/www/ojs/lib/pkp/lib/vendor/composer/platform_check.php";' \
    && php-fpm -t
STOPSIGNAL SIGQUIT
ENTRYPOINT ["/usr/local/bin/ojs-entrypoint"]
CMD ["fpm"]

# Keep edge assets separate: PHP implementation files never enter an edge image layer.
FROM ${NGINX_IMAGE} AS nginx-library-assets
WORKDIR /assets
COPY --from=ojs-library /release/lib/pkp/js/ lib/pkp/js/
COPY --from=ojs-library /release/lib/pkp/styles/ lib/pkp/styles/
COPY --from=ojs-library /release/lib/pkp/plugins/ lib/pkp/plugins/
COPY --from=ojs-library /release/lib/pkp/templates/images/ lib/pkp/templates/images/
COPY --from=ojs-library /release/lib/pkp/xml/oai2.xsl lib/pkp/xml/oai2.xsl
COPY --from=ojs-library /release/lib/pkp/lib/pdfobject/pdfobject.js lib/pkp/lib/pdfobject/pdfobject.js
COPY --from=ojs-library /release/lib/pkp/lib/vendor/tinymce/tinymce/ lib/pkp/lib/vendor/tinymce/tinymce/
COPY --from=ojs-library /release/lib/pkp/lib/vendor/moxiecode/plupload/ lib/pkp/lib/vendor/moxiecode/plupload/
RUN find /assets -type f -iname '*.php' -delete

FROM ${NGINX_IMAGE} AS nginx-release-assets
WORKDIR /assets
COPY --from=ojs-release /release/favicon.ico /release/robots.txt ./
COPY --from=ojs-release /release/js/ js/
COPY --from=ojs-release /release/styles/ styles/
COPY --from=ojs-release /release/plugins/ plugins/
COPY --from=ojs-release /release/public/ public/
COPY --from=ojs-release /release/templates/images/ templates/images/
RUN find /assets -type f -iname '*.php' -delete

FROM ${NGINX_IMAGE} AS nginx
USER root
WORKDIR /var/www/ojs
RUN set -eux; \
    test -f /etc/alpine-release || { echo 'NGINX_IMAGE must be an Alpine base.' >&2; exit 1; }; \
    apk upgrade --no-cache; \
    apk add --no-cache curl nginx coreutils; \
    command -v curl; \
    addgroup -S -g 10001 ojs; \
    adduser -S -D -H -u 10001 -G ojs -h /nonexistent -s /sbin/nologin ojs; \
    find /var/www/ojs -type d -exec chmod 0755 {} +; \
    find /var/www/ojs -type f -exec chmod 0644 {} +
COPY --from=nginx-library-assets /assets/ ./
COPY --from=nginx-release-assets /assets/ ./
COPY --chmod=0644 docker/nginx/nginx.conf /etc/nginx/nginx.conf
RUN test -z "$(find /var/www/ojs -type f -iname '*.php' -print -quit)" && install -d -o 10001 -g 10001 -m 0750 /run/ojs-fpm public
USER 10001:10001
EXPOSE 8080
STOPSIGNAL SIGQUIT
# No stock entrypoint: the runtime configuration and code are read-only.
ENTRYPOINT []
CMD ["nginx", "-g", "daemon off;"]
