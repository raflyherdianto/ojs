<?php

declare(strict_types=1);

function expect(bool $ok, string $label): void
{
    if (!$ok) {
        fwrite(STDERR, "runtime-probe: $label\n");
        exit(1);
    }
}

printf("PHP_RUNTIME=%s\n", PHP_VERSION);
$configPath = '/run/ojs-config/config.inc.php';
expect(is_readable($configPath), 'generated config missing/unreadable');
expect((fileperms($configPath) & 0777) === 0600, 'generated config is not 0600');
expect(is_link('/var/www/ojs/config.inc.php')
    && readlink('/var/www/ojs/config.inc.php') === $configPath, 'incorrect immutable config link');
expect(!is_writable('/var/www/ojs/index.php'), 'core source unexpectedly writable');

$config = @parse_ini_file($configPath, true, INI_SCANNER_RAW);
$database = is_array($config) ? ($config['database'] ?? []) : [];
expect(($database['host'] ?? null) === 'postgres'
    && ($database['username'] ?? null) === 'ojs'
    && ($database['name'] ?? null) === 'ojs'
    && is_string($database['password'] ?? null), 'invalid synthetic runtime DB config');
expect(!is_readable('/run/secrets/ojs_install_admin_password'), 'installer secret visible in FPM container');
expect(getenv('PGSSLMODE') === 'verify-full'
    && getenv('PGGSSENCMODE') === 'disable'
    && getenv('PGSSLROOTCERT') === '/run/secrets/ojs_db_ca', 'unexpected TLS environment');

foreach ([
    '/var/www/ojs/public/ojs-validation-probe.png' => base64_decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/n9sAAAAASUVORK5CYII=', true),
    '/var/www/ojs/public/ojs-validation-probe.php' => 'ojs-fixture-public-denied',
    '/var/ojs/files/ojs-validation-private.txt' => 'ojs-fixture-private-denied',
] as $file => $marker) {
    expect(@file_put_contents($file, $marker) === strlen($marker), "fixture volume not writable: $file");
}
expect(is_writable('/var/www/ojs/cache'), 'cache volume not writable');

function connect(array $database, string $host, string $mode): PDO
{
    return new PDO("pgsql:host={$host};port=5432;dbname=ojs;sslmode={$mode};connect_timeout=5",
        $database['username'], $database['password'], [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
}

try {
    // Uses the generated application identity and the actual container's CA.
    $conn = connect($database, 'postgres', 'verify-full');
    $row = $conn->query(
        'SELECT current_user AS db_role, ssl, version FROM pg_stat_ssl WHERE pid=pg_backend_pid()'
    )->fetch(PDO::FETCH_ASSOC);
} catch (Throwable) {
    expect(false, 'configured application identity could not connect to TLS fixture');
}
expect($row !== false && $row['db_role'] === 'ojs'
    && in_array($row['ssl'], [true, 't', '1', 1], true)
    && preg_match('/^TLSv1\.[23]$/', (string) $row['version']) === 1, 'pg_stat_ssl did not verify TLS');
printf("DB_SESSION role=ojs tls=%s\n", $row['version']);

foreach ([['postgres', 'disable'], ['wrong-postgres', 'verify-full']] as [$host, $mode]) {
    try {
        $unexpected = connect($database, $host, $mode);
        expect(false, 'fixture accepted disallowed non-TLS or mismatched hostname');
    } catch (PDOException) {
        printf("DB_REJECT host=%s mode=%s\n", $host, $mode);
    }
}
