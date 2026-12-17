# Runbook OJS 3.5.0-7

OJS berjalan sebagai PHP-FPM, Nginx, dan satu scheduler. Database adalah **PostgreSQL 17 eksternal yang sudah disediakan**. Compose ini tidak memasang PostgreSQL, reverse proxy publik, atau tunnel. Jangan arahkan uji lokal ke database produksi.

## VM ARM64 dengan dua berkas

Gunakan `deploy/docker-compose.yml` dan salin `deploy/ojs.env.example` menjadi `.env` dengan izin 0600. Varian ini khusus untuk `global-postgres:5432` pada Docker network `shared-network` di VM yang sama. Lalu lintas database pada varian ini tidak terenkripsi. Batasi jaringan ke container tepercaya. Siapkan role dan database OJS khusus terlebih dahulu. Login ke GHCR dengan akses baca jika paket privat. Gunakan dua digest dari satu publikasi sukses dan isi rahasia sesuai contoh. Simpan salinan terenkripsi nilai app key dan salt.

```bash
docker compose pull
docker compose up -d
```

Layanan prepare dan bootstrap berjalan sampai selesai. PHP, Nginx dan scheduler terus berjalan. Bootstrap hanya membuat situs bila database kosong dan OJS_INSTALL_IF_EMPTY=yes. Instalasi lama harus cocok dengan versi OJS yang dituju. Setelah pemasangan pertama ubah opsi itu ke no dan kosongkan password instalasi. Simpan file .env di luar Git. Lindungi volume ojs_keys dan container sementara yang selesai. Pada pembaruan image ganti kedua digest, tarik image, lalu jalankan perintah yang sama. Untuk rotasi rahasia gunakan --force-recreate setelah backup. Hindari down -v. Panduan compose.yml di bawah berlaku untuk varian TLS dan instalasi manual.

## Citra dan versi rilis

| Paket GHCR | Fungsi |
| --- | --- |
| ghcr.io/raflyherdianto/ojs-php-base | Lapisan PHP-FPM dan ekstensi, dipakai saat membangun aplikasi; bukan layanan Compose. |
| ghcr.io/raflyherdianto/ojs-php | OJS lengkap, dipakai oleh php, scheduler, dan perintah install. |
| ghcr.io/raflyherdianto/ojs-nginx | Proxy FastCGI dan aset statis dari rilis aplikasi yang sama. |

Citra rilis berpasangan: catat nomor rilis, revisi sumber, digest masing-masing, arsitektur, dan hasil uji. Untuk penerapan, gunakan dua digest GHCR dari rilis yang sama, bukan tag latest atau tag yang bisa dipindah. Jika paket privat, gunakan akses registry baca-saja bagi host penerapan. Lihat [panduan GHCR](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry).

Publikasi default dijalankan manual oleh operator dari GitHub Actions: di raflyherdianto/ojs pada branch main, jalankan workflow_dispatch dengan publish=true (default false). Jika pemilik repositori sengaja ingin promosi pada push ke main, set repository variable OJS_PUBLISH_ON_MAIN=true. Pull request dan fork tidak memublikasikan citra. Opsi ini tetap mensyaratkan semua tes, pemeriksaan native ARM64, dan gerbang Trivy lulus; tidak melewati kegagalan atau izin GHCR. Kosongkan atau ubah variabel dari true untuk kembali ke mode manual. Jangan mengaktifkannya saat memverifikasi runbook ini.

PHP produksi menggunakan seri **8.4 FPM** karena versi paket dalam tarball OJS ini menolak PHP 8.5. Pemeriksa Composer menggunakan PHP yang benar-benar berjalan dan membaca tiga set vendor tanpa mengubahnya. Penggantian versi PHP memerlukan evaluasi dependensi rilis dan uji ulang; jangan menonaktifkan pemeriksa platform Composer atau memodifikasi vendor. Ambil pembaruan patch 8.4 lewat build, uji, scan, dan penerbitan digest baru. Jangan mengganti citra aktif langsung dengan base tag mutabel.

## Temuan audit yang masih berlaku

Audit dependensi sebelum penerapan melaporkan advisory pada **19 paket inti** dan **3 paket PayPal**. Angka itu menghitung paket yang ditandai, bukan jumlah advisory/CVE; satu paket dapat mempunyai beberapa temuan. Pemeriksaan kompatibilitas PHP adalah uji berbeda: dari **138 entri paket terpasang**, **131** mendeklarasikan batas versi PHP. PHP 8.4.28 memenuhi 131 batas tersebut; PHP 8.5.13 ditolak oleh ezyang/htmlpurifier 4.18.0, mpdf/mpdf 8.2.5, dan moneyphp/money 4.6.0.

Contohnya, Laravel Framework 12.65.0 berada dalam rentang [GHSA-f9x3-7vq9-cph6](https://github.com/laravel/framework/security/advisories/GHSA-f9x3-7vq9-cph6); rilis perbaikan untuk cabang 12 mulai 12.68.0. Advisory itu spesifik pada TokenGuard dan kondisi MySQL/MariaDB tertentu. PostgreSQL mengurangi keberlakuan skenario tersebut, tetapi bukan bukti paket aman dan tidak menghapus advisory lain. Prioritaskan rilis OJS atau plugin upstream yang menyertakan perbaikan kompatibel. Setelah memperbarui, tinjau ulang advisory, bangun kembali, tes, dan scan ulang sebelum mempromosikan digest. Jangan mengubah vendor tarball atau meloloskan temuan kritis dengan mengganti konfigurasi scanner.

Status paket ini: workflow publikasi disiapkan, tetapi keberhasilan smoke lokal tidak berarti bahwa CI native ARM64, hasil Trivy, atau publikasi GHCR telah diverifikasi. Temuan HIGH/CRITICAL yang dicakup gerbang rilis dapat menghentikan promosi; tidak ada pengecualian otomatis. Tunggu hasil CI aktual dan remediasi yang disetujui sebelum menandai siap rilis atau memakai digest di VM.

## Prasyarat PostgreSQL dan file rahasia

1. Gunakan satu database kosong khusus OJS dan satu peran login khusus. Peran aplikasi bukan superuser, tidak bisa membuat database/peran, tidak bisa replikasi atau bypass RLS, dan tidak mewarisi keanggotaan yang menaikkan hak. DBA tetap memiliki database; OJS hanya perlu CONNECT dan hak USAGE/CREATE pada skema public yang dikhususkan untuk aplikasinya serta hak objek yang dibuatnya. Jangan beri akses ke database atau skema aplikasi lain.
2. Untuk mode default verify-full, DNS alias postgres pada jaringan Docker eksternal shared-network harus menunjuk ke endpoint PostgreSQL yang benar. Server wajib ber-TLS dengan SAN DNS postgres dan rantai CA yang dipercaya aplikasi. Batasi pg_hba/firewall untuk peran, database, dan alamat klien yang ditentukan. Untuk koneksi TCP tersebut gunakan aturan hostssl dengan autentikasi SCRAM; jangan sisakan aturan yang mengizinkan koneksi plaintext ke database ini. Pastikan hostname yang dipakai saat login cocok sertifikat; jangan mengganti verify-full dengan require agar sertifikat yang keliru lolos. Lihat [verifikasi TLS PostgreSQL 17](https://www.postgresql.org/docs/17/libpq-ssl.html).
3. Pakai direktori rahasia di luar checkout dan di luar jalur HTTP. Seluruh file harus dapat dibaca oleh UID/GID **10001:10001** di kontainer. Untuk bind mount Docker Compose biasa, siapkan pemilik atau ACL dan mode pada host, misalnya mode 0400 milik UID 10001 jika sesuai provisioning. Jangan membuat file produksi dapat dibaca semua pengguna atau mengandalkan Compose untuk mengubah pemilik file mount. Jika memakai user namespace/rootless, gunakan ID host yang dipetakan. Jangan simpan nilainya di .env, variabel CLI, riwayat shell, tiket, atau Git. Lihat [rahasia Compose](https://docs.docker.com/compose/how-tos/use-secrets/).

Contoh pembuatan role oleh DBA, hanya pada server dan database tujuan yang sudah diverifikasi. Atur kata sandi dengan \password pada sesi psql yang terlindungi, bukan dengan string kata sandi di perintah shell:

```sql
CREATE ROLE ojs LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
\password ojs
CREATE DATABASE ojs;
REVOKE ALL ON DATABASE ojs FROM PUBLIC;
GRANT CONNECT ON DATABASE ojs TO ojs;
\connect ojs
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO ojs;
ALTER ROLE ojs IN DATABASE ojs SET search_path = public;
```

| File pada direktori OJS_SECRET_DIR | Pemakai |
| --- | --- |
| db_password | Kata sandi role PostgreSQL yang sudah ada, 1–1024 byte UTF-8 tanpa karakter kontrol atau baris baru (termasuk di akhir file) dalam satu baris, tanpa pembatas tag PHP `<?` atau `?>`. Spasi dipertahankan. Gunakan kata sandi panjang dan acak untuk role baru. |
| app_key | Satu baris base64: disusul 32 byte acak dalam Base64. Pertahankan selama instalasi masih digunakan. |
| salt | Random minimal 32 karakter yang valid. Pertahankan bersama app_key; jangan regenerasi saat restart atau rollback. |
| db_ca.pem | Rantai CA PEM untuk mode default verify-full; jangan dipasang untuk local-plaintext. |
| install_admin_password | Kata sandi admin awal, 16–72 karakter cetak; hanya dipasang pada kontainer install. |

Konfigurasi nonrahasia berada di file env terpisah dari checkout, misalnya:

```dotenv
OJS_PHP_IMAGE=ghcr.io/raflyherdianto/ojs-php@sha256:DIGEST_PHP
OJS_NGINX_IMAGE=ghcr.io/raflyherdianto/ojs-nginx@sha256:DIGEST_NGINX
OJS_SECRET_DIR=/path/host/ke/rahasia-ojs
OJS_DB_NAME=ojs
OJS_DB_USER=ojs
OJS_HTTP_PORT=8080
OJS_INSTALL_ADMIN_USERNAME=ojsadmin
OJS_INSTALL_ADMIN_EMAIL=admin@example.invalid
```

Ganti semua placeholder dengan nilai yang disetujui. Jangan jalankan blok ini sebagai skrip. Gunakan file env dan directory bundle rilis yang eksplisit; hindari terpilihnya .env lokal yang salah.

## Opsi khusus VM yang sama: PostgreSQL tanpa TLS

Default tetap **verify-full** ke **postgres:5432** dengan CA. Opsi ini tidak otomatis aktif saat TLS gagal. Gunakan **local-plaintext** hanya jika OJS dan PostgreSQL `global-postgres` benar-benar berada pada VM yang sama, di jaringan Docker eksternal `shared-network` yang terbatas pada kontainer tepercaya. Lalu lintas PostgreSQL dalam opsi ini tidak terenkripsi dan tidak memverifikasi identitas server. Jangan gunakan lintas VM, host, jaringan publik, atau pada shared-network yang anggotanya tidak dipercaya. HTTPS publik OJS tetap wajib.

Di **bundle Compose terpisah untuk VM tersebut**, teruskan ketiga variabel berikut ke layanan PHP, scheduler, dan installer. Mengisi file env saja tidak cukup bila Compose tidak meneruskannya:

```dotenv
OJS_DB_TRANSPORT=local-plaintext
OJS_DB_HOST=global-postgres
OJS_DB_PORT=5432
```

Jangan tetapkan `OJS_DB_CA_FILE` atau `PGSSLROOTCERT`, dan jangan mount `/run/secrets/ojs_db_ca` pada opsi ini. Tetap gunakan file rahasia untuk kata sandi PostgreSQL, app key dan salt. Preflight memerlukan `pg_stat_ssl.ssl = false` untuk koneksi itu; `verify-full` tetap memerlukan `true`. Bila kebijakan PostgreSQL yang sudah ada menolak koneksi tanpa TLS, hentikan dan gunakan jalur TLS yang disetujui; opsi ini tidak mengubah konfigurasi, aturan akses, atau publikasi port PostgreSQL. Compose asli tetap untuk jalur TLS.

## Pasang awal tanpa jaringan publik dengan Compose dari root proyek

Pada VM tujuan, gunakan bundle rilis Compose dan digest GHCR yang telah diuji. Volume bernama baru dapat diinisialisasi dari direktori citra yang sudah disiapkan untuk UID/GID 10001:10001. Untuk volume yang dipulihkan atau diprovisikan sendiri, verifikasi kepemilikan dan izin file aplikasi secara terarah sebelum memulai: area tulis hanya private, public, cache, dan soket FPM. Jangan menjalankan chmod/chown rekursif terhadap checkout, path host bersama, atau volume yang belum dipastikan identitasnya. Buat cadangan dahulu dan koreksi hanya direktori/data OJS yang ditetapkan; gunakan pemetaan UID yang benar bila Docker rootless atau memakai user namespace.

1. Pada host tujuan yang benar, verifikasi shared-network, endpoint yang sesuai mode, ketepatan database, dan skema kosong sebelum instalasi. Untuk verify-full, verifikasi juga sertifikat PostgreSQL. Pastikan tunnel/reverse proxy belum meneruskan lalu lintas publik. 
2. Tarik citra PHP dan Nginx dari digest yang ditetapkan. Tinjau Compose dengan file env tujuan. Periksa resolved image penuh, bind Nginx 127.0.0.1, volume persisten, dan aturan CA sesuai mode. Jangan menyalin hasil inspeksi yang berisi data sensitif ke obrolan.
3. Jalankan CLI install secara eksplisit. Jangan gunakan browser installer atau mencoba ulang pada skema yang sudah berisi data. Bila installer gagal setelah membuat sebagian skema, hentikan; periksa sebabnya, lalu pulihkan dari cadangan yang konsisten atau gunakan database kosong baru yang sudah disetujui. Jangan mengosongkan database otomatis.

```sh
envfile=/path/host/ojs-release.env
docker compose --env-file "$envfile" config --images
docker compose --env-file "$envfile" --profile tools pull
docker compose --env-file "$envfile" --profile tools run --rm --no-deps install
docker compose --env-file "$envfile" up -d --no-build --pull never --wait php nginx scheduler
docker compose --env-file "$envfile" ps
curl --fail --silent --show-error \
  --header 'Host: ojs.digitalpapyruspublishing.com' \
  http://127.0.0.1:8080/healthz
```

Sesuaikan port health check dengan OJS_HTTP_PORT. Selesaikan verifikasi lokal (akses situs, login dan reset sandi sesuai konfigurasi email, unggah berkas, akses berkas privat lewat OJS, PDF viewer dan tugas scheduler) sebelum membuka edge. Installer offline tidak mengunduh dataset ROR/GeoIP; pencarian organisasi atau pengayaan GeoIP dapat belum lengkap hingga kebijakan data jaringan dan pengisian datanya disetujui.

## Tunnel dan HTTPS

URL aplikasi adalah **https://ojs.digitalpapyruspublishing.com**. Nginx origin hanya dipublikasikan pada 127.0.0.1; jangan ubah ke 0.0.0.0. Gunakan edge/tunnel pada host yang sama untuk meneruskan HTTPS publik ke http://127.0.0.1:8080 dengan Host kanonis. Edge menerbitkan sertifikat HTTPS dan mengalihkan HTTP ke HTTPS; konfigurasi ini tidak menganggap X-Forwarded-Host mentah dari klien sebagai otoritas. Jika tunnel berjalan di kontainer terpisah, loopback kontainer bukan loopback host: rancang akses internal yang disengaja; jangan membuka origin ke Internet sebagai jalan pintas.

Pastikan koneksi internet publik berhenti di edge dan port PostgreSQL/FPM tidak dipublikasikan. Jalankan satu scheduler per database; jangan menyalakan stack kedua ke database dan volume yang sama untuk uji atau rollback. Jaga volume privat ojs_private di luar webroot; ojs_public terbatas untuk aset publik dan dipasang read-only pada Nginx. Cache dan soket FPM bukan sumber data cadangan.

## Pembaruan, cadangan, dan rollback

- **Sebelum rilis:** Bekukan pasangan digest sebelumnya, konfigurasi rilis, versi PostgreSQL, dan versi skema OJS. Nonaktifkan penerusan edge bila perlu, hentikan scheduler dan penulisan aplikasi saat mengambil snapshot konsisten. Cadangkan database PostgreSQL (misalnya pg_dump format custom), volume ojs_private dan ojs_public, beserta referensi konfigurasi dan cadangan file rahasia terenkripsi. Simpan cadangan di tempat terpisah dan uji restore pada database dan volume yang baru dan terisolasi. Ikuti [panduan pg_dump PostgreSQL 17](https://www.postgresql.org/docs/17/app-pgdump.html).
- **Perubahan yang tidak memigrasikan skema:** Jika versi skema dan data kompatibel, ganti kedua referensi image ke dua digest kandidat, tarik, jalankan ulang tanpa build, dan verifikasi. Bila gagal, kembalikan kedua referensi ke digest sebelumnya dan verifikasi data yang sudah ditulis masih kompatibel.
- **Perubahan yang memigrasikan skema:** Uji lebih dahulu dengan salinan dataset di staging privat, termasuk restore dan rollback. Jadwalkan jendela pemeliharaan. Jangan pakai layanan install untuk upgrade. Gunakan prosedur migrasi OJS yang sesuai untuk pasangan versi sumber/tujuan dengan mekanisme upgrade terpisah yang telah diuji. Compose ini tidak menjalankan migrasi otomatis dan tidak menyediakan migrasi production one-click. Jangan membuka edge sampai uji skema, login, dan file berhasil.
- **Rollback setelah skema berubah:** Jangan hanya menukar digest dan meletakkan biner lama di depan skema yang lebih baru. Hentikan trafik dan scheduler, pulihkan database **dan** file dari titik konsisten yang sama, pasang kembali konfigurasi/kunci yang sesuai, jalankan pasangan digest sebelumnya, lalu uji sebelum membuka trafik. Catat data apa yang berubah sejak snapshot; pemulihan dapat menghilangkan perubahan setelah snapshot dan harus disetujui oleh pemilik layanan.
- **Jangan jalankan docker compose down -v pada produksi.** Perintah itu menghapus volume yang dikelola Compose. Gunakan stop untuk pemeliharaan yang tidak menghapus data.

## Pengujian lokal/CI tanpa DB nyata

Dari root rilis lengkap, pada Linux/WSL atau runner dengan Docker dan Compose:

```sh
bash validation/php-compat.sh php:8.4-cli-trixie
# PHP 8.5 pada rilis ini harus berakhir dengan status 42, bukan error infrastruktur.
bash validation/php-compat.sh php:8.5-cli-trixie

OJS_TEST_PHP_IMAGE=TAG_PHP_LOKAL \
OJS_TEST_NGINX_IMAGE=TAG_NGINX_LOKAL \
bash validation/smoke.sh
```

Smoke memerlukan Python 3 dan OpenSSL. Gunakan tag kandidat lokal yang baru. Harness membaca model Compose sebagai data, memeriksa pengaturan produksi, lalu mengganti jaringan DB, port, volume, file rahasia, dan citra dengan fixture lokal. Tidak ada port yang dipublikasikan, tidak ada kontainer yang bergabung dengan shared-network. Setiap eksekusi memakai PostgreSQL 17 sintetis, CA sementara, dan nama sumber daya unik. Hanya resource fixture tersebut yang dibersihkan. Laporan uji tidak mencetak kata sandi, file konfigurasi, atau isi respons.

## Pembaruan dependensi image

Build menerapkan dua lock file terpisah di tahap `security-deps`. Lock `docker/security/core.lock` menggunakan `docker/security/core.json`, salinan manifest PKP yang memilih TinyMCE ^8.9.3 dan `docker/security/paypal.lock` menggunakan `plugins/paymethod/paypal/composer.json`. Paket bundel asli tetap tersedia untuk perbandingan. Pemeriksaan PHP CLI pada checkout menguji versi bawaan. Build PHP memeriksa hasil instalasi aktual, kemudian CI menjalankan uji integrasi dan memindai ketiga image.

Perbarui salinan lock dalam direktori sementara bersama manifest pasangannya. Gunakan Composer 2 tanpa plugin dan skrip, pembaruan terarah, lalu periksa perubahan paket dan jalankan audit sebelum mengganti lock. Versi awal overlay menaikkan Laravel ke 12.77.0, Guzzle ke 7.19.1, CommonMark ke 2.10.14 dan Symfony HTTP Foundation ke 7.4.27. Tinjau kembali lock saat memperbarui OJS atau PayPal. Jangan menerbitkan image sebelum gerbang keamanan lulus.
