<?php
// harness.mieru.or.id/ : English by default, Indonesian visitors go to /id/.
// A language chosen in the switcher (cookie mieru_lang, or ?lang=) always wins.
$langs = ['en', 'id', 'jp'];
$secure = !empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off';

header('Vary: Cookie');
header('Cache-Control: private, no-cache');
header('X-LiteSpeed-Cache-Control: no-cache');

$lang = null;
if (isset($_GET['lang']) && in_array($_GET['lang'], $langs, true)) {
    $lang = $_GET['lang'];
    setcookie('mieru_lang', $lang, [
        'expires' => time() + 31536000, 'path' => '/', 'secure' => $secure, 'samesite' => 'Lax',
    ]);
} elseif (isset($_COOKIE['mieru_lang']) && in_array($_COOKIE['mieru_lang'], $langs, true)) {
    $lang = $_COOKIE['mieru_lang'];
} else {
    require __DIR__ . '/lib/mmdb.php';
    $lang = mieru_visitor_country() === 'ID' ? 'id' : 'en';
}

if ($lang !== 'en') {
    header('Location: /' . $lang . '/', true, 302);
    exit;
}
header('Content-Type: text/html; charset=utf-8');
readfile(__DIR__ . '/en.html');
