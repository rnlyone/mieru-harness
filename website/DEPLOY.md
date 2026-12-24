# Deploy update.harness.mieru.or.id (and dsh-native.ruzman.my.id)

Sejak 1.5.0 Preview 0.4 aplikasi membaca `https://update.harness.mieru.or.id/update.json`
(cadangan: `dsh-native.ruzman.my.id`). Domain itu adalah parked domain dari mieru.or.id;
`.htaccess` di `domains/mieru.or.id/public_html` mengarahkan host itu ke folder
`public_html/harness-update/`. Setiap rilis, unggah isi `website/public` ke **kedua** tempat:
`harness-update/` (domain mieru.or.id) dan dsh-native.ruzman.my.id, karena aplikasi lama
masih membaca alamat lama. DMG dulu, `update.json` paling akhir.

Isi folder `website/public` adalah seluruh situsnya. Folder itu diisi oleh `./release.sh`.

DMG-nya sekitar 100 MB, jadi Cloudflare Pages (batas 25 MB per file) dan GitHub
Pages (batas 100 MB per file) tidak bisa dipakai. Domain `ruzman.my.id` sudah
memakai nameserver Hostinger, jadi langkah di bawah memakai Hostinger.

## Sekali saja

1. Di hPanel, buka Websites > ruzman.my.id > Subdomains, lalu buat `dsh-native`.
   Catat folder tujuannya.
2. Buka Security > SSL dan pastikan sertifikat untuk subdomain itu aktif.
   Aplikasi menolak sertifikat yang tidak valid.

## Setiap rilis

Sejak 1.5.0 Preview 0.7 hanya DMG Apple silicon (`-arm64`) dan Intel (`-x64`) yang diterbitkan;
tidak ada DMG universal. Di `releases.json`, `dmg`, `size` dan `sha256` milik Apple silicon, `x64` tautan Intel.

1. Naikkan versi di `Info.plist`, lalu jalankan `./release.sh "Catatan rilis"`.
2. Unggah isi `website/public` ke folder subdomain, termasuk `.htaccess` yang
   tersembunyi. Unggah `downloads/` lebih dulu dan `update.json` paling akhir,
   supaya aplikasi tidak ditawari DMG yang belum ada.
3. Periksa hasilnya. Nilai SHA-256 dari perintah kedua harus sama dengan yang ada
   di `update.json`:

   ```sh
   curl -i https://dsh-native.ruzman.my.id/update.json
   curl -s https://dsh-native.ruzman.my.id/downloads/DeepSeek-1.1.0-macos.dmg | shasum -a 256
   ```

Jangan mengganti DMG yang sudah terbit. Kalau ada yang salah, terbitkan versi baru.

## Halaman unduh harness.mieru.or.id

Halaman unduh bergaya getartcraft dengan logo ASCII, dalam tiga bahasa:
`/` (Inggris), `/id/` dan `/jp/`, masing-masing dengan halaman `releases/`.
Ia disajikan dari `domains/mieru.or.id/public_html/harness` (subdomain dari mieru.or.id).

**Sumber dan build.** Jangan sunting HTML di `website/harness` langsung; ia dihasilkan:

- `harness-src/build.py`: template halaman utama dan halaman rilis.
- `harness-src/strings/{en,id,jp}.json`: semua teks per bahasa.
- `harness-src/releases.json`: riwayat rilis, catatan dalam en/id/jp.
- `harness/assets/site.css`, `harness/assets/site.js`: dipakai bersama ketiga bahasa.

```
python3 website/harness-src/build.py
```

Naikkan `ASSET_V` di build.py setiap kali site.css atau site.js berubah, supaya cache browser ikut baru.

**Setiap rilis Mieru:** tambahkan entri di atas `releases.json` (versi, tanggal, ukuran,
sha256, URL DMG, catatan en/id/jp), jalankan build, lalu unggah HTML yang berubah.
Tanpa langkah ini halaman tetap membaca versi, ukuran, SHA-256 dan tautan DMG terbaru
dari `https://dsh-native.ruzman.my.id/update.json`. Catatan rilisnya hanya tampil di
halaman Indonesia, karena catatan di feed berbahasa Indonesia. Karena halaman membaca
feed itu, `.htaccess` di dsh-native mengirim `Access-Control-Allow-Origin: *` untuk
`update.json`; jangan dihapus.

**Pemilihan bahasa di `/`** (`harness/index.php`):

1. `?lang=en|id|jp` menyimpan cookie `mieru_lang` (setahun). Pemilih EN/ID/JP di bar juga menyetelnya.
2. Kalau ada cookie, cookie itu yang dipakai.
3. Kalau tidak, negara pengunjung dicari di database GeoIP server
   (`/usr/share/GeoIP/GeoIP2-Country.mmdb`) lewat `harness/lib/mmdb.php`. IP Indonesia
   dialihkan ke `/id/`, selain itu `en.html` disajikan.

`.htaccess` memblokir `lib/` dan mengalihkan `/en.html` ke `/`. Server lokal
`php -S` tidak membaca `.htaccess` dan tidak punya database GeoIP, jadi di lokal `/`
selalu berbahasa Inggris.

`?t=3200` di URL membekukan animasi pada satu frame untuk tangkapan layar.

## Statistik pengunjung dan unduhan (harness.mieru.or.id/admin/)

`harness/assets/site.js` mengirim kunjungan dan klik tautan `.dmg` ke `harness/api/visit.php`.
`harness/admin/` menampilkannya lewat `harness/api/stats.php`, dengan token yang sama seperti
mh-reports (hash-nya dibaca dari `config.php` milik mh-reports di akun hosting yang sama).

- Data: `domains/mieru.or.id/harness-stats/stats.sqlite`, di luar `public_html`. Jangan dihapus saat deploy.
- Tidak ada cookie dan IP tidak disimpan. ID pengunjung adalah hash dengan salt acak yang dibuang setiap hari.
- Pembaruan dari dalam aplikasi mengambil DMG langsung dari update.harness.mieru.or.id, jadi tidak terhitung.

Uji lokal: `MIERU_STATS_DIR=/tmp/stats MIERU_TOKEN_CONFIG=/tmp/config.php php -S 127.0.0.1:8793 -t website/harness`,
dengan `config.php` berisi `<?php return ['token_sha256' => '...'];`.

## Mesin pencari

- Halaman yang boleh tampil di pencarian hanya harness.mieru.or.id. Halaman di `website/public`
  (update.harness.mieru.or.id dan dsh-native.ruzman.my.id) bertanda `noindex`; jangan dihapus.
- Setelah mengunggah halaman yang berubah, beri tahu Bing, Yandex dan lainnya lewat IndexNow. Kuncinya memang publik:

  ```sh
  python3 website/indexnow.py
  ```

  Google tidak memakai IndexNow; pakai Search Console.
