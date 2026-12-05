<?php

declare(strict_types=1);

use Illuminate\Contracts\Console\Kernel;
use Illuminate\Database\Connection;
use Illuminate\Database\Migrations\Migrator;
use Illuminate\Support\Facades\Artisan;
use Symfony\Component\Process\ExecutableFinder;
use Symfony\Component\Process\Process;

final class DeploymentMigrationException extends RuntimeException {}

/**
 * @param  array<string, string>  $pending
 * @return list<string>
 */
function approvedReleaseMigrations(array $pending, string $migrationDirectory, string $approvalFile): array
{
    $approved = [];
    $lines = is_file($approvalFile) ? file($approvalFile, FILE_IGNORE_NEW_LINES) : [];

    if ($lines === false) {
        throw new DeploymentMigrationException('Could not read the deployment migration approvals.');
    }

    foreach ($lines as $line) {
        $line = trim($line);
        if ($line === '' || str_starts_with($line, '#')) {
            continue;
        }

        if (! preg_match('/\A([a-f0-9]{64})  ([0-9]{4}_[0-9]{2}_[0-9]{2}_[0-9]{6}_[A-Za-z0-9_]+\.php)\z/', $line, $parts)
            || isset($approved[$parts[2]])) {
            throw new DeploymentMigrationException('Invalid or duplicate deployment migration approval.');
        }

        $approved[$parts[2]] = $parts[1];
    }

    foreach ($pending as $name => $path) {
        $file = basename($path);
        if (dirname($path) !== $migrationDirectory || is_link($path)
            || ! isset($approved[$file]) || hash_file('sha256', $path) !== $approved[$file]) {
            throw new DeploymentMigrationException("Pending migration {$name} requires a matching additive-migration approval.");
        }
    }

    return array_values($pending);
}

/** @return array<string, string> */
function pendingReleaseMigrations(Migrator $migrator, string $migrationDirectory): array
{
    if (! $migrator->repositoryExists()) {
        throw new DeploymentMigrationException('The production migration repository is missing.');
    }

    $files = $migrator->getMigrationFiles([...$migrator->paths(), $migrationDirectory]);

    return array_diff_key($files, array_flip($migrator->getRepository()->getRan()));
}

function dumpClientOption(string $value): string
{
    return '"'.strtr($value, ['\\' => '\\\\', '"' => '\\"', "\n" => '\\n', "\r" => '\\r', "\t" => '\\t', "\x08" => '\\b']).'"';
}

function backupReleaseDatabase(Connection $connection, string $backup, string $job): void
{
    $config = $connection->getConfig();
    $database = $connection->getDatabaseName();
    $host = $config['host'] ?? 'localhost';
    $port = (string) ($config['port'] ?? '3306');
    $socket = $config['unix_socket'] ?? '';

    if (! in_array($connection->getDriverName(), ['mysql', 'mariadb'], true)
        || ! preg_match('/\A[A-Za-z0-9_]+\z/', $database)
        || ! in_array($host, ['localhost', '127.0.0.1', '::1'], true)
        || ! ctype_digit($port)
        || (int) $port < 1 || (int) $port > 65535
        || ! is_string($socket)
        || (! empty($config['read']) || ! empty($config['write']))) {
        throw new DeploymentMigrationException('Automatic migration backups require a single local MySQL or MariaDB database.');
    }

    if ($socket === '' && $host === 'localhost') {
        $socket = (string) ini_get('pdo_mysql.default_socket');
    }

    $unsupported = $connection->selectOne(
        "select count(*) as total from information_schema.tables where table_schema = database()
         and table_type = 'BASE TABLE' and coalesce(engine, '') <> 'InnoDB'",
        [],
        false,
    );

    if ((int) $unsupported->total !== 0) {
        throw new DeploymentMigrationException('A consistent automatic backup requires InnoDB tables.');
    }

    $finder = new ExecutableFinder;
    $dump = $finder->find('mariadb-dump') ?? $finder->find('mysqldump');
    $gzip = $finder->find('gzip');
    if ($dump === null || $gzip === null) {
        throw new DeploymentMigrationException('The server must provide mariadb-dump or mysqldump, and gzip.');
    }

    $credentials = tempnam($job, 'db-client-');
    if ($credentials === false) {
        throw new DeploymentMigrationException('Cannot allocate a private database client file.');
    }

    $partial = $backup.'/database.sql.gz.partial';
    $archive = $backup.'/database.sql.gz';
    $process = null;
    $reader = null;
    $writer = null;

    try {
        if (! chmod($credentials, 0600)) {
            throw new DeploymentMigrationException('Cannot protect database client credentials.');
        }

        $options = [
            'user' => (string) ($config['username'] ?? ''),
            'password' => (string) ($config['password'] ?? ''),
            'host' => $host,
            'port' => $port,
        ];
        if ($socket !== '') {
            $options['socket'] = $socket;
        } elseif ($host !== 'localhost') {
            $options['protocol'] = 'tcp';
        }

        $contents = "[client]\n";
        foreach ($options as $key => $value) {
            $contents .= $key.'='.dumpClientOption($value)."\n";
        }
        if (file_put_contents($credentials, $contents) !== strlen($contents)) {
            throw new DeploymentMigrationException('Cannot write database client options.');
        }
        unset($contents, $options);

        $command = [
            $dump, '--defaults-file='.$credentials, '--single-transaction',
            '--quick', '--skip-lock-tables', '--hex-blob', '--no-tablespaces', '--skip-add-drop-table',
        ];
        if (basename($dump) === 'mysqldump') {
            // MySQL uses this option for GTID-enabled servers. MariaDB's client lacks it.
            $version = new Process([$dump, '--version']);
            $version->mustRun();
            if (! str_contains($version->getOutput(), 'MariaDB')) {
                $command[] = '--set-gtid-purged=OFF';
            }
        }
        $command[] = $database;

        $writer = gzopen($partial, 'wb6');
        if ($writer === false) {
            throw new DeploymentMigrationException('Cannot create the compressed database backup.');
        }
        $process = proc_open($command, [
            0 => ['file', '/dev/null', 'r'],
            1 => ['pipe', 'w'],
            2 => ['file', $job.'/database-dump.log', 'ab'],
        ], $pipes);
        if (! is_resource($process)) {
            throw new DeploymentMigrationException('Cannot start the database backup.');
        }

        $reader = $pipes[1];
        $bytes = 0;
        while (! feof($reader)) {
            $chunk = fread($reader, 65536);
            if ($chunk === false || gzwrite($writer, $chunk) !== strlen($chunk)) {
                throw new DeploymentMigrationException('Could not write the complete database backup.');
            }
            $bytes += strlen($chunk);
        }
        fclose($reader);
        $reader = null;
        $exitCode = proc_close($process);
        $process = null;
        $closed = gzclose($writer);
        $writer = null;

        if ($exitCode !== 0 || $bytes === 0 || ! $closed) {
            throw new DeploymentMigrationException('Database backup failed. See the private database-dump.log.');
        }

        (new Process([$gzip, '-t', $partial]))->mustRun();
        if (! rename($partial, $archive)) {
            throw new DeploymentMigrationException('Cannot finalize the database backup.');
        }
        $checksum = hash_file('sha256', $archive);
        if ($checksum === false || file_put_contents($archive.'.sha256', $checksum."  database.sql.gz\n") === false) {
            throw new DeploymentMigrationException('Cannot record the database backup checksum.');
        }
    } finally {
        if (is_resource($process)) {
            proc_terminate($process);
        }
        if (is_resource($reader)) {
            fclose($reader);
        }
        if (is_resource($process)) {
            proc_close($process);
        }
        if (is_resource($writer)) {
            gzclose($writer);
        }
        unlink($credentials);
        if (is_file($partial)) {
            unlink($partial);
        }
    }
}

if (realpath($_SERVER['SCRIPT_FILENAME'] ?? '') !== __FILE__) {
    return;
}

try {
    if (count($argv) !== 3 || ! is_dir($argv[1]) || ! is_dir($argv[2])) {
        throw new DeploymentMigrationException('Expected the private backup and job directories.');
    }

    require __DIR__.'/../vendor/autoload.php';
    $app = require __DIR__.'/../bootstrap/app.php';
    $app->make(Kernel::class)->bootstrap();

    $migrator = $app->make('migrator');
    $directory = $app->databasePath('migrations');
    $pending = pendingReleaseMigrations($migrator, $directory);

    if ($pending === []) {
        echo "No pending migrations.\n";
        exit(0);
    }

    $paths = approvedReleaseMigrations($pending, $directory, $app->databasePath('deploy-migrations.sha256'));
    backupReleaseDatabase($migrator->resolveConnection(null), $argv[1], $argv[2]);

    if (pendingReleaseMigrations($migrator, $directory) !== $pending
        || approvedReleaseMigrations($pending, $directory, $app->databasePath('deploy-migrations.sha256')) !== $paths) {
        throw new DeploymentMigrationException('Pending migrations changed after the backup. Deployment stopped.');
    }

    $status = Artisan::call('migrate', [
        '--force' => true,
        '--realpath' => true,
        '--path' => $paths,
        '--step' => true,
        '--no-interaction' => true,
    ]);

    if ($status !== 0 || pendingReleaseMigrations($migrator, $directory) !== []) {
        throw new DeploymentMigrationException('Migrations did not complete. The release was not switched.');
    }

    printf("Applied %d approved additive migration(s).\n", count($paths));
} catch (DeploymentMigrationException $exception) {
    fwrite(STDERR, $exception->getMessage().PHP_EOL);
    exit(1);
} catch (Throwable) {
    fwrite(STDERR, "Deployment database checks failed. No release switch was attempted.\n");
    exit(1);
}
