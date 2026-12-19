<?php
// POST https://mh-reports.ruzman.my.id/api/enterprise.php from the Enterprise form on
// harness.mieru.or.id. Stored with the reports as kind "enterprise", so
//   tools/reports.sh list new enterprise
// lists them. JSON (the page's script) answers 201 {"ok":true}; a plain form post (no
// script) is sent back to the page, which then shows its thank-you note.
require __DIR__ . '/lib.php';

const ENT_ORIGINS = ['https://harness.mieru.or.id'];
const ENT_RATE_PER_HOUR = 5;

$origin = (string)($_SERVER['HTTP_ORIGIN'] ?? '');
if (in_array($origin, ENT_ORIGINS, true)) {
    header('Access-Control-Allow-Origin: ' . $origin);
    header('Vary: Origin');
    header('Access-Control-Allow-Methods: POST, OPTIONS');
    header('Access-Control-Allow-Headers: Content-Type');
    header('Access-Control-Max-Age: 86400');
}
if ($_SERVER['REQUEST_METHOD'] === 'OPTIONS') { http_response_code(204); exit; }
if ($_SERVER['REQUEST_METHOD'] !== 'POST') reply(405, ['error' => 'POST the Enterprise form.']);
if ($origin !== '' && !in_array($origin, ENT_ORIGINS, true)) reply(403, ['error' => 'Send this from harness.mieru.or.id.']);

$len = (int)($_SERVER['CONTENT_LENGTH'] ?? 0);
if ($len <= 0 || $len > 20000) reply(413, ['error' => 'The request is empty or too large.']);
$json = stripos((string)($_SERVER['CONTENT_TYPE'] ?? ''), 'application/json') !== false;
if ($json) {
    $in = json_decode((string)file_get_contents('php://input', false, null, 0, 20001), true);
    if (!is_array($in)) reply(400, ['error' => 'Not a form.']);
} else {
    $in = $_POST;
}

function field(array $in, string $k, int $max): string {
    $v = $in[$k] ?? '';
    if (!is_string($v)) return '';
    $v = trim(preg_replace('/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u', '', $v) ?? '');
    return mb_substr($v, 0, $max);
}

function back(string $lang, bool $ok): void {
    $prefix = ['en' => '', 'id' => '/id', 'jp' => '/jp'][$lang] ?? '';
    header('Location: https://harness.mieru.or.id' . $prefix . '/enterprise/' . ($ok ? '#sent' : ''), true, 303);
    exit;
}

$lang = in_array($in['lang'] ?? '', ['en', 'id', 'jp'], true) ? $in['lang'] : 'en';
// Filled only by bots (the field is hidden): accept quietly, keep nothing.
if (field($in, 'website', 200) !== '') { if ($json) reply(201, ['ok' => true]); back($lang, true); }

$org = field($in, 'organisation', 160);
$name = field($in, 'name', 120);
$email = field($in, 'email', 160);
if ($org === '' || $name === '' || !filter_var($email, FILTER_VALIDATE_EMAIL)) {
    if ($json) reply(400, ['error' => 'Organisation, name and a valid e-mail are needed.']);
    back($lang, false);
}
$needs = $in['needs'] ?? [];
if (is_string($needs)) $needs = [$needs];
$needs = array_values(array_slice(array_map(fn($n) => mb_substr((string)$n, 0, 60), array_filter((array)$needs, 'is_string')), 0, 10));

$dir = data_dir();
@mkdir("$dir/rate", 0700, true);
$bucket = "$dir/rate/ent-" . sha1(($_SERVER['REMOTE_ADDR'] ?? '') . gmdate('YmdH'));
$count = (int)@file_get_contents($bucket);
if ($count >= ENT_RATE_PER_HOUR) { if ($json) reply(429, ['error' => 'Too many requests. Try again in an hour.']); back($lang, false); }
file_put_contents($bucket, (string)($count + 1), LOCK_EX);

$macs = field($in, 'macs', 40);
$r = [
    'schema' => 1,
    'kind' => 'enterprise',
    'title' => "Enterprise: $org" . ($macs !== '' ? " ($macs Macs)" : ''),
    'message' => field($in, 'message', 4000),
    'enterprise' => [
        'organisation' => $org,
        'name' => $name,
        'email' => $email,
        'macs' => $macs,
        'oldestMacOS' => field($in, 'oldest', 60),
        'needs' => $needs,
        'language' => $lang,
    ],
    'app' => ['version' => '', 'arch' => ''],
    'system' => ['os' => ''],
];
$r['id'] = gmdate('Ymd-His') . '-' . bin2hex(random_bytes(3));
$r['receivedAt'] = gmdate('c');
$r['status'] = 'new';
$r['signature'] = substr(sha1('enterprise|' . strtolower($email)), 0, 10);
$r['userAgent'] = substr((string)($_SERVER['HTTP_USER_AGENT'] ?? ''), 0, 120);
save_report($r);
if ($json) reply(201, ['ok' => true]);
back($lang, true);
