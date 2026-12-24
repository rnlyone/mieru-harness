<?php
// GET /api/stats.php?days=30 (0 = everything) for /admin/. Needs the X-Reports-Token header:
// the same token as mh-reports.ruzman.my.id, whose config.php holds only its SHA-256.
require __DIR__ . '/lib.php';

$cfg = @include getenv('MIERU_TOKEN_CONFIG') ?: dirname(__DIR__, 4) . '/mh-reports.ruzman.my.id/public_html/api/config.php';
if (empty($cfg['token_sha256'])) reply(500, ['error' => 'Konfigurasi token tidak ditemukan di server.']);
$token = (string)($_SERVER['HTTP_X_REPORTS_TOKEN'] ?? '');
if ($token === '' || !hash_equals($cfg['token_sha256'], hash('sha256', $token))) {
    usleep(300000);
    reply(401, ['error' => 'Token salah.']);
}

try {
    $db = db();
    $days = max(0, min(3650, (int)($_GET['days'] ?? 30)));
    $today = date('Y-m-d');
    $first = $db->query('SELECT MIN(day) FROM events')->fetchColumn() ?: null;
    $from = $days ? date('Y-m-d', strtotime('-' . ($days - 1) . ' days')) : ($first ?? $today);

    $all = function (string $sql) use ($db, $from): array {
        $q = $db->prepare($sql);
        $q->execute([$from]);
        return $q->fetchAll();
    };
    // Visitor ids change every day, so DISTINCT over a period adds up each day's unique visitors.
    $sums = "COUNT(DISTINCT CASE WHEN kind = 'view' THEN visitor END) visitors, COALESCE(SUM(kind = 'view'), 0) views,
             COALESCE(SUM(kind = 'download'), 0) downloads, COUNT(DISTINCT CASE WHEN kind = 'download' THEN visitor END) downloaders";
    $byDay = array_column($all("SELECT day, $sums FROM events WHERE day >= ? GROUP BY day"), null, 'day');
    $series = [];
    for ($t = strtotime($from); ($d = date('Y-m-d', $t)) <= $today; $t = strtotime('+1 day', $t)) {
        $series[] = $byDay[$d] ?? ['day' => $d, 'visitors' => 0, 'views' => 0, 'downloads' => 0, 'downloaders' => 0];
    }
    reply(200, [
        'since' => $first,
        'from' => $from,
        'total' => $all("SELECT $sums FROM events WHERE day >= ?")[0],
        'today' => end($series),
        'series' => $series,
        'files' => $all("SELECT file name, COUNT(*) n FROM events WHERE day >= ? AND kind = 'download' GROUP BY file ORDER BY n DESC, name LIMIT 30"),
        'pages' => $all("SELECT page name, COUNT(DISTINCT visitor) n FROM events WHERE day >= ? AND kind = 'view' GROUP BY page ORDER BY n DESC, name LIMIT 30"),
        'refs' => $all("SELECT ref name, COUNT(DISTINCT visitor) n FROM events WHERE day >= ? AND kind = 'view' AND ref IS NOT NULL GROUP BY ref ORDER BY n DESC, name LIMIT 30"),
        'countries' => $all("SELECT COALESCE(country, '') name, COUNT(DISTINCT visitor) n FROM events WHERE day >= ? AND kind = 'view' GROUP BY country ORDER BY n DESC, name LIMIT 30"),
    ]);
} catch (Throwable $e) {
    error_log('mieru stats: ' . $e->getMessage());
    reply(500, ['error' => 'Statistik gagal dibaca.']);
}
