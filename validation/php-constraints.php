<?php

declare(strict_types=1);

// Use the release's Semver implementation to evaluate real PHP_VERSION, without
// bootstrapping any application or mounting config.inc.php into the container.
$root = rtrim($argv[1] ?? dirname(__DIR__), '/\\');
$d = $root . '/lib/pkp/lib/vendor/composer/semver/src/';
if (!is_file($d . 'Semver.php')) {
    fwrite(STDERR, "Bundled Composer Semver source not found.\n");
    exit(2);
}
spl_autoload_register(static function (string $name) use ($d): void {
    $prefix = 'Composer\\Semver\\';
    if (str_starts_with($name, $prefix)) {
        $file = $d . str_replace('\\', '/', substr($name, strlen($prefix))) . '.php';
        if (is_file($file)) {
            require $file;
        }
    }
});

$manifests = [
    'PKP' => '/lib/pkp/lib/vendor/composer/installed.json',
    'citationStyleLanguage' => '/plugins/generic/citationStyleLanguage/lib/vendor/composer/installed.json',
    'paypal' => '/plugins/paymethod/paypal/vendor/composer/installed.json',
];
$total = 0;
$failures = 0;
printf("PHP_VERSION=%s PHP_SAPI=%s\n", PHP_VERSION, PHP_SAPI);
try {
    foreach ($manifests as $group => $relative) {
        $filename = $root . $relative;
        if (!is_readable($filename)) {
            throw new RuntimeException("Missing installed manifest for {$group}");
        }
        $data = json_decode(file_get_contents($filename), true, 512, JSON_THROW_ON_ERROR);
        $packages = $data['packages'] ?? $data;
        if (!array_is_list($packages) || $packages === []) {
            throw new RuntimeException("Invalid/empty installed package list for {$group}");
        }
        $checked = 0;
        foreach ($packages as $pkg) {
            if (!is_array($pkg) || !is_string($pkg['name'] ?? null)) {
                throw new RuntimeException("Missing package metadata for {$group}");
            }
            $constraint = $pkg['require']['php'] ?? null;
            if ($constraint === null) {
                continue;
            }
            if (!is_string($constraint) || trim($constraint) === '') {
                throw new RuntimeException("Invalid PHP constraint for {$pkg['name']}");
            }
            $checked++;
            if (!\Composer\Semver\Semver::satisfies(PHP_VERSION, $constraint)) {
                $failures++;
                printf("INCOMPATIBLE %s %s %s requires %s\n", $group, $pkg['name'],
                    $pkg['version'] ?? '?', $constraint);
            }
        }
        if ($checked === 0) {
            throw new RuntimeException("No PHP constraints checked for {$group}");
        }
        $total += $checked;
        printf("CHECKED %s installed=%d php_constraints=%d\n", $group, count($packages), $checked);
    }
} catch (Throwable $error) {
    fwrite(STDERR, $error->getMessage() . "\n");
    exit(2);
}
printf("RESULT checked=%d incompatible=%d\n", $total, $failures);
exit($failures === 0 ? 0 : 42); 
