<?php
// POST https://mh-reports.ruzman.my.id/api/report.php with a Mieru report (JSON).
// Answers 201 {"ok":true,"id":"…"}. Open to the app; size- and rate-limited.
require __DIR__ . '/lib.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') reply(405, ['error' => 'POST a Mieru report as JSON.']);
$len = (int)($_SERVER['CONTENT_LENGTH'] ?? 0);
if ($len <= 0 || $len > MAX_BODY) reply(413, ['error' => 'The report is empty or too large.']);
$raw = file_get_contents('php://input', false, null, 0, MAX_BODY + 1);
$r = json_decode((string)$raw, true);
if (!is_array($r) || ($r['schema'] ?? null) !== 1 || !in_array($r['kind'] ?? '', KINDS, true) || !is_array($r['app'] ?? null)) {
    reply(400, ['error' => 'This is not a Mieru report.']);
}

// Rate limit by a hash of the address and the hour; the address itself is not kept.
$dir = data_dir();
@mkdir("$dir/rate", 0700, true);
$bucket = "$dir/rate/" . sha1(($_SERVER['REMOTE_ADDR'] ?? '') . gmdate('YmdH'));
$count = (int)@file_get_contents($bucket);
if ($count >= RATE_PER_HOUR) reply(429, ['error' => 'Too many reports from this network. Try again in an hour.']);
file_put_contents($bucket, (string)($count + 1), LOCK_EX);
if (random_int(1, 40) === 1) {
    foreach (glob("$dir/rate/*") ?: [] as $f) if (filemtime($f) < time() - 7200) @unlink($f);
}

$r['id'] = gmdate('Ymd-His') . '-' . bin2hex(random_bytes(3));
$r['receivedAt'] = gmdate('c');
$r['status'] = 'new';
$r['signature'] = signature($r);
$r['userAgent'] = substr((string)($_SERVER['HTTP_USER_AGENT'] ?? ''), 0, 120);
save_report($r);
reply(201, ['ok' => true, 'id' => $r['id']]);
