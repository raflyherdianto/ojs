#!/usr/bin/env bash
# Local helper used by the ARM64 workflow; it never runs a deploy command.
set -euo pipefail

digest_re='^sha256:[a-f0-9]{64}$'

remote_digest() {
    docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' |
        jq -er '.digest | select(test("^sha256:[a-f0-9]{64}$"))'
}

pin() {
    local ref="$1" digest
    digest="$(remote_digest "$ref")"
    printf '%s@%s\n' "$ref" "$digest"
}

guard_context() {
    local path denied=0 tracked
    tracked="$(mktemp)"
    git ls-files -z > "$tracked"
    while IFS= read -r -d '' path; do
        case "$path" in
            .env.example|public/index.html|lib/pkp/lib/vendor/composer/ca-bundle/res/cacert.pem) continue ;;
        esac
        case "/$path" in
            */.env|*/.env.*|*/.env-*|*/config.inc.php|*/cypress.travis.env.json|*/auth.json|*/.npmrc|*/.netrc|*/.htpasswd|*/.git-credentials|*/.ssh/*|*/.aws/*|*/id_rsa|*/id_ed25519|*/id_ecdsa|*.key|*.p12|*.pfx|*.jks|*.pem|*/secrets/*|/cache/*|/public/*|/files/*|/private/*|/runtime/*|/data/*|/backups/*|/uploads/*|/ojs-files/*|/db-data/*|/pgdata/*|/postgres-data/*|/tmp/*|*.dump|*.sql.gz|*.sql.zst)
                denied=$((denied + 1))
                ;;
        esac
    done < "$tracked"
    rm -f -- "$tracked"
    if ((denied > 0)); then
        echo "::error::$denied tracked path(s) match excluded runtime/private patterns. Remove them from version control before publishing." >&2
        return 1
    fi
    local required
    for required in Dockerfile config.TEMPLATE.inc.php lib/pkp/lib/vendor/autoload.php \
        validation/php-compat.sh validation/php-constraints.php validation/smoke.sh; do
        if [[ ! -f "$required" ]]; then
            echo "::error::Required source or validation file is missing: $required" >&2
            return 1
        fi
    done
}

bundle_dir() {
    printf '%s/ojs-candidates\n' "${RUNNER_TEMP:?}"
}

prepare() {
    local php_ref nginx_ref base_key base_tag base_digest base_source
    php_ref="$(pin "${PHP_UPSTREAM:?}")"
    nginx_ref="$(pin "${NGINX_UPSTREAM:?}")"
    base_key="$(
        {
            printf '%s\n' 'ojs-php-base-v1' 'linux/arm64' "$php_ref"
            sha256sum Dockerfile
            find docker/php -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
        } | sha256sum | cut -d ' ' -f 1
    )"
    base_tag="${BASE_PACKAGE:?}:cache-$base_key"
    base_source=php-base
    # No writes to GHCR in this phase. If no readable matching image exists,
    # build from the pinned upstream and the same Dockerfile inputs.
    if base_digest="$(remote_digest "$base_tag" 2>"$RUNNER_TEMP/ojs-base-lookup.log")"; then
        base_source="${BASE_PACKAGE}@${base_digest}"
        skopeo copy --preserve-digests "docker://$base_source" "oci-archive:$(bundle_dir)/base.tar"
        test "$(archive_digest "$(bundle_dir)/base.tar")" = "$base_digest"
        printf 'Reused PHP base by digest: %s\n' "$base_source"
    else
        echo 'Matching GHCR base not readable; using native BuildKit cache/build.'
    fi
    {
        printf 'php_ref=%s\n' "$php_ref"
        printf 'nginx_ref=%s\n' "$nginx_ref"
        printf 'base_key=%s\n' "$base_key"
        printf 'base_source=%s\n' "$base_source"
    } >> "${GITHUB_OUTPUT:?}"
}

archive_digest() {
    local archive="$1" digest got
    digest="$(
        tar -xOf "$archive" index.json |
            jq -er '.manifests | select(length == 1) | .[0] | select(.mediaType == "application/vnd.oci.image.manifest.v1+json") | .digest | select(test("^sha256:[a-f0-9]{64}$"))'
    )"
    got="$(tar -xOf "$archive" "blobs/sha256/${digest#sha256:}" | sha256sum | cut -d ' ' -f 1)"
    test "$digest" = "sha256:$got"
    printf '%s\n' "$digest"
}

archive_config() {
    local archive="$1" digest="$2"
    [[ "$digest" =~ $digest_re ]]
    tar -xOf "$archive" "blobs/sha256/${digest#sha256:}" |
        jq -er '.config.digest | select(test("^sha256:[a-f0-9]{64}$"))'
}

assert_loaded_config() {
    local image="$1" expected="$2" image_id config_path config_hash
    [[ "$expected" =~ $digest_re ]] || return 1
    image_id="$(docker image inspect --format '{{.Id}}' "$image")" || return 1
    if [[ "$image_id" == "$expected" ]]; then
        return 0
    fi

    # The containerd image store can expose an index/manifest ID rather than
    # the legacy config digest. Trust only the single config named by Docker's
    # own export, with an exact digest-shaped path. pipefail covers all tools.
    if ! config_path="$(
        docker image save "$image" |
            tar -xOf - manifest.json |
            jq -ser '
                select(length == 1) | .[0] | arrays | select(length == 1) |
                .[0] | objects | .Config | strings |
                select(test("\\A(blobs/sha256/[0-9a-f]{64}|[0-9a-f]{64}[.]json)\\z"))
            '
    )"; then
        echo "Cannot verify Docker config digest for $image." >&2
        return 1
    fi
    config_hash="${config_path#blobs/sha256/}"
    config_hash="${config_hash%.json}"
    [[ "$config_hash" =~ ^[a-f0-9]{64}$ && "sha256:$config_hash" == "$expected" ]]
}

candidate_ref() {
    printf 'ojs-test-%s:%s\n' "$1" "${GITHUB_SHA:?}"
}

load_candidates() {
    local dir image archive digest config name
    dir="$(bundle_dir)"
    [[ "${GITHUB_SHA:?}" =~ ^[a-f0-9]{40}$ ]]
    [[ "${BASE_KEY:?}" =~ ^[a-f0-9]{64}$ ]]
    for image in base php nginx; do
        archive="$dir/$image.tar"
        digest="$(archive_digest "$archive")"
        config="$(archive_config "$archive" "$digest")"
        name="$(candidate_ref "$image")"
        # Docker consumes the OCI layers/config with no registry involved.
        # Confirm the resulting native image has the exact tested config ID.
        skopeo copy "oci-archive:$archive" "docker-daemon:$name"
        assert_loaded_config "$name" "$config"
        test "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$name")" = 'linux/arm64'
        test "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.source"}}' "$name")" = "$SOURCE_URL"
        if [[ "$image" == base ]]; then
            test "$(docker image inspect --format '{{index .Config.Labels "io.ojs.base-key"}}' "$name")" = "$BASE_KEY"
        else
            test "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$name")" = "$GITHUB_SHA"
        fi
        printf '%s %s %s\n' "$image" "$digest" "$config"
    done
    jq -n --arg commit "$GITHUB_SHA" --arg base_key "$BASE_KEY" \
        --arg base "$(archive_digest "$dir/base.tar")" \
        --arg php "$(archive_digest "$dir/php.tar")" --arg nginx "$(archive_digest "$dir/nginx.tar")" \
        '{commit: $commit, base_key: $base_key, digests: {base: $base, php: $php, nginx: $nginx}}' > "$dir/release.json"
}

scan() {
    local dir image name digest expected config report work url sha failed=0
    dir="$(bundle_dir)"
    work="$(mktemp -d "$RUNNER_TEMP/ojs-scan.XXXXXXXX")"
    # Signed, immutable Trivy release; SHA-256 shown for the Linux ARM64 tar asset.
    url='https://github.com/aquasecurity/trivy/releases/download/v0.77.0/trivy_0.77.0_Linux-ARM64.tar.gz'
    sha='fd74c0251b136a68532f1cdbe38c3a52c2da1b4f11b0b81f643babfbc36ca595'
    curl --proto '=https' --retry 3 --fail --silent --show-error --location "$url" -o "$work/trivy.tgz"
    printf '%s  %s\n' "$sha" "$work/trivy.tgz" | sha256sum -c -
    tar -xzf "$work/trivy.tgz" -C "$work" trivy
    # Keep reports containing possible secret-matching snippets off stdout and out of release artifacts.
    cd "$work"
    for image in base php nginx; do
        name="$(candidate_ref "$image")"
        digest="$(archive_digest "$dir/$image.tar")"
        expected="$(jq -er --arg image "$image" '.digests[$image]' "$dir/release.json")"
        test "$digest" = "$expected"
        config="$(archive_config "$dir/$image.tar" "$digest")"
        assert_loaded_config "$name" "$config"
        report="$work/$image.json"
        if "$work/trivy" --cache-dir "$work/cache" image --image-src docker \
            --scanners vuln,secret --severity HIGH,CRITICAL --exit-code 1 --ignorefile /dev/null \
            --no-progress --timeout 15m --format json --output "$report" "$name"; then
            printf 'Trivy gate passed: %s %s\n' "$image" "$digest"
        else
            echo "::error::Trivy scan did not pass for $image; publication blocked." >&2
            failed=1
        fi
        # Never print secret values, source excerpts or arbitrary titles.
        if [[ -s "$report" ]]; then
            jq -r --arg image "$image" '
                [.Results[]? | .Vulnerabilities[]?] as $v |
                [$image, ($v|length), ([$v[] | select(.Severity=="CRITICAL")]|length),
                 ([$v[] | select((.FixedVersion // "") != "")]|length),
                 ([.Results[]? | .Secrets[]?]|length)] | @tsv
            ' "$report" | tee -a "$work/counts.tsv"
            jq -r --arg image "$image" '
                .Results[]? | .Vulnerabilities[]? |
                [$image, .Severity, .PkgName, .InstalledVersion, .FixedVersion, .VulnerabilityID] | @tsv
            ' "$report" | LC_ALL=C sort -u | sed 's/^/finding: /'
        else
            failed=1
        fi
    done
    if [[ -s "$work/counts.tsv" ]]; then
        {
            echo '### Trivy · linux/arm64'
            echo '| Image | High + critical | Critical | Fix available | Secrets |'
            echo '|---|---:|---:|---:|---:|'
            awk -F '\t' '{print "|",$1,"|",$2,"|",$3,"|",$4,"|",$5,"|"}' "$work/counts.tsv"
        } >> "$GITHUB_STEP_SUMMARY"
    fi
    if (( failed )); then return 1; fi
    (cd "$dir" && sha256sum base.tar php.tar nginx.tar release.json > SHA256SUMS)
}

publish_allowed() {
    [[ "${GITHUB_REPOSITORY:-}" == 'raflyherdianto/ojs' &&
       "${GITHUB_REF:-}" == 'refs/heads/main' ]] || return 1
    case "${GITHUB_EVENT_NAME:-}" in
        push) [[ "${OJS_PUBLISH_ON_MAIN:-}" == 'true' ]] ;;
        workflow_dispatch) [[ "${OJS_MANUAL_PUBLISH:-}" == 'true' ]] ;;
        *) return 1 ;;
    esac
}

release_gate() {
    local enabled=false
    if publish_allowed; then enabled=true; fi
    printf 'enabled=%s\n' "$enabled" >> "${GITHUB_OUTPUT:?}"
}

publish() {
    local dir key commit target image archive expected found err i
    local -a tags archives expected_digests exists
    dir="$(bundle_dir)"
    if ! publish_allowed; then
        echo 'This repository, ref, event or opt-in is not eligible for promotion.' >&2
        return 1
    fi
    [[ "${GITHUB_SHA:?}" =~ ^[a-f0-9]{40}$ ]]
    # Fail closed if the inter-job artifact is incomplete or altered.
    (
        cd "$dir"
        test "$(wc -l < SHA256SUMS)" -eq 4
        for archive in base.tar php.tar nginx.tar release.json; do
            expected="$(awk -v f="$archive" '$2 == f { print $1 }' SHA256SUMS)"
            [[ "$expected" =~ ^[a-f0-9]{64}$ ]]
            printf '%s  %s\n' "$expected" "$archive" | sha256sum -c -
        done
    )
    commit="$(jq -er '.commit' "$dir/release.json")"
    key="$(jq -er '.base_key' "$dir/release.json")"
    [[ "$commit" == "$GITHUB_SHA" && "$key" =~ ^[a-f0-9]{64}$ ]]
    tags=("$BASE_PACKAGE:cache-$key" "$BASE_PACKAGE:sha-$commit" "$PHP_PACKAGE:sha-$commit" "$NGINX_PACKAGE:sha-$commit")
    archives=(base base php nginx)
    # Preflight every reference before sending a new manifest. Never rewrite a
    # SHA/cache tag that identifies a different manifest, including on re-runs.
    for i in "${!tags[@]}"; do
        target="${tags[$i]}"
        image="${archives[$i]}"
        archive="$dir/$image.tar"
        expected="$(jq -er --arg image "$image" '.digests[$image]' "$dir/release.json")"
        test "$expected" = "$(archive_digest "$archive")"
        expected_digests[i]="$expected"
        err="$RUNNER_TEMP/ojs-publish-probe.log"
        if found="$(remote_digest "$target" 2>"$err")"; then
            if [[ "$found" != "$expected" ]]; then
                echo "::error::$target already exists with another digest; refused to overwrite." >&2
                return 1
            fi
            exists[i]=yes
        elif grep -Eiq 'manifest unknown|name unknown|: not found' "$err"; then
            exists[i]=no
        else
            echo "::error::Cannot confirm whether $target exists. Check GHCR access; nothing will be overwritten." >&2
            return 1
        fi
    done
    for i in "${!tags[@]}"; do
        target="${tags[$i]}"
        archive="$dir/${archives[$i]}.tar"
        expected="${expected_digests[$i]}"
        if [[ "${exists[$i]}" == no ]]; then
            skopeo copy --preserve-digests --digestfile "$RUNNER_TEMP/ojs-published.digest" \
                "oci-archive:$archive" "docker://$target"
            test "$(cat "$RUNNER_TEMP/ojs-published.digest")" = "$expected"
        fi
        test "$(remote_digest "$target")" = "$expected"
        if [[ "${archives[$i]}" != base ]]; then
            docker pull --platform linux/arm64 "${target%:*}@$expected"
            test "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${target%:*}@$expected")" = linux/arm64
        fi
    done
    {
        printf '## OCI digests (linux/arm64), commit %s\n\n' "$commit"
        for i in "${!tags[@]}"; do
            printf -- '- %s → %s@%s\n' "${tags[$i]}" "${tags[$i]%:*}" "${expected_digests[$i]}"
        done
    } >> "${GITHUB_STEP_SUMMARY:?}"
}

case "${1:-}" in
    pin) pin "${2:?Specify upstream image ref}" ;;
    guard-context) guard_context ;;
    prepare) prepare ;;
    load-candidates) load_candidates ;;
    scan) scan ;;
    release-gate) release_gate ;;
    publish) publish ;;
    *) echo 'Usage: ojs-containers.sh {pin|guard-context|prepare|load-candidates|scan|release-gate|publish}' >&2; exit 2 ;;
esac
