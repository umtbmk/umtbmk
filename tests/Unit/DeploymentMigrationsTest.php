<?php

use Illuminate\Database\Connection;
use Illuminate\Database\Migrations\MigrationRepositoryInterface;
use Illuminate\Database\Migrations\Migrator;
use Illuminate\Filesystem\Filesystem;

require_once __DIR__.'/../../database/deploy-migrations.php';

beforeEach(function () {
    $this->fixture = tempnam(sys_get_temp_dir(), 'umt-deploy-test-');
    unlink($this->fixture);
    mkdir($this->fixture, 0700);
});

afterEach(function () {
    (new Filesystem)->deleteDirectory($this->fixture);
});

test('only migrations absent from Laravel history are pending', function () {
    $directory = $this->fixture;
    $applied = '2026_12_05_100000_create_existing_table';
    $new = '2026_12_05_110000_create_new_table';
    $files = [$applied => "$directory/$applied.php", $new => "$directory/$new.php"];
    $repository = Mockery::mock(MigrationRepositoryInterface::class);
    $repository->shouldReceive('getRan')->once()->andReturn([$applied]);
    $migrator = Mockery::mock(Migrator::class);
    $migrator->shouldReceive('repositoryExists')->once()->andReturn(true);
    $migrator->shouldReceive('paths')->once()->andReturn([]);
    $migrator->shouldReceive('getMigrationFiles')->once()->with([$directory])->andReturn($files);
    $migrator->shouldReceive('getRepository')->once()->andReturn($repository);

    expect(pendingReleaseMigrations($migrator, $directory))->toBe([$new => $files[$new]]);
});

test('deployment only accepts the approved bytes of each pending first-party migration', function () {
    $name = '2026_12_05_100000_create_example_table';
    $file = $this->fixture.'/'.$name.'.php';
    $manifest = $this->fixture.'/deploy-migrations.sha256';
    file_put_contents($file, '<?php // Reviewed additive migration.');
    $pending = [$name => $file];

    expect(fn () => approvedReleaseMigrations($pending, $this->fixture, $manifest))
        ->toThrow(DeploymentMigrationException::class, 'matching additive-migration approval');

    file_put_contents($manifest, hash_file('sha256', $file).'  '.basename($file)."\n");
    expect(approvedReleaseMigrations($pending, $this->fixture, $manifest))->toBe([$file]);

    file_put_contents($file, '<?php // Modified after approval.');
    expect(fn () => approvedReleaseMigrations($pending, $this->fixture, $manifest))
        ->toThrow(DeploymentMigrationException::class, 'matching additive-migration approval');
});

test('deployment captures a compressed backup and deletes private client credentials', function () {
    $dump = $this->fixture.'/mariadb-dump';
    file_put_contents($dump, <<<'SH'
#!/bin/sh
set -eu
case "$1" in --defaults-file=*) credentials=${1#--defaults-file=} ;; *) exit 2 ;; esac
test -s "$credentials"
test "$2" = --single-transaction
printf 'INSERT INTO example VALUES (1);\n'
SH
    );
    chmod($dump, 0700);

    $connection = Mockery::mock(Connection::class);
    $connection->shouldReceive('getConfig')->andReturn([
        'host' => 'localhost', 'port' => '3306', 'username' => 'fixture', 'password' => 'quote"slash\\',
    ]);
    $connection->shouldReceive('getDatabaseName')->andReturn('umt_fixture');
    $connection->shouldReceive('getDriverName')->andReturn('mysql');
    $connection->shouldReceive('selectOne')->andReturn((object) ['total' => 0]);

    $path = getenv('PATH');
    putenv('PATH='.$this->fixture.PATH_SEPARATOR.$path);
    try {
        backupReleaseDatabase($connection, $this->fixture, $this->fixture);
        expect(gzdecode(file_get_contents($this->fixture.'/database.sql.gz')))
            ->toBe("INSERT INTO example VALUES (1);\n");
        expect(file_get_contents($this->fixture.'/database.sql.gz.sha256'))
            ->toBe(hash_file('sha256', $this->fixture.'/database.sql.gz')."  database.sql.gz\n");
        expect(glob($this->fixture.'/db-client-*'))->toBe([]);
    } finally {
        putenv('PATH='.$path);
    }
});

test('a failed dump leaves no usable backup or client credentials', function () {
    $dump = $this->fixture.'/mariadb-dump';
    file_put_contents($dump, "#!/bin/sh\nprintf 'partial SQL'\nexit 1\n");
    chmod($dump, 0700);

    $connection = Mockery::mock(Connection::class);
    $connection->shouldReceive('getConfig')->andReturn(['host' => 'localhost']);
    $connection->shouldReceive('getDatabaseName')->andReturn('umt_fixture');
    $connection->shouldReceive('getDriverName')->andReturn('mysql');
    $connection->shouldReceive('selectOne')->andReturn((object) ['total' => 0]);

    $path = getenv('PATH');
    putenv('PATH='.$this->fixture.PATH_SEPARATOR.$path);
    try {
        expect(fn () => backupReleaseDatabase($connection, $this->fixture, $this->fixture))
            ->toThrow(DeploymentMigrationException::class, 'Database backup failed');
        expect(glob($this->fixture.'/database.sql.gz*'))->toBe([]);
        expect(glob($this->fixture.'/db-client-*'))->toBe([]);
    } finally {
        putenv('PATH='.$path);
    }
});
