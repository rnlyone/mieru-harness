<?php
// POST /api/visit.php from assets/site.js: {"kind":"view"|"download","page":"/id/","ref":"google.com","file":"Mieru-….dmg"}
// Always answers without a body; a visitor never notices whether it was counted.
require __DIR__ . '/lib.php';
require dirname(__DIR__) . '/lib/mmdb.php';

if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'POST') reply(405);
$origin = parse_url((string)($_SERVER['HTTP_ORIGIN'] ?? ''));
$from = ($origin['host'] ?? '') . (isset($origin['port']) ? ':' . $origin['port'] : '');
if ($from === '' || $from !== ($_SERVER['HTTP_HOST'] ?? '')) reply(403);
$ua = (string)($_SERVER['HTTP_USER_AGENT'] ?? '');
if ($ua === '' || preg_match('/bot|crawl|spider|slurp|headless|lighthouse|preview|curl|wget|python/i', $ua)) reply(204);

$in = json_decode((string)file_get_contents('php://input', false, null, 0, 2000), true);
$kind = $in['kind'] ?? '';
$page = $in['page'] ?? '';
$ref = $in['ref'] ?? '';
$file = $in['file'] ?? '';
if (!in_array($kind, ['view', 'download'], true) || !is_string($page) || !preg_match('#^/[a-z0-9/_-]{0,60}$#D', $page)) reply(400);
if ($kind === 'download' && (!is_string($file) || !preg_match('/^Mieru-[\w.-]{1,60}\.dmg$/D', $file))) reply(400);
if (!is_string($ref) || !preg_match('/^[a-z0-9.-]{1,100}$/D', $ref)) $ref = '';

try {
    $db = db();
    $day = date('Y-m-d');
    $who = visitor_id($db, $day);
    $q = $db->prepare('SELECT COUNT(*) n, SUM(kind = \'download\' AND file = ? AND at > ?) again FROM events WHERE visitor = ?');
    $q->execute([$file, time() - 60, $who]);
    $seen = $q->fetch();
    // One browser can't inflate the numbers, and a double click is one download.
    if ($seen['n'] < 300 && !($kind === 'download' && $seen['again'])) {
        $db->prepare('INSERT INTO events (at, day, kind, visitor, page, file, ref, country) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
           ->execute([time(), $day, $kind, $who, $page, $kind === 'download' ? $file : null, $ref ?: null, mieru_visitor_country()]);
    }
} catch (Throwable $e) {
    error_log('mieru visit: ' . $e->getMessage());
    reply(500);
}
reply(204);
