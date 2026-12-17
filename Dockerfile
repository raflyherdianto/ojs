# syntax=docker/dockerfile:1
# OJS 3.5.0-7 bundles libraries that do not declare PHP 8.5 support.
# Build php-base with PHP_IMAGE=php:8.5-fpm-trixie for compatibility checks only.
ARG PHP_IMAGE=php:8.4-fpm-trixie
ARG OJS_PHP_BASE=php-base
ARG NGINX_IMAGE=nginx:stable-trixie

# Nothing from the OJS release is required in this reusable extensions layer.
FROM ${PHP_IMAGE} AS php-base
RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    saved_manual="$(apt-mark showmanual)"; \
    runtime_deps='libfcgi-bin libfreetype6 libicu76 libjpeg62-turbo libpng16-16t64 libpq5 libwebp7 libxslt1.1 libzip5'; \
    build_deps='libfreetype-dev libicu-dev libjpeg62-turbo-dev libpng-dev libpq-dev libssl-dev libwebp-dev libxslt1-dev libzip-dev'; \
    apt-get update; \
    apt-get upgrade -y --with-new-pkgs; \
    apt-get install -y --no-install-recommends $runtime_deps $build_deps; \
    docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp; \
    extensions='bcmath exif gd intl mysqli pcntl pdo_mysql pdo_pgsql pgsql xsl zip'; \
    if ! php -r 'exit(extension_loaded("ftp") ? 0 : 1);'; then extensions="$extensions ftp"; fi; \
    docker-php-ext-install -j "$(nproc)" $extensions; \
    set -- $PHPIZE_DEPS $build_deps linux-libc-dev libc6-dev; \
    build_only="$*"; \
    apt-mark auto '.*' >/dev/null; \
    keep=''; \
    for pkg in $saved_manual; do case " $build_only " in *" ${pkg%%:*} "*) continue;; esac; keep="$keep $pkg"; done; \
    apt-mark manual $keep $runtime_deps >/dev/null; \
    ext_dir="$(php -r 'echo ini_get("extension_dir");')"; \
    linked="$(ldd "$(command -v php)" "$(command -v php-fpm)" "$(command -v cgi-fcgi)" "$(command -v timeout)" "$ext_dir"/*.so)"; \
    if printf '%s\n' "$linked" | grep -F 'not found'; then exit 1; fi; \
    so_paths="$(printf '%s\n' "$linked" | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | sort -u)"; \
    owners=''; \
    for so in $so_paths; do \
        owned="$(dpkg-query -S "*${so#/usr}")"; \
        matched="$(printf '%s\n' "$owned" | awk -F ': ' '$1 ~ /^[a-z0-9][a-z0-9+.-]+(:[a-z0-9][a-z0-9-]*)?(, [a-z0-9][a-z0-9+.-]+(:[a-z0-9][a-z0-9-]*)?)*$/ { gsub(/, /, " ", $1); print $1 }')"; \
        test -n "$matched" || { printf 'No installed package owner for %s\n' "$so" >&2; exit 1; }; \
        for pkg in $matched; do test "$(dpkg-query -W -f='${db:Status-Status}' "$pkg")" = installed; done; \
        owners="$owners $matched"; \
    done; \
    apt-mark manual $owners >/dev/null; \
    apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
    for tool in gcc g++ cc make autoconf re2c; do if command -v "$tool"; then exit 1; fi; done; \
    if dpkg-query -W -f='${db:Status-Status}\n' linux-libc-dev 2>/dev/null | grep -qx installed; then exit 1; fi; \
    linked="$(ldd "$(command -v php)" "$(command -v php-fpm)" "$(command -v cgi-fcgi)" "$(command -v timeout)" "$ext_dir"/*.so)"; \
    if printf '%s\n' "$linked" | grep -F 'not found'; then exit 1; fi; \
    rm -rf /var/lib/apt/lists/*; \
    php -r '$m=["bcmath","ctype","curl","dom","exif","fileinfo","filter","ftp","gd","hash","iconv","intl","json","libxml","mbstring","mysqli","openssl","pcntl","pdo_mysql","pdo_pgsql","pgsql","session","SimpleXML","tokenizer","xml","xmlreader","xmlwriter","xsl","Zend OPcache","zip","zlib"]; foreach ($m as $s) if (!extension_loaded($s)) { fwrite(STDERR, "Missing PHP module: $s\n"); $missing=true; } exit(empty($missing) ? 0 : 1);'; \
    command -v cgi-fcgi; \
    command -v timeout; \
    groupadd --gid 10001 ojs; \
    useradd --uid 10001 --gid 10001 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin ojs
USER 10001:10001

# An explicit allowlist prevents root configuration from entering any layer.
# .dockerignore also keeps local configuration and runtime data out of the context.
FROM composer:2@sha256:872f2298b722b665f5f3e6d8589d77fdc37f509da946e6835e59d08b86d0f9d6 AS composer-bin
FROM ${OJS_PHP_BASE} AS security-deps
WORKDIR /opt/patched
COPY --chown=10001:10001 lib/pkp/composer.json core/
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
COPY --chmod=0644 docker/php/php-fpm.conf /usr/local/etc/php-fpm.conf
COPY --chmod=0644 docker/php/ojs.ini /usr/local/etc/php/conf.d/90-ojs.ini
COPY --chmod=0755 docker/ojs/entrypoint.sh /usr/local/bin/ojs-entrypoint
RUN install -d -m 0755 /usr/local/lib/ojs
COPY --chmod=0644 docker/ojs/config.php docker/ojs/setup.php docker/ojs/healthcheck.php /usr/local/lib/ojs/
RUN set -eux; \
    cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"; \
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
    export DEBIAN_FRONTEND=noninteractive; \
    apt-get update; \
    apt-get upgrade -y --with-new-pkgs; \
    apt-get install -y --no-install-recommends curl; \
    command -v curl; \
    rm -rf /var/lib/apt/lists/*; \
    groupadd --gid 10001 ojs; \
    useradd --uid 10001 --gid 10001 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin ojs; \
    find /var/www/ojs -type d -exec chmod 0755 {} +; \
    find /var/www/ojs -type f -exec chmod 0644 {} +;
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
