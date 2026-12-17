<?php

declare(strict_types=1);

const SITE = 'ojs.digitalpapyruspublishing.com';
const PRIVATE_MARKER = 'ojs-fixture-private-denied';
const DENIED_UPLOAD_MARKER = 'ojs-fixture-public-denied';

function requireHttp(bool $ok, string $error): void
{
    if (!$ok) {
        fwrite(STDERR, "http-probe: $error\n");
        exit(1);
    }
}

function request(string $path, string $host = SITE, array $extraHeaders = []): array
{
    $headers = [];
    $ch = curl_init("http://nginx:8080$path");
    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_CONNECTTIMEOUT => 5,
        CURLOPT_TIMEOUT => 15,
        CURLOPT_NOPROXY => '*',
        CURLOPT_PROTOCOLS_STR => 'http',
        CURLOPT_FOLLOWLOCATION => false,
        CURLOPT_HTTPHEADER => array_merge(["Host: $host"], $extraHeaders),
        CURLOPT_HEADERFUNCTION => static function ($handle, string $line) use (&$headers): int {
            if (str_contains($line, ':')) {
                [$name, $value] = explode(':', $line, 2);
                $headers[strtolower($name)] = trim($value);
            }
            return strlen($line);
        },
    ]);
    $body = curl_exec($ch);
    $status = curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    $errno = curl_errno($ch);
    // Never emit body content, cookies or full response headers to the test log.
    $media = explode(';', $headers['content-type'] ?? '', 2)[0];
    $media = preg_match('~^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$~i', $media) === 1 ? $media : '-';
    printf("HTTP %s status=%d curl=%d media=%s\n", $path, $status, $errno, $media);
    return [$status, $body === false ? '' : $body, $headers, $errno];
}

[$status, $body] = request('/healthz');
requireHttp($status === 200, 'canonical health endpoint inaccessible');

[$status, $body, $header, $errno] = request('/healthz', 'other.example.invalid');
requireHttp(in_array($status, [400, 403, 404, 421, 444], true)
    || ($status === 0 && $errno === CURLE_GOT_NOTHING), 'unexpected host was accepted');

[$status, $body, $header] = request('/', SITE, [
    'X-Forwarded-Host: other.example.invalid', 'X-Forwarded-Proto: http',
]);
requireHttp($status === 200 || ($status >= 300 && $status < 400
    && (str_starts_with($header['location'] ?? '', 'https://' . SITE . '/')
        || preg_match('~^/(?!/)~', $header['location'] ?? '') === 1)), 'root request failed');
requireHttp(!str_contains($body, 'other.example.invalid')
    && !str_contains($header['location'] ?? '', 'other.example.invalid'), 'untrusted host affected response');

[$status, $body] = request('/index.php/index/login');
requireHttp($status === 200
    && (preg_match('~name=["\x27]username["\x27]~i', $body) === 1 || str_contains($body, 'loginForm')),
    'PATH_INFO route did not render the OJS login form');
requireHttp(!str_contains($body, 'Fatal error:'), 'PHP exposed a fatal error');

foreach ([
    ['/robots.txt', null],
    ['/lib/pkp/lib/vendor/tinymce/tinymce/tinymce.min.js', '~javascript~i'],
    ['/lib/pkp/lib/vendor/tinymce/tinymce/skins/ui/tinymce-5/skin.min.css', '~text/css~i'],
    ['/templates/images/ojs_brand.png', '~^image/png~i'],
    ['/plugins/generic/pdfJsViewer/pdf.js/web/viewer.html', '~^text/html~i'],
    ['/plugins/generic/pdfJsViewer/pdf.js/web/locale/locale.json', '~^(application|text)/json~i'],
    ['/plugins/generic/pdfJsViewer/pdf.js/build/pdf.mjs', '~^(application|text)/(x-)?javascript~i'],
    ['/lib/pkp/xml/oai2.xsl', '~^(application|text)/((xslt?\\+)?xml|xsl)~i'],
] as [$url, $media]) {
    [$status, $body, $header] = request($url);
    requireHttp($status === 200 && $body !== '', "static asset unavailable: $url");
    requireHttp($media === null || preg_match($media, $header['content-type'] ?? '') === 1,
        "incorrect static media type: $url");
}

[$status, $body] = request('/public/ojs-validation-probe.png');
requireHttp($status === 200 && $body === base64_decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/n9sAAAAASUVORK5CYII=', true), 'public upload is not served');

foreach ([
    '/config.inc.php', '/config.TEMPLATE.inc.php', '/.env', '/lib/pkp/lib/vendor/autoload.php',
    '/tools/install.php', '/index.php/index/install', '/files/ojs-validation-private.txt',
    '/public/ojs-validation-probe.php',
] as $path) {
    [$status, $body] = request($path);
    requireHttp(in_array($status, [403, 404], true), "protected path was not denied: $path");
    requireHttp(!str_contains($body, PRIVATE_MARKER) && !str_contains($body, DENIED_UPLOAD_MARKER),
        'protected fixture content was disclosed');
}
