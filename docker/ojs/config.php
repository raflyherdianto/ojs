<?php

declare(strict_types=1);

namespace OjsDocker;

const APP_ROOT = '/var/www/ojs';
const CONFIG_DIR = '/run/ojs-config';
const CONFIG_FILE = CONFIG_DIR . '/config.inc.php';
const PRIVATE_FILES = '/var/ojs/files';
const CA_FILE = '/run/secrets/ojs_db_ca';
const DB_HOST = 'postgres';
const DB_PORT = 5432;
const RELEASE = [3, 5, 0, 7];

final class OperatorError extends \RuntimeException
{
}

/** Read one bounded, printable line without printing the value. */
function secret(string $variable, string $expectedPath, int $minimum, int $maximum): string
{
    $selected = getenv($variable);
    if (($selected !== false && $selected !== $expectedPath)
        || is_link($expectedPath) || !is_file($expectedPath) || !is_readable($expectedPath)) {
        throw new OperatorError("Missing or invalid file for $variable.");
    }

    $value = @file_get_contents($expectedPath, false, null, 0, $maximum + 3);
    if ($value === false) {
        throw new OperatorError("Missing or invalid file for $variable.");
    }
    $value = preg_replace('/\r?\n\z/', '', $value);
    $length = strlen($value);
    if ($length < $minimum || $length > $maximum || !preg_match('/\A[\x21-\x7e]+\z/', $value)) {
        throw new OperatorError("Invalid one-line secret format for $variable.");
    }
    return $value;
}

/** Keep spaces in existing PostgreSQL credentials, including at either end. */
function databasePassword(): string
{
    $variable = 'OJS_DB_PASSWORD_FILE';
    $expectedPath = '/run/secrets/ojs_db_password';
    $selected = getenv($variable);
    if (($selected !== false && $selected !== $expectedPath)
        || is_link($expectedPath) || !is_file($expectedPath) || !is_readable($expectedPath)) {
        throw new OperatorError("Missing or invalid file for $variable.");
    }

    // Keep every byte including spaces, and read one extra to detect overflow.
    $value = @file_get_contents($expectedPath, false, null, 0, 1025);
    if ($value === false) {
        throw new OperatorError("Missing or invalid file for $variable.");
    }
    if (strlen($value) > 1024 || !preg_match('/\A[^\p{Cc}\p{Zl}\p{Zp}]+\z/u', $value)) {
        throw new OperatorError('OJS_DB_PASSWORD_FILE must contain 1-1024 bytes of valid UTF-8 without control characters or line breaks.');
    }
    if (str_contains($value, '<?') || str_contains($value, '?>')) {
        throw new OperatorError('PHP tag delimiters are not permitted in OJS_DB_PASSWORD_FILE.');
    }
    return $value;
}

/** Default is certificate-verified TLS. Plaintext requires the exact local endpoint. */
function databaseTransport(): array
{
    $transport = getenv('OJS_DB_TRANSPORT');
    $host = getenv('OJS_DB_HOST');
    $port = getenv('OJS_DB_PORT');
    $ca = getenv('OJS_DB_CA_FILE');
    $pgCa = getenv('PGSSLROOTCERT');
    if ($transport === 'local-plaintext') {
        if ($host !== 'global-postgres' || $port !== (string) DB_PORT
            || ($ca !== false && $ca !== '') || ($pgCa !== false && $pgCa !== '')
            || file_exists(CA_FILE) || is_link(CA_FILE)) {
            throw new OperatorError('local-plaintext requires global-postgres:5432 with no PostgreSQL CA configured or mounted.');
        }
        return ['dbHost' => $host, 'dbPort' => DB_PORT, 'sslMode' => 'disable'];
    }
    if (($transport !== false && $transport !== 'verify-full')
        || ($host !== false && $host !== DB_HOST)
        || ($port !== false && $port !== (string) DB_PORT)
        || ($ca !== false && $ca !== '' && $ca !== CA_FILE)) {
        throw new OperatorError('Invalid PostgreSQL transport, endpoint or CA selection.');
    }
    return ['dbHost' => DB_HOST, 'dbPort' => DB_PORT, 'sslMode' => 'verify-full'];
}

/** Restrict paths and option sources; secrets are never command arguments. */
function settings(): array
{
    $dbTransport = databaseTransport();
    $url = getenv('OJS_BASE_URL');
    if ($url === false || !preg_match('/\Ahttps:\/\/([a-zA-Z0-9.-]+)(?::([1-9][0-9]{0,4}))?\/?\z/', $url, $match)
        || !filter_var($match[1], FILTER_VALIDATE_DOMAIN, FILTER_FLAG_HOSTNAME)
        || (isset($match[2]) && (int) $match[2] > 65535)) {
        throw new OperatorError('OJS_BASE_URL must be one HTTPS origin without a subdirectory.');
    }

    $host = strtolower($match[1]);
    $baseUrl = 'https://' . $host . (isset($match[2]) ? ':' . $match[2] : '');
    $dbName = getenv('OJS_DB_NAME');
    $dbUser = getenv('OJS_DB_USER');
    $dbName = $dbName === false ? 'ojs' : $dbName;
    $dbUser = $dbUser === false ? 'ojs' : $dbUser;
    if (!preg_match('/\A[a-z_][a-z0-9_]{0,62}\z/', $dbName)
        || !preg_match('/\A[a-z_][a-z0-9_]{0,62}\z/', $dbUser)) {
        throw new OperatorError('OJS_DB_NAME and OJS_DB_USER must be lowercase PostgreSQL identifiers.');
    }

    $timeZone = getenv('OJS_TIME_ZONE');
    $timeZone = $timeZone === false ? 'UTC' : $timeZone;
    if (!in_array($timeZone, \DateTimeZone::listIdentifiers(), true)) {
        throw new OperatorError('OJS_TIME_ZONE must be a supported IANA identifier.');
    }

    $locale = getenv('OJS_LOCALE');
    $locale = $locale === false ? 'en' : $locale;
    if (!preg_match('/\A[a-z]{2,3}(?:_[A-Z]{2,3})?\z/', $locale)
        || !is_dir(APP_ROOT . '/locale/' . $locale)) {
        throw new OperatorError('OJS_LOCALE must be a locale included in this release.');
    }

    $appKey = secret('OJS_APP_KEY_FILE', '/run/secrets/ojs_app_key', 51, 51);
    $encodedKey = str_starts_with($appKey, 'base64:') ? substr($appKey, 7) : '';
    $decodedKey = base64_decode($encodedKey, true);
    if ($decodedKey === false || strlen($decodedKey) !== 32 || base64_encode($decodedKey) !== $encodedKey) {
        throw new OperatorError('OJS app key must be canonical base64: followed by 32 encoded bytes.');
    }

    $password = databasePassword();
    $salt = secret('OJS_SALT_FILE', '/run/secrets/ojs_salt', 32, 1024);
    return $dbTransport + compact('baseUrl', 'host', 'dbName', 'dbUser', 'timeZone', 'locale', 'appKey', 'password', 'salt');
}

function validateRuntimePaths(): void
{
    $actualMode = @fileperms(CONFIG_DIR);
    if (!is_dir(CONFIG_DIR) || is_link(CONFIG_DIR) || !is_writable(CONFIG_DIR)
        || $actualMode === false || ($actualMode & 0777) !== 0700 || @fileowner(CONFIG_DIR) !== 10001
        || !is_link(APP_ROOT . '/config.inc.php') || readlink(APP_ROOT . '/config.inc.php') !== CONFIG_FILE
        || !is_readable(APP_ROOT . '/config.TEMPLATE.inc.php')) {
        throw new OperatorError('Runtime config mount or image config link is not correctly provisioned.');
    }
    foreach ([PRIVATE_FILES, APP_ROOT . '/cache', APP_ROOT . '/public'] as $path) {
        if (!is_dir($path) || is_link($path) || !is_writable($path)) {
            throw new OperatorError('Private files, public files and cache mounts must be provisioned for OJS.');
        }
    }
}

function checkTransportDefaults(array $s): void
{
    $expected = databaseTransport();
    if ($s['dbHost'] !== $expected['dbHost'] || $s['dbPort'] !== $expected['dbPort']
        || $s['sslMode'] !== $expected['sslMode'] || getenv('PGSSLMODE') !== $expected['sslMode']
        || getenv('PGGSSENCMODE') !== 'disable' || getenv('PGCONNECT_TIMEOUT') !== '5'
        || getenv('PGSERVICE') !== false || getenv('PGSERVICEFILE') !== false || getenv('PGHOSTADDR') !== false) {
        throw new OperatorError('PostgreSQL transport defaults not enforced by the entrypoint.');
    }
    if ($expected['sslMode'] === 'disable') {
        if (getenv('PGSSLROOTCERT') !== false) {
            throw new OperatorError('local-plaintext must not set a PostgreSQL CA.');
        }
        return;
    }
    if (getenv('PGSSLROOTCERT') !== CA_FILE) {
        throw new OperatorError('PostgreSQL TLS CA not enforced by the entrypoint.');
    }
    if (!is_file(CA_FILE) || is_link(CA_FILE) || !is_readable(CA_FILE)) {
        throw new OperatorError('PostgreSQL CA file unavailable.');
    }
    $pem = @file_get_contents(CA_FILE, false, null, 0, 65537);
    if ($pem === false || strlen($pem) > 65536 || str_contains($pem, 'PRIVATE KEY')
        || !preg_match_all('~-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----~s', $pem, $matches)
        || trim(preg_replace('~-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----~s', '', $pem)) !== '') {
        throw new OperatorError('PostgreSQL CA must be a bounded PEM certificate bundle.');
    }
    foreach ($matches[0] as $block) {
        $cert = @openssl_x509_read($block);
        $data = $cert === false ? false : @openssl_x509_parse($cert);
        if ($data === false || !str_contains((string) ($data['extensions']['basicConstraints'] ?? ''), 'CA:TRUE')) {
            throw new OperatorError('PostgreSQL CA bundle contains an invalid CA certificate.');
        }
    }
}

/** Probe the selected endpoint and libpq defaults without application writes. */
function openDb(array $s): \PDO
{
    checkTransportDefaults($s);
    $connectionError = $s['sslMode'] === 'disable'
        ? 'PostgreSQL connection or local plaintext verification failed.'
        : 'PostgreSQL connection or TLS verification failed.';
    try {
        $db = new \PDO(
            'pgsql:host=' . $s['dbHost'] . ';port=' . $s['dbPort'] . ';dbname=' . $s['dbName'] . ';sslmode=' . $s['sslMode'],
            $s['dbUser'],
            $s['password'],
            [\PDO::ATTR_ERRMODE => \PDO::ERRMODE_EXCEPTION, \PDO::ATTR_EMULATE_PREPARES => false]
        );
        $encrypted = $db->query('SELECT CASE WHEN ssl IS TRUE THEN 1 WHEN ssl IS FALSE THEN 0 END FROM pg_catalog.pg_stat_ssl WHERE pid = pg_catalog.pg_backend_pid()')->fetchColumn();
        if ((string) $encrypted !== ($s['sslMode'] === 'disable' ? '0' : '1')) {
            throw new OperatorError($connectionError);
        }
    } catch (\Throwable) {
        throw new OperatorError($connectionError);
    }

    $allowed = $db->query(
        'SELECT CASE WHEN NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls) THEN 1 ELSE 0 END '
        . 'FROM pg_catalog.pg_roles WHERE rolname = CURRENT_USER'
    )->fetchColumn();
    if ((string) $allowed !== '1' || $db->query('SELECT current_schema()')->fetchColumn() !== 'public') {
        throw new OperatorError('PostgreSQL must use an unprivileged OJS role and the dedicated public schema.');
    }
    return $db;
}

function assertInstalled(\PDO $db): void
{
    try {
        $rows = $db->query("SELECT major, minor, revision, build FROM public.versions WHERE current = 1 AND product_type = 'core' AND product = 'ojs2'")->fetchAll(\PDO::FETCH_NUM);
        $version = count($rows) === 1 ? array_map('intval', $rows[0]) : null;
        $site = $db->query('SELECT 1 FROM public.site LIMIT 1')->fetchColumn();
        if ($version !== RELEASE || (string) $site !== '1') {
            throw new OperatorError('OJS schema does not match the pinned release.');
        }
    } catch (\Throwable) {
        throw new OperatorError('OJS schema is absent, partial or does not match release 3.5.0-7. Use only the explicit install or approved upgrade procedure.');
    }
}

function iniLine(bool|int|string $value): string
{
    if (is_bool($value)) {
        return $value ? 'On' : 'Off';
    }
    if (is_int($value)) {
        return (string) $value;
    }
    if (preg_match('/[\x00-\x1f\x7f]/', $value)) {
        throw new OperatorError('Refused control characters in a runtime config value.');
    }
    // PKP ConfigParser strips one layer of PHP slash escaping from a quoted value.
    return '"' . addslashes($value) . '"';
}

/** Preserve template defaults and protection header; replace settings by section/key. */
function renderTemplate(string $template, array $overrides): string
{
    if (!str_starts_with($template, '; <?php exit;')) {
        throw new OperatorError('Unexpected OJS config template header.');
    }

    $section = null;
    $remaining = $overrides;
    $result = [];
    $flush = static function () use (&$section, &$remaining, &$result): void {
        if ($section !== null && isset($remaining[$section])) {
            foreach ($remaining[$section] as $name => $value) {
                $result[] = $name . ' = ' . iniLine($value);
            }
            unset($remaining[$section]);
        }
    };

    foreach (preg_split('/\r?\n/', rtrim($template, "\r\n")) as $line) {
        if (preg_match('/^\[([a-z_][a-z0-9_]*)\]\s*$/', $line, $m)) {
            $flush();
            $section = $m[1];
        } elseif ($section !== null && preg_match('/^\s*([a-z_]+)\s*=/', $line, $m)
            && array_key_exists($m[1], $overrides[$section] ?? [])) {
            if (!array_key_exists($m[1], $remaining[$section] ?? [])) {
                throw new OperatorError('Duplicate key in the OJS config template.');
            }
            $line = $m[1] . ' = ' . iniLine($remaining[$section][$m[1]]);
            unset($remaining[$section][$m[1]]);
        }
        $result[] = $line;
    }
    $flush();
    if ($remaining !== []) {
        throw new OperatorError('A required section is missing in the OJS config template.');
    }
    return implode("\n", $result) . "\n";
}

function publishConfig(array $s, bool $installed): void
{
    $template = @file_get_contents(APP_ROOT . '/config.TEMPLATE.inc.php');
    if ($template === false) {
        throw new OperatorError('OJS config template is inaccessible.');
    }
    $contents = renderTemplate($template, [
        'general' => [
            'installed' => $installed,
            'app_key' => $s['appKey'],
            'base_url' => $s['baseUrl'],
            'allowed_hosts' => json_encode([$s['host']], JSON_THROW_ON_ERROR),
            'time_zone' => $s['timeZone'],
            'enable_beacon' => false,
            'trust_x_forwarded_for' => false,
            'restful_urls' => false,
            'show_upgrade_warning' => false,
        ],
        'database' => [
            'driver' => 'postgres9',
            'host' => $s['dbHost'],
            'port' => $s['dbPort'],
            'name' => $s['dbName'],
            'username' => $s['dbUser'],
            'password' => $s['password'],
            'debug' => false,
        ],
        'i18n' => ['locale' => $s['locale']],
        'files' => ['files_dir' => PRIVATE_FILES, 'public_files_dir' => 'public'],
        'security' => ['force_ssl' => true, 'salt' => $s['salt'], 'cipher' => 'aes-256-cbc'],
        'oai' => ['repository_id' => 'ojs.' . $s['host']],
        'debug' => ['display_errors' => false, 'show_stacktrace' => false],
        'queues' => ['job_runner' => false, 'process_jobs_at_task_scheduler' => true],
        'schedule' => ['task_runner' => false],
    ]);

    $previousMask = umask(0077);
    $temporary = false;
    try {
        if (is_link(CONFIG_FILE)) {
            throw new OperatorError('Refused an unexpected runtime config target link.');
        }
        $temporary = @tempnam(CONFIG_DIR, 'config-');
        if ($temporary === false || dirname($temporary) !== CONFIG_DIR
            || !chmod($temporary, 0600)
            || @file_put_contents($temporary, $contents, LOCK_EX) !== strlen($contents)) {
            throw new OperatorError('Could not write private runtime config.');
        }

        // Verify all critical options through the exact bundled parser before publish.
        require_once APP_ROOT . '/lib/pkp/classes/config/ConfigParser.php';
        $parsed = \PKP\config\ConfigParser::readConfig($temporary);
        if ($parsed === false || ($parsed['general']['installed'] ?? null) !== $installed
            || ($parsed['general']['base_url'] ?? null) !== $s['baseUrl']
            || ($parsed['general']['allowed_hosts'] ?? null) !== json_encode([$s['host']], JSON_THROW_ON_ERROR)
            || ($parsed['general']['app_key'] ?? null) !== $s['appKey']
            || ($parsed['database']['password'] ?? null) !== $s['password']
            || ($parsed['database']['host'] ?? null) !== $s['dbHost']
            || ($parsed['database']['port'] ?? null) !== $s['dbPort']
            || ($parsed['security']['salt'] ?? null) !== $s['salt']
            || ($parsed['security']['force_ssl'] ?? null) !== true
            || ($parsed['files']['files_dir'] ?? null) !== PRIVATE_FILES
            || ($parsed['schedule']['task_runner'] ?? null) !== false
            || !@rename($temporary, CONFIG_FILE)) {
            throw new OperatorError('Private runtime config could not be verified or published.');
        }
    } finally {
        if ($temporary !== false && dirname($temporary) === CONFIG_DIR && is_file($temporary)) {
            @unlink($temporary);
        }
        umask($previousMask);
    }
}

if (PHP_SAPI === 'cli' && realpath($_SERVER['SCRIPT_FILENAME'] ?? '') === __FILE__) {
    try {
        validateRuntimePaths();
        $settings = settings();
        assertInstalled(openDb($settings));
        publishConfig($settings, true);
        exit(0);
    } catch (OperatorError $e) {
        fwrite(STDERR, 'OJS: ' . $e->getMessage() . "\n");
    } catch (\Throwable) {
        fwrite(STDERR, "OJS: Runtime preflight failed.\n");
    }
    exit(1);
}
