<?php
// Shared by visit.php (writes) and stats.php (reads): visits and download clicks in one
// SQLite file outside public_html. No cookies, and no IP address is ever stored.
declare(strict_types=1);
date_default_timezone_set('Asia/Jakarta');   // a "day" in the numbers is a day in WIB

function db(): PDO {
    // domains/mieru.or.id/harness-stats on the server; the variable is for local tests.
    $dir = getenv('MIERU_STATS_DIR') ?: dirname(__DIR__, 3) . '/harness-stats';
    if (!is_dir($dir)) @mkdir($dir, 0700, true);
    $db = new PDO("sqlite:$dir/stats.sqlite", null, null, [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION, PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC]);
    $db->exec('PRAGMA busy_timeout = 3000');
    $db->exec('CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY, at INTEGER NOT NULL, day TEXT NOT NULL, kind TEXT NOT NULL,
        visitor TEXT NOT NULL, page TEXT NOT NULL, file TEXT, ref TEXT, country TEXT)');
    $db->exec('CREATE INDEX IF NOT EXISTS events_day ON events (day, kind)');
    $db->exec('CREATE INDEX IF NOT EXISTS events_visitor ON events (visitor)');
    $db->exec('CREATE TABLE IF NOT EXISTS salts (day TEXT PRIMARY KEY, salt TEXT NOT NULL)');
    return $db;
}

/** The same browser on the same day gives the same id. The day's random salt is deleted
 *  once the day is over, so an id can't be traced back to an address or followed across days. */
function visitor_id(PDO $db, string $day): string {
    $db->prepare('INSERT OR IGNORE INTO salts VALUES (?, ?)')->execute([$day, bin2hex(random_bytes(16))]);
    $db->prepare('DELETE FROM salts WHERE day < ?')->execute([$day]);
    $q = $db->prepare('SELECT salt FROM salts WHERE day = ?');
    $q->execute([$day]);
    return substr(hash('sha256', $q->fetchColumn() . '|' . ($_SERVER['REMOTE_ADDR'] ?? '') . '|' . ($_SERVER['HTTP_USER_AGENT'] ?? '')), 0, 20);
}

function reply(int $status, ?array $body = null): void {
    http_response_code($status);
    header('Cache-Control: no-store');
    header('X-LiteSpeed-Cache-Control: no-cache');
    header('X-Robots-Tag: noindex');
    header('X-Content-Type-Options: nosniff');
    if ($body !== null) {
        header('Content-Type: application/json; charset=utf-8');
        echo json_encode($body, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
    }
    exit;
}
