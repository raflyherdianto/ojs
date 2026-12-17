<?php

declare(strict_types=1);

namespace OjsDocker;

require_once __DIR__ . '/config.php';

if (PHP_SAPI !== 'cli') {
    exit(1);
}

// The entrypoint sends vendor output to /dev/null and reserves FD 3 for
// explicitly selected fixed diagnostics. Never emit raw installer/DB messages.
$status = @fopen('php://fd/3', 'wb');
if ($status === false) {
    exit(1);
}

try {
    validateRuntimePaths();
    $s = settings();
    $db = openDb($s);
    // Keep this dedicated autocommit connection alive during installation so
    // two install containers cannot both pass an empty-schema check.
    $locked = $db->query('SELECT CASE WHEN pg_catalog.pg_try_advisory_lock(18497, 350007) THEN 1 ELSE 0 END')->fetchColumn();
    if ((string) $locked !== '1') {
        throw new OperatorError('Another OJS installation process holds the database setup lock.');
    }
    $nonempty = $db->query(
        "SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace "
        . "WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') "
        . "AND n.nspname !~ '^pg_' AND c.relkind IN ('r','p','S','v','m','f') LIMIT 1"
    )->fetchColumn();
    $bootstrap = ($argv[1] ?? '') === 'bootstrap';
    if ($nonempty !== false && $bootstrap) {
        assertInstalled($db);
        fwrite($status, "OJS: Existing site verified. No installation changes.\n");
        exit(0);
    }
    if ($nonempty !== false) {
        throw new OperatorError('The database is not empty. Install will not overwrite existing or partial data.');
    }

    if ($bootstrap && getenv('OJS_INSTALL_IF_EMPTY') !== 'yes') {
        throw new OperatorError('Empty database. Set OJS_INSTALL_IF_EMPTY=yes only for a new site.');
    }
    $adminName = getenv('OJS_INSTALL_ADMIN_USERNAME');
    $adminEmail = getenv('OJS_INSTALL_ADMIN_EMAIL');
    if ($adminName === false || !preg_match('/\A[a-z0-9](?:[a-z0-9_-]{0,30}[a-z0-9])?\z/', $adminName)
        || $adminEmail === false || strlen($adminEmail) > 254 || !filter_var($adminEmail, FILTER_VALIDATE_EMAIL)) {
        throw new OperatorError('Set a valid OJS_INSTALL_ADMIN_USERNAME and OJS_INSTALL_ADMIN_EMAIL.');
    }
    // OJS 3.5 hashes new passwords with bcrypt; reject its >72 byte edge rather
    // than truncate a supplied password.
    $adminPassword = secret('OJS_INSTALL_ADMIN_PASSWORD_FILE', '/run/secrets/ojs_install_admin_password', 16, 72);

    publishConfig($s, false);
    require_once APP_ROOT . '/tools/bootstrap.php';
    new \PKP\cliTool\CommandLineTool(['ojs-container-install']);

    // The release entrypoint is interactive and can print generated config
    // contents if saving fails. Run its actual installer class with vetted
    // parameters instead, keeping mounted key, salt, base URL and credentials.
    class IsolatedInstall extends \APP\install\Install
    {
        public function __construct(private array $settings, array $params)
        {
            parent::__construct($params);
        }

        public function createConfig(): bool
        {
            publishConfig($this->settings, true);
            \PKP\config\Config::resetData();
            return true;
        }

        // These two release-descriptor actions are optional external datasets.
        // Defer them for an operator-approved maintenance/egress policy.
        public function updateRorRegistryDataset(): bool
        {
            \APP\core\Application::upgrade();
            return true;
        }

        public function downloadIPGeoDB(): bool
        {
            \APP\core\Application::upgrade();
            return true;
        }
    }

    $install = new IsolatedInstall($s, [
        'locale' => $s['locale'],
        'additionalLocales' => [],
        'timeZone' => $s['timeZone'],
        'filesDir' => PRIVATE_FILES,
        'adminUsername' => $adminName,
        'adminPassword' => $adminPassword,
        'adminEmail' => $adminEmail,
        'databaseDriver' => 'postgres9',
        'databaseHost' => $s['dbHost'],
        'databasePort' => $s['dbPort'],
        'databaseName' => $s['dbName'],
        'databaseUsername' => $s['dbUser'],
        'databasePassword' => $s['password'],
        'unixSocket' => null,
        'oaiRepositoryId' => 'ojs.' . $s['host'],
        'enableBeacon' => false,
    ]);

    if (!$install->execute()) {
        throw new OperatorError('Installation failed. Do not rerun on partial data; inspect using a restricted, redacted procedure.');
    }
    $install->destroy();
    assertInstalled($db);
    fwrite($status, "OJS: Installation completed for release 3.5.0-7. ROR and GeoIP downloads were deferred.\n");
    exit(0);
} catch (OperatorError $e) {
    fwrite($status, 'OJS: ' . $e->getMessage() . "\n");
} catch (\Throwable) {
    fwrite($status, "OJS: Installation failed. Do not rerun on partial data; inspect using a restricted, redacted procedure.\n");
}
exit(1);
