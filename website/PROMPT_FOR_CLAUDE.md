# Prompt: build dsh-native.ruzman.my.id (DeepSeek update server)

Kamu diminta membuat situs statis di **`dsh-native.ruzman.my.id`** yang berfungsi
sebagai **update server** untuk aplikasi macOS bernama **DeepSeek**.

Aplikasi DeepSeek (versi saat ini **1.0.0**) punya fitur "Check for Updates…"
yang mengambil satu file JSON dari situs ini, membandingkan versi, lalu mengunduh
DMG terbaru. Tugasmu hanya menyediakan file-file statis di bawah ini. Tidak ada
backend/database yang diperlukan.

## Syarat wajib (hard requirement dari app)

1. **HTTPS.** Situs harus punya sertifikat TLS valid (bukan self-signed). App
   memakai `URLSession`, dan koneksi akan gagal kalau sertifikatnya tidak valid.
2. **Static file hosting.** Cukup host file statis (Cloudflare Pages, GitHub
   Pages, Netlify, Vercel, atau nginx di VPS). Pastikan bisa menyajikan file
   `.dmg` yang besar (puluhan–ratusan MB) dan `.json`.
3. **MIME type yang benar:**
   - `.json` → `application/json`
   - `.dmg` → `application/octet-stream` (atau `application/x-apple-diskimage`)

## Endpoint yang harus ada

### 1. `GET /update.json`

File inilah yang dibaca app. Format **persis** seperti di bawah (schema v1):

```json
{
  "schemaVersion": 1,
  "latest": {
    "version": "1.1.0",
    "notes": "Perbaikan bug dan startup lebih cepat.",
    "releasedAt": "2026-12-18T00:00:00Z",
    "minMacOS": "13.5",
    "downloads": {
      "macos-universal": "https://dsh-native.ruzman.my.id/downloads/DeepSeek-1.1.0-macos.dmg"
    },
    "sha256": {
      "macos-universal": "<64 digit hex, hasil shasum -a 256>"
    }
  }
}
```

File ini dibuat otomatis oleh `./release.sh`, jadi tidak perlu ditulis tangan.

Field yang dibaca app (sisanya boleh ada, tidak apa):

| Field | Wajib | Tipe | Keterangan |
|---|---|---|---|
| `latest.version` | ✅ | string | Versi semantik `major.minor.patch` (mis. `1.1.0`). Harus **lebih besar** dari versi app yang jalan supaya muncul notifikasi update. |
| `latest.notes` | ❌ | string | Changelog singkat yang ditampilkan di dialog update. |
| `latest.downloads.macos-universal` | ❌* | string | URL absolut HTTPS ke file DMG. |
| `latest.downloads.macos-arm64` / `macos-x64` | ❌ | string | URL per-arsitektur (fallback). |
| `latest.sha256.<key yang sama>` | ❌** | string | SHA-256 file DMG. Dibaca mulai app 1.1.0. |
| `latest.minMacOS` | ❌ | string | Mulai app 1.1.0, update tidak ditawarkan di macOS yang lebih lama dari ini. |

\* Minimal salah satu dari `macos-universal`, `macos-arm64`, atau `macos-x64`
harus ada supaya tombol "Download & Install" berfungsi. App memilih
`macos-universal` dulu, lalu yang sesuai arsitektur Mac-nya.

\*\* Tanpa `sha256`, app tidak memasang otomatis. DMG hanya diunduh dan dibuka
supaya pengguna menyeretnya sendiri.

**PENTING:** struktur JSON harus tetap `{ "latest": { "version": ..., "downloads": { ... } } }`.
Jangan mengubah nama key `latest`, `version`, `downloads`, `macos-universal`,
`macos-arm64`, `macos-x64`, atau `notes`.

### 2. `GET /downloads/DeepSeek-<version>-macos.dmg`

File DMG installer. Nama file mengikuti pola `DeepSeek-<version>-macos.dmg`,
contoh `DeepSeek-1.1.0-macos.dmg`. URL di `update.json` harus menunjuk ke file
yang benar-benar ada di sini.

### 3. `GET /` (opsional)

Landing page sederhana (nama app, link download DMG terbaru, link `update.json`).
Tidak memengaruhi updater; hanya untuk pengunjung manusia.

## Aturan versi & rilis

- App saat ini **1.0.0**. Supaya muncul "Update available", isi
  `latest.version` dengan nilai **lebih besar**, misal `1.1.0`.
- Setiap rilis baru: (a) upload DMG baru ke `/downloads/`, (b) naikkan
  `latest.version`, (c) update `latest.notes` dan `releasedAt`.
- Jangan pernah menurunkan `version`; app hanya menawarkan update kalau versi
  di feed **lebih tinggi** dari versi terpasang.
- Jaga agar `update.json` selalu valid JSON (tanpa komentar, tanpa trailing comma).

## Struktur direktori situs (contoh)

```
/
├── index.html
├── update.json
└── downloads/
    ├── DeepSeek-1.0.0-macos.dmg
    └── DeepSeek-1.1.0-macos.dmg
```

## Catatan tambahan

- Tidak perlu CORS karena app fetch lewat `URLSession` (native), bukan browser.
- Tidak perlu autentikasi/API key.
- Boleh menambahkan `appcast.xml` (Sparkle) nanti, tapi **bukan** kebutuhan saat
  ini; app saat ini membaca `update.json`.

Tuliskan: file `update.json` (versi `latest.version = 1.1.0` sebagai contoh),
`index.html` sederhana, dan langkah deploy untuk host pilihanmu.
