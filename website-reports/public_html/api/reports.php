<?php
// Reading and triaging reports. Every request needs the X-Reports-Token header.
//   GET  reports.php                      newest first; ?status=new&kind=crash&limit=50
//   GET  reports.php?id=ID                one report in full
//   POST reports.php?id=ID  {"status":"fixed","resolution":"Fixed in 1.3.1"}
require __DIR__ . '/lib.php';
require_token();

$id = (string)($_GET['id'] ?? '');
if ($id !== '') {
    if (!valid_id($id) || !is_file(report_path($id))) reply(404, ['error' => 'No such report.']);
    $r = json_decode((string)file_get_contents(report_path($id)), true);
    if ($_SERVER['REQUEST_METHOD'] === 'POST') {
        $patch = json_decode((string)file_get_contents('php://input'), true) ?: [];
        if (isset($patch['status'])) {
            if (!in_array($patch['status'], STATUSES, true)) reply(400, ['error' => 'status must be one of ' . implode(', ', STATUSES)]);
            $r['status'] = $patch['status'];
        }
        if (isset($patch['resolution'])) $r['resolution'] = mb_substr((string)$patch['resolution'], 0, 2000);
        $r['history'][] = ['at' => gmdate('c'), 'status' => $r['status'], 'resolution' => $r['resolution'] ?? ''];
        save_report($r);
        reply(200, ['ok' => true, 'report' => summary($r)]);
    }
    reply(200, $r);
}

$status = (string)($_GET['status'] ?? '');
$kind = (string)($_GET['kind'] ?? '');
$limit = max(1, min(500, (int)($_GET['limit'] ?? 100)));
$files = glob(data_dir() . '/reports/*.json') ?: [];
rsort($files);
$out = [];
$bySignature = [];
foreach ($files as $f) {
    $r = json_decode((string)file_get_contents($f), true);
    if (!is_array($r)) continue;
    $s = summary($r);
    $bySignature[$s['signature']] = ($bySignature[$s['signature']] ?? 0) + 1;
    if ($status !== '' && $s['status'] !== $status) continue;
    if ($kind !== '' && $s['kind'] !== $kind) continue;
    if (count($out) < $limit) $out[] = $s;
}
foreach ($out as &$s) $s['sameSignature'] = $bySignature[$s['signature']] ?? 1;
reply(200, ['total' => count($files), 'shown' => count($out), 'reports' => $out]);
