<?php
// Shared code for the Mieru report endpoints. Reports are JSON files, one per report,
// kept outside public_html when the account allows it.
declare(strict_types=1);

const MAX_BODY = 700000;      // bytes; a crash report with its .ips fits
const RATE_PER_HOUR = 30;     // reports per address per hour
const KINDS = ['error', 'crash', 'harness-exit', 'manual'];
const STATUSES = ['new', 'seen', 'fixing', 'fixed', 'wontfix', 'duplicate'];

function data_dir(): string {
    $outside = dirname(__DIR__, 2) . '/reports-data';
    if (is_dir($outside) || @mkdir($outside, 0700, true)) return $outside;
    $inside = dirname(__DIR__) . '/data';
    if (!is_dir($inside)) @mkdir($inside, 0700, true);
    if (!file_exists("$inside/.htaccess")) file_put_contents("$inside/.htaccess", "Require all denied\nDeny from all\n");
    return $inside;
}

function reply(int $status, array $body): void {
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store');
    header('X-Content-Type-Options: nosniff');
    echo json_encode($body, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT);
    exit;
}

/** Reading reports needs the token whose SHA-256 is in config.php, sent as X-Reports-Token. */
function require_token(): void {
    $cfg = require __DIR__ . '/config.php';
    $token = $_SERVER['HTTP_X_REPORTS_TOKEN'] ?? '';
    if ($token === '' || !hash_equals($cfg['token_sha256'], hash('sha256', $token))) {
        usleep(300000);
        reply(401, ['error' => 'A valid X-Reports-Token header is required.']);
    }
}

/** Reports with the same kind and title (numbers and addresses ignored) share a signature. */
function signature(array $r): string {
    $t = strtolower((string)($r['title'] ?? ''));
    $t = preg_replace('/0x[0-9a-f]+|\b[0-9a-f]{8,}\b|\d+/', '#', $t);
    return substr(sha1(($r['kind'] ?? '') . '|' . $t), 0, 10);
}

function valid_id(string $id): bool { return (bool)preg_match('/^\d{8}-\d{6}-[0-9a-f]{6}$/', $id); }

function report_path(string $id): string { return data_dir() . "/reports/$id.json"; }

function save_report(array $r): void {
    @mkdir(data_dir() . '/reports', 0700, true);
    file_put_contents(report_path($r['id']), json_encode($r, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT), LOCK_EX);
}

function summary(array $r): array {
    return [
        'id' => $r['id'] ?? '',
        'receivedAt' => $r['receivedAt'] ?? '',
        'kind' => $r['kind'] ?? '',
        'title' => $r['title'] ?? '',
        'code' => $r['code'] ?? '',
        'version' => $r['app']['version'] ?? '',
        'arch' => $r['app']['arch'] ?? '',
        'os' => $r['system']['os'] ?? '',
        'status' => $r['status'] ?? 'new',
        'signature' => $r['signature'] ?? '',
        'note' => mb_substr((string)($r['note'] ?? ''), 0, 200),
        'resolution' => $r['resolution'] ?? '',
    ];
}
