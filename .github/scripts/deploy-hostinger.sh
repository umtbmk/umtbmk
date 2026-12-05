#!/usr/bin/env bash
set -euo pipefail

verify_build() {
    node - "$1" <<'NODE'
const { readFileSync, statSync } = require('node:fs');
const root = process.argv[2];
const manifest = JSON.parse(readFileSync(`${root}/manifest.json`, 'utf8'));
for (const [key, extension] of [['resources/js/app.tsx', '.js'], ['resources/css/app.css', '.css']]) {
    if (!manifest[key]?.isEntry || !manifest[key].file.endsWith(extension)) {
        throw new Error(`Invalid Vite entry: ${key}`);
    }
}
for (const { file, css = [], assets = [], imports = [], dynamicImports = [] } of Object.values(manifest)) {
    for (const asset of [file, ...css, ...assets]) {
        if (!/^assets\/([A-Za-z0-9_-]+\/)*[A-Za-z0-9_.-]+$/.test(asset) ||
            !statSync(`${root}/${asset}`).isFile()) throw new Error(`Invalid asset: ${asset}`);
    }
    for (const key of [...imports, ...dynamicImports]) {
        if (!Object.hasOwn(manifest, key)) throw new Error(`Missing Vite import: ${key}`);
    }
}
NODE
}

prepare_payload() {
    mkdir -p "$1/app"
    git archive HEAD app artisan bootstrap composer.json composer.lock config database lang public resources routes |
        tar -x -C "$1/app"
    # Root public files are managed by Hostinger. Only the build pointer will follow releases.
}

preview_transfers() {
    local payload=$1 build=$2 app=$3 public=$4 target
    for target in "$app/public/build" "$public/build"; do
        rsync -azn --no-perms --omit-dir-times --exclude='/manifest.json' "$build/" "$target/"
        rsync -acn --no-perms "$build/manifest.json" "$target/manifest.json"
    done
    rsync -azn --no-perms --omit-dir-times "$payload/app/" "$app/"
}

verify_manifests() {
    local expected=$1 application=$2 public=$3
    cmp -s "$expected/manifest.json" "$application/manifest.json" &&
        cmp -s "$expected/manifest.json" "$public/manifest.json" || {
            echo 'Vite manifest mismatch.' >&2
            return 1
        }
    verify_build "$application" && verify_build "$public"
}

validate_target_platform() {
    UMT_TARGET_PLATFORM="$1" php <<'PHP'
<?php
require 'vendor/autoload.php';

use Composer\Semver\Semver;

$platform = json_decode(getenv('UMT_TARGET_PLATFORM'), true, 512, JSON_THROW_ON_ERROR);
$lock = json_decode(file_get_contents('composer.lock'), true, 512, JSON_THROW_ON_ERROR);
$production = $lock['packages'];
$production[] = ['name' => 'Laravel application', 'require' => $lock['platform'] + [
    'ext-intl' => '*', 'ext-gd' => '*', 'ext-pdo_mysql' => '*', 'ext-zip' => '*',
]];
foreach ($production as $package) {
    foreach ($package['require'] ?? [] as $name => $constraint) {
        if (!preg_match('/^(php(?:-|$)|ext-|lib-|composer(?:-|$))/', $name)) {
            continue;
        }
        $version = $platform[$name] ?? null;
        if ($version === null || ($constraint !== '*' && !Semver::satisfies($version, $constraint))) {
            fwrite(STDERR, "Target platform does not satisfy {$name} {$constraint} for {$package['name']}.\n");
            exit(1);
        }
    }
}
PHP
}

hostinger_dry_run() {
    local public_path=${HOSTINGER_PUBLIC_PATH:?} app_path="$HOSTINGER_PUBLIC_PATH/laravel_app"
    local path platform required_kb app_dir status probe manifest_hashes expected_hash site_url
    site_url=${HOSTINGER_SITE_URL:-https://umtbmk.ma}
    check_site_url "$site_url"
    for path in "$app_path" "$public_path"; do
        if [[ ! "$path" =~ ^(/[a-zA-Z0-9_.-]+)+$ || "$path/" == */../* || "$path/" == */./* ]]; then
            echo 'Hostinger paths must be absolute, with no dot segments or trailing slash.' >&2
            return 1
        fi
    done
    if [[ "$app_path" != "$public_path/"* ]]; then
        echo 'Expected the Laravel application below the webroot.' >&2
        return 1
    fi

    verify_build public/build
    prepare_payload "$work_dir"
    # Charge each destination for the entire incoming payload, twice the Vite build, and a safety reserve.
    required_kb=$(du -sk "$work_dir/app" vendor public/build |
        awk 'NR == 3 { total += $1 } { total += $1 } END { print total + 65536 }')
    platform=$(ssh hostinger-deploy bash -se -- "$app_path" "$public_path" "$required_kb" <<'REMOTE'
set -o pipefail
fail() { printf 'Hostinger preflight: %s\n' "$1" >&2; exit 1; }
app=$(cd "$1" && pwd -P) || fail 'Cannot access the application.'
public=$(cd "$2" && pwd -P) || fail 'Cannot access the webroot.'
[[ "$app" == "$public/"* || "$app" == "${public%/*}/.umt-deploy/releases/"* ]] ||
    fail 'Application does not resolve to a supported location.'
[[ -s "$app/.env" && -s "$app/.htaccess" && -f "$app/vendor/autoload.php" && -f "$app/artisan" ]] ||
    fail 'Existing Laravel installation, vendor, or deny-all configuration is missing.'
[[ -f "$public/index.php" && -f "$public/.htaccess" ]] || fail 'Custom webroot files are missing.'
[[ ! -e "$app/public/hot" && ! -e "$public/hot" ]] || fail 'A Vite hot file is present.'
for target in "$app" "$public" "$app/public/build" "$public/build" "$app/bootstrap/cache"; do
    [[ -d "$target" && -w "$target" ]] || fail 'A destination is missing, linked or unwritable.'
    available=$(df -Pk "$target" | awk 'NR == 2 { print $4 }')
    [[ "$available" =~ ^[0-9]+$ ]] && (( available >= $3 )) || fail 'Insufficient free disk space for staging.'
done
command -v rsync >/dev/null && command -v composer >/dev/null || fail 'SSH requires rsync and Composer.'
php -r 'exit(PHP_VERSION_ID >= 80300 && function_exists("imagewebp") ? 0 : 1);' ||
    fail 'SSH requires PHP 8.3 or later and GD with WebP support.'
# Inspect the actual CLI platform independently of the site's Composer configuration.
cd /
COMPOSER_CACHE_DIR=/dev/null COMPOSER_DISABLE_NETWORK=1 COMPOSER_NO_INTERACTION=1 \
    composer --no-plugins --no-scripts show --platform --format=json |
    php -r '
        $data = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
        foreach ($data["platform"] as $package) {
            $versions[$package["name"]] = $package["version"];
        }
        echo json_encode($versions, JSON_THROW_ON_ERROR);
    '
REMOTE
)
    validate_target_platform "$platform"

    # Confirm the public vhost is healthy, then require denials without following redirects or saving response bodies.
    status=$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$site_url/fr")
    [[ "$status" == 200 ]] || { echo 'Public control page did not return HTTP 200.' >&2; return 1; }
    app_dir=${app_path#"$public_path/"}
    for probe in .env .git/HEAD composer.json vendor/composer/installed.json storage; do
        status=$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$site_url/$app_dir/$probe")
        case "$status" in
            403|404) ;;
            *) printf 'Sensitive-path probe failed for %s (HTTP %s).\n' "$probe" "$status" >&2; return 1 ;;
        esac
    done

    preview_transfers "$work_dir" public/build "hostinger-deploy:$app_path" "hostinger-deploy:$public_path"
    manifest_hashes=$(ssh hostinger-deploy bash -se -- "$app_path" "$public_path" <<'REMOTE'
set -o pipefail
for manifest in "$1/public/build/manifest.json" "$2/build/manifest.json"; do
    sha256sum < "$manifest" | awk '{print $1}'
done
REMOTE
)
    # Compare the already-live baseline. The candidate remains on the runner.
    expected_hash=${manifest_hashes%%$'\n'*}
    if [[ ! "$expected_hash" =~ ^[0-9a-f]{64}$ || "$manifest_hashes" != "$expected_hash"$'\n'"$expected_hash" ]]; then
        echo 'Existing application and webroot manifest hashes differ or are unavailable.' >&2
        return 1
    fi
    echo 'result=Read-only checks passed, including asset and manifest transfer previews. No publishing was performed.' >> "$GITHUB_OUTPUT"
}

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

check_path() {
    [[ "$1" =~ ^(/[A-Za-z0-9_.-]+)+$ && "$1/" != */../* && "$1/" != */./* ]] ||
        fail 'Expected an absolute deployment path without dot segments.'
}

check_id() {
    [[ "$1" =~ ^[0-9a-f]{40}-[0-9]+-[0-9]+$ ]] || fail 'Invalid deployment ID.'
}

check_site_url() {
    [[ "$1" =~ ^https://[A-Za-z0-9]+([.-][A-Za-z0-9]+)+$ ]] ||
        fail 'Expected an HTTPS site origin with no port, path or query.'
}

init_layout() {
    public=$1
    check_path "$public"
    app="$public/laravel_app"
    state="${public%/*}/.umt-deploy"
    releases="$state/releases"
    shared="$state/shared"
}

require_watchdog() {
    local now heartbeat
    now=$(date +%s)
    heartbeat=$(stat -c %Y "$state/watchdog.heartbeat" 2>/dev/null) ||
        fail 'A working recovery cron job is required before publishing.'
    (( heartbeat <= now && now - heartbeat <= 180 )) ||
        fail 'Recovery cron heartbeat is stale.'
}

require_pointer_layout() {
    [[ ! -L "$state" && ! -L "$releases" && ! -L "$shared" && -d "$releases" &&
       -w "$public" && -w "$releases" && -w "$state" ]] || fail 'Release paths are unsafe or unwritable.'
    [[ -L "$app" && -L "$public/build" && "$(readlink "$public/build")" == laravel_app/public/build ]] ||
        fail 'Expected the application and relative public build symlinks.'
    check_release "$(readlink "$app")"
    [[ "$(stat -c %d "$state")" == "$(stat -c %d "$public")" ]] ||
        fail 'Release state and public webroot must share a filesystem.'
}

require_cutover() {
    local previous
    [[ -f "$state/github-actions-only" && ! -L "$state/github-actions-only" &&
       "$(<"$state/github-actions-only")" == github-actions-only ]] ||
        fail 'Missing cutover marker. Disable Hostinger Git and verify the layout first.'
    require_pointer_layout
    previous=$(readlink "$app")
    [[ -s "$shared/.env" && -d "$shared/storage" && -s "$shared/deny.htaccess" &&
       -f "$public/index.php" && -f "$public/.htaccess" && -s "$public/build/manifest.json" ]] ||
        fail 'Shared state or required webroot files are missing.'
    [[ -L "$previous/.env" && "$(readlink "$previous/.env")" == "$shared/.env" &&
       -L "$previous/storage" && "$(readlink "$previous/storage")" == "$shared/storage" &&
       -f "$previous/vendor/autoload.php" && -d "$previous/public/build/assets" && ! -e "$previous/public/hot" ]] ||
        fail 'The current release must share environment and storage and have a complete vendor directory.'
    cmp -s "$shared/deny.htaccess" "$previous/.htaccess" || fail 'Release deny rules differ from the approved copy.'
}

check_release() {
    [[ "$1" == "$releases/"* && "${1#"$releases/"}" =~ ^[A-Za-z0-9_-]+$ &&
       -d "$1" && ! -L "$1" ]] || fail 'Release pointer does not reference a managed directory.'
}

switch_release() {
    local link_dir
    check_release "$1"
    link_dir=$(mktemp -d "$state/switch.XXXXXXXX") || return 1
    ln -s "$1" "$link_dir/laravel_app" || return 1
    # GNU mv -T replaces the symlink itself. Both parents are on the same filesystem.
    mv -Tf "$link_dir/laravel_app" "$app" || return 1
    rmdir "$link_dir"
}

recover_pending() {
    local previous candidate current
    [[ -f "$state/pending" ]] || return 0
    { IFS= read -r previous && IFS= read -r candidate; } < "$state/pending" ||
        fail 'The recovery journal is incomplete.'
    check_release "$previous"
    check_release "$candidate"
    current=$(readlink "$app")
    if [[ "$current" == "$candidate" ]]; then
        switch_release "$previous" || fail 'Failed to restore the previous release pointer.'
    elif [[ "$current" != "$previous" ]]; then
        fail 'The release pointer changed outside the deployment. Manual recovery is required.'
    fi
    rm -- "$state/pending"
}

publish_release() (
    local candidate=$1 previous
    previous=$(readlink "$app")
    check_release "$previous"
    check_release "$candidate"
    trap 'status=$?; trap - EXIT; if (( status != 0 )); then recover_pending; fi; exit "$status"' EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    printf '%s\n%s\n%s\n' "$previous" "$candidate" "$id" > "$state/pending.next" || exit 1
    mv -Tf "$state/pending.next" "$state/pending" || exit 1
    switch_release "$candidate" || exit 1
    health_check "$candidate" || exit 1
    rm -- "$state/pending"
)

manifest_entries() {
    php -r '
        $manifest = json_decode(file_get_contents($argv[1]), true, 512, JSON_THROW_ON_ERROR);
        foreach (["resources/js/app.tsx" => "js", "resources/css/app.css" => "css"] as $name => $type) {
            $entry = $manifest[$name] ?? null;
            $file = $entry["file"] ?? "";
            if (empty($entry["isEntry"]) || !preg_match("~^assets/[A-Za-z0-9_.-]+\\.".$type."$~D", $file)) {
                exit(1);
            }
            echo $file, PHP_EOL;
        }
    ' "$1"
}

health_check() {
    local release=$1 manifest entries js css path file status check_dir health_token
    manifest="$release/public/build/manifest.json"
    cmp -s "$manifest" "$app/public/build/manifest.json" &&
        cmp -s "$manifest" "$public/build/manifest.json" || fail 'Published Vite manifests differ.'
    entries=$(manifest_entries "$manifest") || fail 'Missing Vite entry.'
    js=${entries%%$'\n'*}
    css=${entries##*$'\n'}
    check_dir=$(mktemp -d "$job/health.XXXXXXXX") || fail 'Cannot create a private health-check directory.'
    health_token="$id-${check_dir##*.}"
    for path in / /ar /fr /login; do
        status=$(curl --silent --show-error --connect-timeout 8 --max-time 20 --fail \
            --location --max-redirs 3 --proto-redir '=https' -H 'Cache-Control: no-cache' \
            --output "$check_dir/page" --write-out '%{http_code} %{url_effective}' \
            "$site_url$path?release=$health_token") ||
            fail 'Health page request failed.'
        [[ "$status" == "200 $site_url/"* ]] || fail 'A health page did not return HTTP 200 on the site.'
        if [[ "$path" != / ]]; then
            grep -Fq "/build/$js" "$check_dir/page" && grep -Fq "/build/$css" "$check_dir/page" ||
                fail 'A health page did not reference the expected JS and CSS.'
        fi
    done
    for file in "$js" "$css"; do
        curl --silent --show-error --connect-timeout 8 --max-time 20 --fail \
            --output "$check_dir/asset" "$site_url/build/$file?release=$health_token" || fail 'Public asset request failed.'
        cmp -s "$check_dir/asset" "$release/public/build/$file" || fail 'Public asset differs from the release.'
    done
    for path in .env composer.json vendor/composer/installed.json storage; do
        status=$(curl --silent --show-error --connect-timeout 8 --max-time 15 \
            --output /dev/null --write-out '%{http_code}' "$site_url/laravel_app/$path?release=$health_token") ||
            fail 'Sensitive-path probe failed.'
        [[ "$status" == 403 || "$status" == 404 ]] || fail 'Sensitive application path is reachable.'
    done
}

prepare_public_build() {
    local previous_build=$1 candidate_build=$2 inventory=$3 asset relative
    find "$candidate_build" -type d -exec chmod 755 {} +
    find "$candidate_build" -type f -exec chmod 644 {} +

    # Read from a regular file because shared-hosting shells may lack /dev/fd.
    find "$previous_build/assets" -type f -print0 > "$inventory"
    while IFS= read -r -d '' asset; do
        relative=${asset#"$previous_build/assets/"}
        if [[ -f "$candidate_build/assets/$relative" ]]; then
            cmp -s "$asset" "$candidate_build/assets/$relative" ||
                fail 'Conflicting content at a hashed asset path.'
        fi
    done < "$inventory"
    rsync -a --no-perms --omit-dir-times --ignore-existing \
        "$previous_build/assets/" "$candidate_build/assets/"
}

write_status() {
    printf '%s\n' "$1" > "$job/status.next"
    mv -Tf "$job/status.next" "$job/status"
}

remote_worker() {
    # Hold the same lock used by independent recovery. SSH loss does not release it.
    exec 9>"$state/lock"
    if ! flock -n 9; then
        write_status busy
        exit 1
    fi
    trap 'rc=$?; if (( rc != 0 )); then write_status failed; fi' EXIT
    trap 'exit 143' TERM
    require_cutover
    recover_pending
    previous=$(readlink "$app")
    candidate="$releases/$id"
    [[ ! -e "$candidate" && ! -L "$candidate" ]] || fail 'Release already exists.'
    printf '%s  bundle.tar.gz\n' "$digest" | (cd "$job" && sha256sum -c --status) ||
        fail 'Bundle checksum mismatch.'
    bytes=$(stat -c %s "$job/bundle.tar.gz")
    available=$(df -Pk "$state" | awk 'NR == 2 {print $4}')
    current_kb=$(du -sk "$previous" | awk '{print $1}')
    [[ "$available" =~ ^[0-9]+$ && "$current_kb" =~ ^[0-9]+$ ]] &&
        (( available > 2 * current_kb + 5 * (bytes / 1024) + 65536 )) ||
        fail 'Insufficient capacity for the candidate and backup.'

    write_status staging
    mkdir -- "$candidate"
    chmod 755 "$candidate"
    tar -xzf "$job/bundle.tar.gz" --no-same-owner --no-same-permissions -C "$candidate"
    [[ -f "$candidate/artisan" && -f "$candidate/composer.lock" &&
       -d "$candidate/bootstrap/cache" && ! -e "$candidate/vendor" &&
       ! -e "$candidate/.env" && ! -e "$candidate/storage" &&
       ! -e "$candidate/public/hot" ]] || fail 'Unexpected release archive contents.'
    manifest_entries "$candidate/public/build/manifest.json" > /dev/null
    cp "$shared/deny.htaccess" "$candidate/.htaccess"

    # Keep old hashed chunks available to clients holding earlier HTML.
    prepare_public_build "$previous/public/build" "$candidate/public/build" "$job/previous-assets.list"

    (
        cd "$candidate"
        php -r 'exit(PHP_VERSION_ID >= 80300 && function_exists("imagewebp") &&
            extension_loaded("intl") && extension_loaded("pdo_mysql") && extension_loaded("zip") ? 0 : 1);'
        export COMPOSER_NO_INTERACTION=1
        composer --no-plugins --no-scripts check-platform-reqs --lock --no-dev
        composer --no-plugins --no-scripts install --no-dev --prefer-dist --optimize-autoloader --no-progress
        composer --no-plugins --no-scripts check-platform-reqs --no-dev
        mkdir -p storage/framework/{cache,sessions,views} storage/logs
        export APP_ENV=production APP_URL="$site_url" DB_CONNECTION=sqlite DB_DATABASE=:memory:
        export CACHE_STORE=array SESSION_DRIVER=array LOG_CHANNEL=stderr
        php artisan package:discover --no-interaction
        php artisan route:list --json --no-interaction >/dev/null
    ) > "$job/prepare.log" 2>&1
    mv -T "$candidate/storage" "$job/staging-storage"
    ln -s "$shared/.env" "$candidate/.env"
    ln -s "$shared/storage" "$candidate/storage"

    write_status backing-up
    backup=$(mktemp -d "$state/backups/$(date -u +%Y%m%dT%H%M%SZ)-$id.XXXXXXXX")
    printf '%s\n' "$previous" > "$backup/previous-release"
    tar -C "$previous" -czf "$backup/application.tar.gz" .
    tar -C "$public" -czf "$backup/public-root.tar.gz" index.php .htaccess
    tar -C "$public/build" -czf "$backup/public-build.tar.gz" .
    (cd "$backup" && sha256sum ./*.tar.gz > SHA256SUMS && sha256sum -c --status SHA256SUMS)
    printf '%s\n' "$previous" > "$job/previous-release"
    printf '%s\n' "$backup" > "$job/snapshot"
    health_check "$previous" || fail 'The current release failed its baseline health check.'
    write_status database-check
    if ! (cd "$candidate" && php database/deploy-migrations.php "$backup" "$job") > "$job/migrations.log" 2>&1; then
        write_status migration-blocked
        trap - EXIT
        exit 1
    fi
    if [[ -f "$backup/database.sql.gz" ]]; then
        health_check "$previous" || fail 'The previous release failed its health check after migration.'
    fi
    require_cutover
    require_watchdog
    [[ "$(readlink "$app")" == "$previous" ]] || fail 'The previous release changed during preparation.'

    write_status checking
    if publish_release "$candidate"; then
        write_status success
    else
        # publish_release has its own EXIT trap. Recheck the durable journal in case that cleanup failed.
        recover_pending
        [[ "$(readlink "$app")" == "$previous" ]] || fail 'Automatic rollback could not restore the previous pointer.'
        health_check "$previous" || fail 'Previous pointer restored, but its health check failed.'
        write_status rolled-back
        trap - EXIT
        exit 1
    fi
}

remote_command() {
    local action=$1
    init_layout "$2"
    if [[ "$action" == recover ]]; then
        require_pointer_layout
        touch "$state/watchdog.heartbeat"
        exec 9>"$state/lock"
        flock -n 9 || return 0
        if [[ -f "$state/pending" ]]; then
            local pending_id
            pending_id=$(sed -n '3p' "$state/pending")
            recover_pending
            id=$pending_id
            check_id "$id"
            job="$state/incoming/$id"
            [[ -d "$job" && ! -L "$job" ]] || fail 'Recovery completed but the job directory is missing.'
            write_status recovered
        fi
        return
    fi

    id=$3
    check_id "$id"
    job="$state/incoming/$id"
    [[ -d "$state/incoming" && ! -L "$state/incoming" &&
       -d "$state/backups" && ! -L "$state/backups" ]] || fail 'Private deployment directories are missing.'
    case "$action" in
        create)
            require_cutover
            require_watchdog
            for tool in php composer rsync curl tar sha256sum flock nohup timeout; do
                command -v "$tool" >/dev/null || fail "Required server tool is missing: $tool."
            done
            # Reject hosts that cannot perform the same atomic rename used by publishing.
            local capability
            capability=$(mktemp -d "$state/capability.XXXXXXXX")
            ln -s first "$capability/old"
            ln -s second "$capability/new"
            mv -Tf "$capability/new" "$capability/old"
            [[ "$(readlink "$capability/old")" == second ]] || fail 'Atomic symlink replacement is unavailable.'
            rm -- "$capability/old"
            rmdir "$capability"
            mkdir -m 700 -- "$job"
            ;;
        start)
            digest=$4
            site_url=$5
            check_site_url "$site_url"
            [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid bundle checksum.'
            require_cutover
            require_watchdog
            [[ -d "$job" && ! -L "$job" && -s "$job/bundle.tar.gz" && -f "$job/worker.sh" ]] ||
                fail 'Deployment upload is incomplete.'
            mkdir -- "$job/launched" || fail 'This deployment was already started.'
            write_status queued
            nohup timeout --signal=TERM --kill-after=60s 18m bash "$job/worker.sh" \
                --remote worker "$public" "$id" "$digest" "$site_url" </dev/null >"$job/worker.log" 2>&1 &
            ;;
        status)
            [[ -d "$job" && ! -L "$job" && -s "$job/status" ]] || fail 'Deployment status is unavailable.'
            cat "$job/status"
            ;;
        rollback)
            site_url=${4:-https://umtbmk.ma}
            check_site_url "$site_url"
            require_pointer_layout
            require_watchdog
            exec 9>"$state/lock"
            flock -n 9 || fail 'A deployment or recovery is still running.'
            [[ ! -f "$state/pending" ]] || fail 'Run pending-release recovery first.'
            [[ "$(readlink "$app")" == "$releases/$id" && -s "$job/previous-release" ]] ||
                fail 'This deployment is no longer active or has no rollback record.'
            publish_release "$(<"$job/previous-release")"
            write_status rolled-back
            ;;
        worker)
            digest=$4
            site_url=$5
            check_site_url "$site_url"
            [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid bundle checksum.'
            umask 022
            remote_worker
            ;;
        *) fail 'Unknown server operation.' ;;
    esac
}

live_deploy() {
    [[ "${HOSTINGER_DEPLOY_ENABLED:-}" == true ]] || fail 'Hostinger publishing is disabled.'
    local id public state work_digest result last='' deadline source_script site_url
    id="${GITHUB_SHA:?}-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
    check_id "$id"
    public=${HOSTINGER_PUBLIC_PATH:?}
    check_path "$public"
    site_url=${HOSTINGER_SITE_URL:-https://umtbmk.ma}
    check_site_url "$site_url"
    state="${public%/*}/.umt-deploy"
    source_script=${BASH_SOURCE[0]}

    verify_build public/build
    prepare_payload "$work_dir"
    cp -R public/build "$work_dir/app/public/build"
    tar -C "$work_dir/app" -czf "$work_dir/bundle.tar.gz" .
    work_digest=$(sha256sum "$work_dir/bundle.tar.gz" | awk '{print $1}')

    check_main_revision() {
        local current_sha
        current_sha=$(gh api "repos/${GITHUB_REPOSITORY:?}/git/ref/heads/main" --jq .object.sha)
        [[ "$current_sha" == "$GITHUB_SHA" ]] || fail 'This run no longer represents main.'
    }

    check_main_revision
    ssh hostinger-deploy bash -s -- --remote create "$public" "$id" < "$source_script"
    rsync -az -- "$work_dir/bundle.tar.gz" "hostinger-deploy:$state/incoming/$id/bundle.tar.gz"
    rsync -az -- "$source_script" "hostinger-deploy:$state/incoming/$id/worker.sh"
    check_main_revision
    if ! ssh hostinger-deploy bash -s -- --remote start "$public" "$id" "$work_digest" "$site_url" < "$source_script"; then
        echo 'Start acknowledgement unavailable. Checking the server before assuming the deployment stopped.' >&2
    fi

    deadline=$((SECONDS + 20 * 60))
    while (( SECONDS < deadline )); do
        if result=$(ssh hostinger-deploy bash -s -- --remote status "$public" "$id" < "$source_script" 2>/dev/null); then
            if [[ "$result" != "$last" ]]; then
                case "$result" in
                    queued|staging|backing-up|database-check|migration-blocked|checking|success|rolled-back|recovered|failed|busy)
                        printf 'Hostinger status: %s\n' "$result" ;;
                    *) fail 'Unrecognized deployment status.' ;;
                esac
                last=$result
            fi
            case "$result" in
                success)
                    echo 'result=Published and verified homepage, Arabic, French, login, assets and protected paths.' >> "$GITHUB_OUTPUT"
                    return 0 ;;
                rolled-back) fail 'Candidate checks failed. The previous release was restored and passed its health checks.' ;;
                recovered) fail 'Recovery restored the previous pointer after interruption. Verify the public site before retrying.' ;;
                migration-blocked) fail 'Database checks or an approved migration failed. The active release was not switched. See the private migrations.log.' ;;
                failed) fail 'Deployment failed. Check the private job logs and recovery journal before retrying.' ;;
                busy) fail 'Another Hostinger deployment or recovery holds the lock.' ;;
            esac
        fi
        sleep 5
    done
    fail 'Hostinger result unavailable. The detached worker or recovery may still be running. Check status before retrying.'
}

test_controller() (
    local fixture=$1 candidate=$2 script repo
    script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    repo=$(git rev-parse --show-toplevel)
    mkdir -p "$fixture/controller/public"
    cp -R "$candidate/public/build" "$fixture/controller/public/build"
    cd "$fixture/controller"
    export HOSTINGER_PUBLIC_PATH="$fixture/site/public_html" HOSTINGER_DEPLOY_ENABLED=true
    export GITHUB_SHA=0123456789012345678901234567890123456789 GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1
    export GITHUB_REPOSITORY=fixture/project GITHUB_OUTPUT="$fixture/actions-output"
    export UMT_TEST_REPO="$repo" UMT_TEST_TRACE="$fixture/trace"
    git() { command git -C "$UMT_TEST_REPO" "$@"; }
    gh() { printf '%s\n' "$GITHUB_SHA"; }
    ssh() {
        printf 'ssh %s\n' "$6" >> "$UMT_TEST_TRACE"
        case "$6:$UMT_TEST_FAILURE" in
            create:ssh) return 255 ;;
            start:acknowledgement) return 255 ;;
            status:*) printf 'success\n' ;;
        esac
    }
    rsync() {
        printf 'rsync\n' >> "$UMT_TEST_TRACE"
        [[ "$UMT_TEST_FAILURE" != upload ]]
    }
    run_controller() {
        bash -c '
            for tool in git gh ssh rsync; do
                [[ "$(type -t "$tool")" == function ]] || exit 125
            done
            source "$1" --live
        ' fixture "$script"
    }
    export -f git gh ssh rsync
    if ! command -v sha256sum >/dev/null; then
        sha256sum() { shasum -a 256 "$@"; }
        export -f sha256sum
    fi
    export UMT_TEST_FAILURE=none
    if HOSTINGER_DEPLOY_ENABLED=false run_controller >/dev/null 2>&1; then
        fail 'Disabled controller attempted to publish.'
    fi
    mv public/build/manifest.json manifest.json
    if run_controller >/dev/null 2>&1; then fail 'Invalid build was accepted.'; fi
    [[ ! -e "$UMT_TEST_TRACE" ]]
    mv manifest.json public/build/manifest.json
    UMT_TEST_FAILURE=ssh
    if run_controller >/dev/null 2>&1; then fail 'Failed SSH setup was accepted.'; fi
    [[ "$(<"$UMT_TEST_TRACE")" == 'ssh create' ]]
    : > "$UMT_TEST_TRACE"
    UMT_TEST_FAILURE=upload
    if run_controller >/dev/null 2>&1; then fail 'Interrupted upload was accepted.'; fi
    [[ "$(<"$UMT_TEST_TRACE")" == $'ssh create\nrsync' ]]
    : > "$UMT_TEST_TRACE"
    UMT_TEST_FAILURE=acknowledgement
    run_controller >/dev/null 2>&1
    [[ "$(<"$UMT_TEST_TRACE")" == $'ssh create\nrsync\nrsync\nssh start\nssh status' ]]
    echo 'PASS controller: failed build, SSH, upload and disabled mode cannot start publishing. Lost start acknowledgement was polled.'
)

test_http_health() (
    local release=$1 scenario=healthy
    curl() {
        local output='' format='' url='' path status=200
        while (( $# )); do
            case "$1" in
                --output) output=$2; shift ;;
                --write-out) format=$2; shift ;;
                https://umtbmk.ma/*) url=$1 ;;
            esac
            shift
        done
        path=${url#https://umtbmk.ma}
        path=${path%%\?*}
        case "$path" in
            /|/ar|/fr|/login)
                printf '<script src="/build/assets/app.js"></script><link href="/build/assets/app.css">\n' > "$output"
                ;;
            /build/assets/*)
                cp "$public$path" "$output"
                if [[ "$scenario" == bad-asset ]]; then printf 'wrong asset\n' > "$output"; fi
                ;;
            /laravel_app/storage/) status=301 ;;
            /laravel_app/*)
                if [[ "$scenario" != exposed ]]; then status=403; fi
                ;;
            *) return 1 ;;
        esac
        case "$format" in
            '%{http_code} %{url_effective}') printf '%s https://umtbmk.ma%s' "$status" "$path" ;;
            '%{http_code}') printf '%s' "$status" ;;
        esac
    }
    health_check "$release"
    scenario=bad-asset
    if (health_check "$release") 2>/dev/null; then fail 'Wrong public asset was accepted.'; fi
    scenario=exposed
    if (health_check "$release") 2>/dev/null; then fail 'Exposed sensitive path was accepted.'; fi
    echo 'PASS HTTP checks: matching assets accepted, bad content and exposed sensitive paths rejected.'
)

self_test() (
    local root="$work_dir/fixture" old candidate protected
    mkdir -p "$root/site/public_html"
    init_layout "$root/site/public_html"
    site_url=https://umtbmk.ma
    job="$state/incoming/fixture"
    id=fixture
    old="$releases/old"
    candidate="$releases/new"
    mkdir -p "$job" "$old/vendor" "$old/public/build/assets" "$candidate/vendor" \
        "$candidate/public/build/assets" "$shared/storage/app" "$public/uploads"
    printf 'environment\n' > "$shared/.env"
    printf 'deny all\n' > "$shared/deny.htaccess"
    printf 'upload\n' > "$shared/storage/app/upload"
    printf 'web upload\n' > "$public/uploads/photo"
    printf 'custom index\n' > "$public/index.php"
    printf 'custom rewrite\n' > "$public/.htaccess"
    for release in "$old" "$candidate"; do
        ln -s "$shared/.env" "$release/.env"
        ln -s "$shared/storage" "$release/storage"
        cp "$shared/deny.htaccess" "$release/.htaccess"
        printf '%s\n' "$release" > "$release/vendor/autoload.php"
        printf 'css\n' > "$release/public/build/assets/app.css"
        printf 'js\n' > "$release/public/build/assets/app.js"
        printf '%s\n' '{"resources/js/app.tsx":{"file":"assets/app.js","isEntry":true},"resources/css/app.css":{"file":"assets/app.css","isEntry":true}}' \
            > "$release/public/build/manifest.json"
    done
    ln -s "$old" "$app"
    ln -s laravel_app/public/build "$public/build"
    printf 'old chunk\n' > "$old/public/build/assets/previous.js"
    chmod 600 "$candidate/public/build/assets/app.js"
    prepare_public_build "$old/public/build" "$candidate/public/build" "$job/previous-assets.list"
    cmp "$old/public/build/assets/previous.js" "$candidate/public/build/assets/previous.js"
    test -n "$(find "$candidate/public/build/assets/app.js" -perm 644 -print)"
    echo 'PASS staged Vite assets: public permissions set and old chunks retained.'
    test_http_health "$old"

    # BSD mv does not provide GNU mv -T. Python rename exercises the same kernel replacement locally.
    if [[ "$(uname)" != Linux ]]; then
        mv() {
            if [[ "$1" == -Tf ]]; then
                python3 -c 'import os, sys; os.replace(*sys.argv[1:])' "$2" "$3"
            else
                command mv "$@"
            fi
        }
    fi

    health_check() {
        local release=$1
        [[ "$(readlink "$app")" == "$release" ]] || return 1
        cmp -s "$release/public/build/manifest.json" "$public/build/manifest.json" || return 1
        verify_build "$public/build" || return 1
        case "$fixture_failure" in
            health) return 1 ;;
            interruption) exec sh -c 'kill -KILL $$' ;;
        esac
    }

    mkdir -p "$root/preview/app"
    printf 'candidate source\n' > "$root/preview/app/artisan"
    cp -RP "$root/site" "$root/before"
    preview_transfers "$root/preview" "$candidate/public/build" "$app" "$public"
    diff -r --no-dereference "$root/before" "$root/site"
    echo 'PASS dry run: no site files changed.'

    test_controller "$root" "$candidate"

    fixture_failure=none
    publish_release "$candidate"
    [[ "$(readlink "$app")" == "$candidate" && -f "$old/vendor/autoload.php" && ! -e "$state/pending" ]]
    for protected in .umt-deploy/shared/.env .umt-deploy/shared/storage/app/upload \
        .umt-deploy/releases/old/vendor/autoload.php public_html/uploads/photo public_html/index.php public_html/.htaccess; do
        cmp "$root/before/$protected" "$root/site/$protected"
    done
    echo 'PASS success: one switch, both manifests and assets verified, protected files and old vendor retained.'

    switch_release "$old"
    fixture_failure=health
    if publish_release "$candidate"; then fail 'Unhealthy release was committed.'; fi
    [[ "$(readlink "$app")" == "$old" && ! -e "$state/pending" ]]
    echo 'PASS failed health check: automatic rollback restored the old release.'

    fixture_failure=interruption
    if (publish_release "$candidate") 2>/dev/null; then fail 'Interrupted release was committed.'; fi
    [[ "$(readlink "$app")" == "$candidate" && -s "$state/pending" ]]
    recover_pending
    [[ "$(readlink "$app")" == "$old" && ! -e "$state/pending" ]]
    echo 'PASS hard interruption: durable journal recovered the old release.'
)

case "${1:-}" in
    --verify-build) verify_build "${2:-public/build}" ;;
    --remote) shift; remote_command "$@" ;;
    --self-test|--hostinger-dry-run|--live)
        work_dir=$(mktemp -d)
        trap 'rm -rf -- "$work_dir"' EXIT
        case "$1" in
            --self-test) self_test ;;
            --hostinger-dry-run) hostinger_dry_run ;;
            --live) live_deploy ;;
        esac ;;
    *) fail 'Specify --verify-build, --self-test, --hostinger-dry-run, or --live.' ;;
esac
