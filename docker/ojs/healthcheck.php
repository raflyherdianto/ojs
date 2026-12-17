<?php

declare(strict_types=1);

const FPM_SOCKET = '/run/ojs-fpm/php-fpm.sock';

if (PHP_SAPI !== 'cli' || @filetype(FPM_SOCKET) !== 'socket') {
    exit(1);
}

try {
    // The probe is a built-in FPM ping. It neither runs index.php nor queries
    // the database, leaks config values, or traverses any public HTTP endpoint.
    $process = @proc_open(
        ['/usr/bin/timeout', '4s', '/usr/bin/cgi-fcgi', '-bind', '-connect', FPM_SOCKET],
        [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['file', '/dev/null', 'w']],
        $pipes,
        null,
        [
            'PATH' => '/usr/bin:/bin',
            'REQUEST_METHOD' => 'GET',
            'SCRIPT_NAME' => '/fpm-ping',
            'SCRIPT_FILENAME' => '/fpm-ping',
            'REQUEST_URI' => '/fpm-ping',
            'SERVER_PROTOCOL' => 'HTTP/1.1',
        ]
    );
    if (!is_resource($process)) {
        exit(1);
    }
    $response = stream_get_contents($pipes[1], 8192);
    fclose($pipes[1]);
    $exit = proc_close($process);
    if ($exit !== 0 || $response === false) {
        exit(1);
    }

    $parts = explode("\n\n", str_replace("\r\n", "\n", $response), 2);
    if (count($parts) !== 2 || trim($parts[1]) !== 'pong') {
        exit(1);
    }
    $status = preg_match('/^Status:\s*([0-9]{3})\b/im', $parts[0], $match);
    exit($status === 0 || ($status === 1 && $match[1] === '200') ? 0 : 1);
} catch (\Throwable) {
    exit(1);
}
