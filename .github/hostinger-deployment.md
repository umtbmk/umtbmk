# Hostinger production deployment

Keep `HOSTINGER_DEPLOY_ENABLED` unset until an approved cutover and staging rehearsal are complete. A push to `main` then builds only in GitHub Actions. Treat a push to the currently connected `main` as a Hostinger deployment until hPanel auto-deployment is off, even if the commit contains only `.github` files.

## Required layout

The custom root `public_html/index.php` keeps its existing path to `laravel_app`. After the one-time cutover:

```text
domains/umtbmk.ma/
  public_html/
    index.php              existing custom entry point
    .htaccess              existing webroot rules
    laravel_app -> /.../.umt-deploy/releases/<active-release>
    build -> laravel_app/public/build
    ...                    existing public files and uploads
  .umt-deploy/
    releases/<release>/    code, dedicated vendor, bootstrap caches and Vite build
    shared/                production .env, storage, approved deny.htaccess
    incoming/              private uploads, statuses and logs
    backups/               timestamped private snapshots
```

Each release links its `.env` and `storage` to shared state and carries the approved application deny-all `.htaccess`. Publishing changes the application symlink using a same-filesystem rename. The webroot build follows that pointer, so PHP and both references to the Vite manifest switch together. Root files outside `build` remain managed separately. The worker retains previous releases, including their vendor directories, and copies previous hashed assets into the candidate for users holding earlier HTML. Allocate space and inodes for that retention. There is no automatic pruning.

Hostinger documents symlinks as disabled by default for Web and Cloud plans. A successful terminal symlink test alone cannot establish that PHP and the web server will follow these links, enforce the deny-all rule, or invalidate realpath and OPcache entries promptly. Verify switching in **both directions** on an isolated Hostinger copy, including a PHP-only change with unchanged Vite assets, and confirm that existing upload and storage links resolve correctly. Confirm that SSH, rsync, Bash, Composer 2, GNU `mv`, `stat`, `sha256sum`, `flock`, `timeout`, outbound HTTPS, and a one-minute hPanel cron job are actually available. Verify that the detached worker survives an SSH disconnect, the cron can restore a killed worker's pending switch, and Hostinger's web PHP and CLI satisfy the target lock and application extensions. PHP 8.3 and GD with WebP, intl, pdo_mysql, and zip are required by the deployment. If any prerequisite fails, keep publishing disabled. [Hostinger symlink support](https://www.hostinger.com/support/1583694-how-to-create-a-symlink-at-hostinger/) · [Hostinger server capabilities](https://www.hostinger.com/support/which-server-capabilities-are-supported-at-hostinger/) · [Hostinger cron jobs](https://www.hostinger.com/support/1583465-how-to-set-up-a-cron-job-at-hostinger/)

For the rehearsal use an isolated repository, database, webroot, and SSH configuration. Set its repository variable `HOSTINGER_SITE_URL` to the staging HTTPS origin and set the staging Laravel `APP_URL` accordingly. This sends both the build and health checks to staging. Leave the variable unset in the production repository to use `https://umtbmk.ma`.

## GitHub and SSH setup

1. Under **GitHub → Repository settings → Environments**, create `production` and `hostinger-validation`. Restrict both to `main`. Required reviewers are optional for code deployment. With reviewers disabled, restrict who can push or merge to `main` because a push can publish without a separate approval. `build-only` needs no credentials.
2. Generate a dedicated SSH key locally. Add only its public half in **Hostinger → Websites → Manage → SSH Access → Add SSH key**. Obtain the host, port, username, and ED25519 host-key fingerprint from that screen.

   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/umt_hostinger_deploy -C "umtbmk GitHub Actions" -N ''
   ssh-keyscan -t ed25519 -p "$HOSTINGER_PORT" "$HOSTINGER_HOST" > ~/.ssh/umt_hostinger_known_hosts
   ssh-keygen -lf ~/.ssh/umt_hostinger_known_hosts
   ```

   Use the scanned key only after its fingerprint matches the hPanel value. Keep the private key out of source, chat, and logs. The validation environment connects with the permissions of its configured SSH account, so protect it even though its workflow path only performs preflight operations.

3. Add these **environment secrets** to each environment that should connect to Hostinger:

   | Secret | Value |
   | --- | --- |
   | `HOSTINGER_HOST` | Server host or IP from hPanel |
   | `HOSTINGER_PORT` | SSH port from hPanel |
   | `HOSTINGER_USER` | SSH account from hPanel |
   | `HOSTINGER_PUBLIC_PATH` | Absolute path to `domains/umtbmk.ma/public_html`, as shown by `pwd -P` |
   | `HOSTINGER_SSH_PRIVATE_KEY` | Contents of the dedicated private-key file |
   | `HOSTINGER_KNOWN_HOSTS` | Contents of the verified known-hosts file |

   For key material, the GitHub CLI can read the files directly:

   ```bash
   gh secret set HOSTINGER_SSH_PRIVATE_KEY -R umtbmk/umtbmk -e production < ~/.ssh/umt_hostinger_deploy
   gh secret set HOSTINGER_KNOWN_HOSTS -R umtbmk/umtbmk -e production < ~/.ssh/umt_hostinger_known_hosts
   ```

## First cutover

These are operator steps for an approved maintenance window. Rehearse them on the isolated copy first.

1. In hPanel, take a timestamped files backup and a database backup. Download both to restricted off-host storage. Include the actual app, both build directories, root entry point and rewrite rules, storage, uploads, and environment file. For the database use the Hostinger backup interface or **Databases → phpMyAdmin → Export → Custom → SQL**, selecting the production database and all tables. Verify backup integrity and test importing into a disposable database. Keep credentials out of commands and logs. Take a fresh database backup before any separately scheduled schema changes.
2. Wait for the last Hostinger Git deployment to finish. Go to **Websites → Manage → Advanced → Git**, open **Auto-deployment** beside the connected repository, and turn it off. Keep the repository connection and deployed directory in place. Do not use Disconnect, Redeploy, or delete the directory. Confirm that automatic deployment is off **before pushing any workflow commit**. Leave GitHub's enable variable unset. [Hostinger Git controls](https://www.hostinger.com/support/1583302-how-to-deploy-a-git-repository-in-hostinger/)
3. Pause requests and any jobs that write to storage for the one-time conversion. In the existing Hostinger SSH shell, prepare a baseline without modifying the original app:

   ```bash
   set -euo pipefail
   umask 077
   cd "$HOME/domains/umtbmk.ma"
   web="$(pwd -P)/public_html"
   state="${web%/*}/.umt-deploy"
   stamp="$(date -u +%Y%m%dT%H%M%SZ)"
   baseline="$state/releases/baseline-$stamp"
   original="$state/original-$stamp"

   test -d "$web/laravel_app"
   test ! -L "$web/laravel_app"
   test -d "$web/build"
   test ! -L "$web/build"
   cmp -s "$web/build/manifest.json" "$web/laravel_app/public/build/manifest.json"
   mkdir -p "$state/releases" "$state/incoming" "$state/backups"
   chmod 711 "$state" "$state/releases"
   mkdir "$state/shared" "$baseline" "$original"
   chmod 755 "$baseline"

   rsync -a --exclude='/.git/' --exclude='/.env' --exclude='/storage/' \
     --exclude='/public/build/' --exclude='/bootstrap/cache/*.php' \
     "$web/laravel_app/" "$baseline/"
   cp -a "$web/build" "$baseline/public/build"
   cp -p "$web/laravel_app/.env" "$state/shared/.env"
   cp -p "$web/laravel_app/.htaccess" "$state/shared/deny.htaccess"
   cp -a "$web/laravel_app/storage" "$state/shared/storage"
   ln -s "$state/shared/.env" "$baseline/.env"
   ln -s "$state/shared/storage" "$baseline/storage"
   cmp -s "$baseline/.htaccess" "$state/shared/deny.htaccess"
   test -f "$baseline/vendor/autoload.php"
   test "$(stat -c %d "$state")" = "$(stat -c %d "$web")"
   ```

   Ensure the live web PHP account can read the private shared state through the new release. If the two original manifests differ, stop and reconcile the actual serving build before continuing. Use the approved deny rules without weakening root `.htaccess`.

4. With writes still paused, preserve the original directories outside the webroot and install the two pointers:

   ```bash
   ln -s "$baseline" "$original/app-pointer"
   ln -s laravel_app/public/build "$original/build-pointer"
   mv -T "$web/laravel_app" "$original/laravel_app"
   mv -T "$original/app-pointer" "$web/laravel_app"
   mv -T "$web/build" "$original/build"
   mv -T "$original/build-pointer" "$web/build"
   cmp -s "$web/build/manifest.json" "$web/laravel_app/public/build/manifest.json"
   ```

   Verify the homepage, Arabic, French, login, CSS, JS, protected paths, and upload URLs before reopening traffic. If conversion fails while writes are paused, move only the new pointers aside and restore whichever original directories were moved. For example, from the same shell:

   ```bash
   for name in laravel_app build; do
     if test -d "$original/$name"; then
       if test -L "$web/$name"; then mv -T "$web/$name" "$original/failed-$name-link"; fi
       test ! -e "$web/$name"
       test ! -L "$web/$name"
       mv -T "$original/$name" "$web/$name"
     fi
   done
   ```

   If writes have resumed, reconcile shared storage before using the pre-cutover layout. Restoring a stale copy could lose uploads.

5. Upload a reviewed copy of `.github/scripts/deploy-hostinger.sh` as `$state/recover.sh` outside the webroot, using the verified SSH key and host-key file. For example, from the Laravel project root on your machine, with the corresponding values set locally:

   ```bash
   scp -P "$HOSTINGER_PORT" -o StrictHostKeyChecking=yes \
     -o UserKnownHostsFile="$HOME/.ssh/umt_hostinger_known_hosts" -i "$HOME/.ssh/umt_hostinger_deploy" \
     .github/scripts/deploy-hostinger.sh \
     "$HOSTINGER_USER@$HOSTINGER_HOST:${HOSTINGER_PUBLIC_PATH%/*}/.umt-deploy/recover.sh"
   ```

   Set it to mode 700. In hPanel **Cron Jobs**, add a Custom job with schedule `* * * * *`. Use absolute paths, substituting the paths from step 3:

   ```text
   /bin/bash /absolute/domain/.umt-deploy/recover.sh --remote recover /absolute/domain/public_html
   ```

   Confirm two consecutive runs update the modification time of `$state/watchdog.heartbeat`. Leave the cron in place after deployment. It uses the same lock as the publishing worker and restores a pending switch when the worker is gone. Do not fabricate its heartbeat. Verify recovery on staging before trusting it for production.
6. After authorizing the first push, publish the workflow commit with the GitHub enable variable still unset. Confirm the **build-only** run succeeds. Then use **Actions → Deploy to Hostinger → Run workflow → main → dry-run** and approve only the validation job. It reads platform, permissions and disk information, previews both asset and manifest transfers, and checks sensitive paths and the existing manifest hashes. SSH and HTTP access may update server logs or application request state. No deployment files are written by this mode.
7. Once backup, staging rehearsal, cutover, and validation are complete, create the marker from the Hostinger shell:

   ```bash
   printf '%s\n' github-actions-only > "$state/github-actions-only"
   chmod 600 "$state/github-actions-only"
   ```

   In **GitHub → Settings → Secrets and variables → Actions → Variables**, set the **repository** variable `HOSTINGER_DEPLOY_ENABLED=true`. For the first release choose **Run workflow → main → live**, review the SHA, and approve the protected production job. Alternatively, after the workflow is present, a subsequent approved `git push origin main` selects live automatically. Keep Hostinger Git auto-deployment off.

## What a live run does

GitHub checks out the pushed SHA, installs locked PHP dependencies and npm dependencies in the runner, builds Wayfinder/Vite with `APP_URL=https://umtbmk.ma`, verifies the manifest and its entries, and runs local fixtures. Build failures occur before SSH. A live run checks that its SHA still matches `main` before upload and again before starting the server worker. It uploads a checksum-verified bundle and its worker to a private job directory.

Under a server-side lock, the detached worker verifies the cutover, available disk space and watchdog, then stages source and build. Composer validates the lock against actual server PHP and installs a separate vendor directory for the candidate. Laravel package discovery and route boot run with isolated storage and an in-memory database before the worker links production state. Production configuration is loaded from the shared environment at runtime. Confirm the production environment does not redirect Laravel bootstrap caches to a shared or old-release path. The worker retains the previous release and creates a timestamped, checksum-verified snapshot of the application, public build, root index, and root rewrite rules in `$state/backups`. The app archive preserves symlinks as links. Keep off-host backups of shared state and the database separately.

After baseline health succeeds, the worker journals the old and candidate paths, then atomically replaces the app pointer. It checks the effective homepage, `/ar`, `/fr`, `/login`, both manifests, JS and CSS references and bytes, and protected application paths. A failed check restores the previous pointer and checks the old site. The detached worker keeps going during an SSH interruption. After a hard kill, cron restores a pending switch when the lock clears. Job status and private logs stay under `$state/incoming`. GitHub reports stages and the final result without streaming Composer or application logs.

The one-time conversion needs a maintenance window. Routine publishing has no planned outage, but a failed candidate may be visible until health checks or cron roll it back. Caches, a stopped host or cron service, provider process limits, and a filesystem failure can delay or prevent recovery. Verify OPcache and CDN behavior on staging and keep an independent restore path. Publishing leaves root static files outside `build` and long-lived queue or SSR workers under operator control.

## Automatic database migrations

The live worker compares the candidate's migration files with Laravel's production migration history after staging and before switching the app pointer. With no pending migrations it continues without creating a SQL dump. If any pending migration is missing from `database/deploy-migrations.sha256`, or its bytes differ from its recorded hash, the worker blocks the release before running any migration. Existing pending migrations need the same review as new ones.

For a backward-compatible change, such as a new table or a nullable column, review the **entire** migration, verifying that the previously deployed code can still read and write the resulting schema. Then add its checksum in the same commit. From the project root:

```bash
migration=2026_12_05_120000_add_example_to_articles_table.php
shasum -a 256 "database/migrations/$migration" |
  awk -v file="$migration" '{print $1 "  " file}' >> database/deploy-migrations.sha256
git diff -- database/deploy-migrations.sha256
```

The checksum records the reviewed version. It does not analyze PHP or prove compatibility. Leave migrations that rename or drop schema, rewrite data, move files, or require downtime out of this list. Plan them separately. If a reviewed pending migration changes, replace its approval after re-review instead of adding a duplicate. Avoid modifying a migration that has already run.

On an approved push to `main`, the worker uses a local MySQL or MariaDB dump client to create a private, compressed InnoDB snapshot and checksum in the release backup directory. It verifies the archive before running the approved pending files, checks the previous release, then proceeds with publishing. If the dump client, privileges, transactional tables, or verified backup are unavailable, it stops before migration. Do not run concurrent schema changes during a deployment. A file-only rollback leaves additive schema in place. Restoring the SQL snapshot is a separate recovery decision because writes made after the backup could be lost. Download and test backups outside the server periodically.

For a `migration-blocked` result, inspect the private job's `migrations.log`. A failed DDL operation may leave some schema changes applied even though the live release did not switch. Check migration history and schema before retrying, and keep private logs and backup files out of GitHub and chat.

## Recovery commands

For an interrupted or unclear run, inspect the private job status and active pointer before retrying. A result of `recovered` means the watchdog restored the pointer. Verify the public pages and assets before redeploying.

```bash
readlink "$web/laravel_app"
cat "$state/incoming/$id/status"  # id is <commit-sha>-<run-id>-<run-attempt>
bash "$state/recover.sh" --remote recover "$web"
```

For a verified release that later needs to be reverted, disable the GitHub publishing variable, wait for any active worker, and run the rollback with the ID of the currently active deployment:

```bash
bash "$state/recover.sh" --remote rollback "$web" "$id"
```

The rollback holds the same lock, checks that this release is active, and switches to the saved prior release with health checks. On staging, add the staging HTTPS origin as the last argument.

If the prior release directory is missing, restore it from the checksum-verified snapshot during a maintenance window, with both deployers disabled and no job in flight:

```bash
set -euo pipefail
snapshot="$(cat "$state/incoming/$id/snapshot")"
previous="$(cat "$state/incoming/$id/previous-release")"
test "${snapshot%/*}" = "$state/backups"
test "${previous%/*}" = "$state/releases"
[[ "${previous##*/}" =~ ^[A-Za-z0-9_-]+$ ]]
test ! -e "$previous"
test ! -L "$previous"
(cd "$snapshot" && sha256sum -c SHA256SUMS)
recovery="$(mktemp -d "$state/restore.XXXXXXXX")"
tar -xzf "$snapshot/application.tar.gz" --no-same-owner -C "$recovery"
test "$(readlink "$recovery/.env")" = "$state/shared/.env"
test "$(readlink "$recovery/storage")" = "$state/shared/storage"
test -f "$recovery/vendor/autoload.php"
test -s "$recovery/public/build/manifest.json"
mv -T "$recovery" "$previous"
bash "$state/recover.sh" --remote rollback "$web" "$id"
```

The public build resolves through the restored app pointer. The separate public archive provides a recovery copy if the root build link was damaged. Preserve the original credentials, storage and newer uploads. Do not reenable either deployer until the active site and protected paths are verified.

## Local validation

```bash
bash -n .github/scripts/deploy-hostinger.sh
bash .github/scripts/deploy-hostinger.sh --self-test
composer check-platform-reqs --lock --no-dev
APP_ENV=production APP_URL=https://umtbmk.ma DB_CONNECTION=sqlite DB_DATABASE=:memory: \
  CACHE_STORE=array SESSION_DRIVER=array npm run build
bash .github/scripts/deploy-hostinger.sh --verify-build
```

The self-test uses disposable local directories and replaces all GitHub and SSH calls in its controller fixture. It tests successful switching, protected files and vendor retention, both Vite paths, SSH/partial-upload failures, a bad build, failed health and rollback, and hard interruption with journal recovery. It does not establish Hostinger server compatibility.
