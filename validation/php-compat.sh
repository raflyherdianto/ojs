#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
image=${1:-php:8.4-cli-trixie}
if (( $# > 1 )) || [[ $image != php:* && $image != docker.io/library/php:* ]]; then
    printf 'Usage: %s [official-php-tag-or-tag@digest]\n' "$0" >&2
    exit 2
fi

# Mount only the compatibility script, Composer manifests, and Semver code.
# Never mount the application checkout or config.inc.php for this check.
exec docker run --rm --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges \
    --mount type=bind,src="$root/validation/php-constraints.php",dst=/src/validation/php-constraints.php,readonly \
    --mount type=bind,src="$root/lib/pkp/lib/vendor/composer/installed.json",dst=/src/lib/pkp/lib/vendor/composer/installed.json,readonly \
    --mount type=bind,src="$root/lib/pkp/lib/vendor/composer/semver",dst=/src/lib/pkp/lib/vendor/composer/semver,readonly \
    --mount type=bind,src="$root/plugins/generic/citationStyleLanguage/lib/vendor/composer/installed.json",dst=/src/plugins/generic/citationStyleLanguage/lib/vendor/composer/installed.json,readonly \
    --mount type=bind,src="$root/plugins/paymethod/paypal/vendor/composer/installed.json",dst=/src/plugins/paymethod/paypal/vendor/composer/installed.json,readonly \
    --entrypoint php "$image" /src/validation/php-constraints.php /src
