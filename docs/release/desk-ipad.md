# CashierA Desk untuk Windows dan iPad Air

Paket uji untuk toko pribadi. PC Windows menjalankan admin web dan membantu memulai AltServer. iPad menjalankan kasir Flutter. Keduanya harus memakai proyek Supabase yang sama. Tidak ada paywall atau langganan CashierA.

**Batas penting** — Dengan akun Apple gratis, masa berlaku aplikasi untuk pengujian pribadi biasanya tujuh hari sejak penandatanganan. AltStore Classic di iPad yang melakukan refresh dengan bantuan AltServer. Desk hanya memeriksa proses Windows dan menghitung perkiraan dari waktu yang Anda konfirmasi. Menyalakan PC saja tidak menjamin aplikasi diperpanjang.

## 1. Persiapkan Windows

1. Ekstrak ZIP di folder tetap milik pengguna Windows, misalnya Documents/CashierA. Program x64 ini belum ditandatangani dengan sertifikat Windows. Cocokkan hasil `Get-FileHash .\CashierA-Desk.exe` di PowerShell dengan SHA256.txt. Jangan matikan perlindungan Windows. Jika kebijakan kantor memblokirnya, gunakan build yang diperiksa pengelola PC.
2. Jalankan **CashierA-Desk.exe**. Panel akan terbuka di browser bawaan pada `http://127.0.0.1:49376/ipad`. Jika browser tidak terbuka, coba alamat tersebut di Edge atau Chrome. Panel hanya tersedia pada PC itu. Simpan pengaturan hanya di profil Windows pribadi karena pengguna lain di PC yang sama juga dapat membuka alamat lokal.
3. Pada **Pengaturan toko**, isi Project URL dengan alamat HTTPS standar proyek Supabase dan **publishable key** (`sb_publishable_…`) atau anon key lama. Tambahkan site key jika Turnstile aktif. Ambil dari Dashboard Supabase. Simpan lalu pilih **Buka admin**. Panel juga bisa dibuka kembali dari menu **iPad & AltServer** di admin. Admin memerlukan internet.
4. Untuk peluncuran otomatis, buka **Buka otomatis saat masuk Windows → Buka folder Startup**. Buat pintasan ke EXE dan letakkan pintasan di folder itu. Alternatifnya, tekan Win + R dan ketik `shell:startup`. Hapus pintasan untuk menonaktifkan. Jangan memindahkan EXE setelah membuat pintasan.
5. Menutup tab membiarkan Desk berjalan. Jika Windows tertidur lebih dari dua menit, Desk yang masih aktif mencoba memulai AltServer lagi saat laptop bangun. Pilih **Keluar** di admin kemudian **Tutup Desk** di panel untuk menghentikannya. AltServer tetap dikelola terpisah.

Desk menyimpan konfigurasi publik dan waktu konfirmasi di `%APPDATA%\CashierA\desk.json`. Untuk mengganti proyek, keluar dari admin, tutup Desk, bersihkan data situs lokal di browser dan pindahkan file pengaturan ke tempat aman. Jangan masukkan password Apple, kunci service role, kunci rahasia Turnstile, token akses GitHub atau kunci server Midtrans ke panel.

## 2. Siapkan Supabase yang sudah ada

- Cek riwayat migrasi dan buat cadangan. Uji dulu di proyek staging dengan versi skema yang sama. Gunakan prosedur migrasi di `supabase/README.md` dari arsip sumber. Jika migrasi sampai `20261108002200_audit_fixes.sql` sudah diterapkan, migrasi baru berikutnya ialah `20261109002300_terminal_access.sql`. Jika ada versi yang tertinggal, terapkan berurutan. Jangan menjalankan seed demo atau reset pada toko asli.
- Aktifkan **Allow anonymous sign-ins** untuk pairing. Pastikan akun admin terhubung ke pegawai aktif dengan hak akses dan cabang yang benar. Aktifkan TOTP di Supabase Auth, lalu daftarkan autentikator melalui ikon perisai dalam admin. Pemilik dan manajer sebaiknya mengaktifkannya. Simpan akses pemulihan secara aman. Akun yang belum mendaftarkan faktor tetap dapat masuk dengan sandi.
- Untuk fitur **Lupa kata sandi**, gunakan templat email *Reset Password* yang memuat kode `{{ .Token }}`. Pastikan pengiriman email berfungsi. Pengguna memasukkan kode, sandi baru dan kode autentikator jika diminta.
- Jika CAPTCHA diwajibkan, gunakan Cloudflare Turnstile. Daftarkan hostname web yang dipakai, termasuk lingkungan lokal Desk, dan domain HTTPS widget iPad. Simpan secret Turnstile hanya di Supabase. Cek login dan pairing pada kedua perangkat sebelum penerapan di toko. Jika domain lokal ditolak oleh penyedia, gunakan admin web pada domain HTTPS terdaftar untuk login.
- QRIS dinamis bersifat opsional dan memerlukan fungsi Supabase serta Midtrans sesuai `docs/release/deploy.md`. Uji di sandbox, termasuk pembayaran tertunda, pembatalan dan rekonsiliasi. Penjualan barang di toko tidak memerlukan paywall CashierA.

## 3. Buat paket iPad dari Windows melalui GitHub

1. Pastikan perubahan sumber termasuk `.github/workflows/ipad.yml` sudah ada di cabang utama GitHub milik Anda. Workflow baru muncul untuk pemicu manual setelah masuk ke cabang default. Periksa kuota dan biaya runner macOS di GitHub Actions sebelum menjalankan. Tidak perlu membeli MacBook jika menggunakan runner ini.
2. Di **Settings → Secrets and variables → Actions → Variables**, isi `SUPABASE_URL` dan `SUPABASE_ANON_KEY` memakai nilai publik proyek yang sama. Jika Turnstile aktif, isi `TURNSTILE_SITE_KEY` dan `TURNSTILE_BASE_URL` dengan site key dan URL HTTPS yang diizinkan. Isi `PAYMENT_GATEWAY` dengan `midtrans` hanya setelah QRIS dinamis siap. Selain itu, biarkan kosong.
3. Jalankan **Actions → CashierA iPad (unsigned) → Run workflow**. Setelah selesai, unduh artefak **CashierA-iPad**, ekstrak ZIP dan pindahkan `CashierA-unsigned.ipa` ke Files di iPad. Artefak disimpan lima hari. IPA ini masih harus ditandatangani melalui AltStore.
4. Untuk memperbarui versi program, ulangi build dan pasang pembaruan dengan akun serta identitas aplikasi yang sama. Perpanjangan mingguan biasanya memakai aplikasi yang sudah terpasang dan tidak memerlukan build ulang.

## 4. Pasang AltServer dan AltStore Classic

1. Unduh **AltServer untuk Windows** dari [altstore.io](https://altstore.io/) dan ikuti [panduan resmi Windows](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows). Ikuti petunjuk versi iTunes dan iCloud dari Apple yang didukung AltServer. Gunakan AltStore Classic untuk metode ini. Desk tidak menyertakan installer pihak ketiga.
2. Sambungkan iPad dengan kabel data, pilih **Trust** dan aktifkan sinkronisasi Wi-Fi sesuai panduan. Nyala dan buka kunci kedua perangkat. Gunakan Wi-Fi privat yang sama tanpa isolasi klien. Jika instalasi AltServer di lokasi khusus, jalankan sendiri dari Start Menu.
3. Dari ikon AltServer di area notifikasi, pasang **AltStore** pada iPad. Masukkan akun Apple hanya pada perangkat lunak resmi terkait. Ikuti instruksi iPadOS untuk mempercayai profil pengembang dan mengaktifkan Developer Mode bila diwajibkan.
4. Di AltStore Classic buka **My Apps → +** dan pilih IPA. Pastikan CashierA terbuka. Di halaman Ringkasan admin, pilih toko lalu **Buat kode pasangan**. Masukkan kode di iPad sebelum kedaluwarsa dan uji PIN pegawai.

## 5. Jadwal Senin dan Jumat

- Saat tiba di toko, nyalakan PC, masuk ke akun Windows dan pastikan AltServer aktif. Hubungkan iPad ke jaringan yang sama. Pastikan Background App Refresh tersedia bagi AltStore. Jika versi AltStore menyediakan tindakan **Refresh All Apps** di Pintasan iPad, buat otomatisasi pribadi pada jam kerja saat PC biasanya menyala. iPadOS dapat menunda atau menolak eksekusi.
- Buka **AltStore → My Apps → Refresh All** jika perlu. Periksa masa berlaku **CashierA dan AltStore**. Catat waktu keberhasilan CashierA di Desk hanya sesudah berhasil. Jika gagal, coba kabel data dan periksa koneksi, waktu perangkat serta versi AltServer.
- Jika berhasil Jumat pukul 09.00, perkiraan batasnya Jumat berikutnya pukul 09.00. Datang pukul 10.00 sudah berisiko terlambat. Usahakan ada kesempatan refresh lebih awal, misalnya Senin atau Kamis. Jika terlewat, aplikasi dapat berhenti terbuka sampai dipasang atau ditandatangani lagi. Jangan mengandalkan skema ini sebagai satu-satunya kasir tanpa prosedur cadangan.
- Bila masa berlaku habis, ikuti prosedur pemulihan AltStore dengan akun yang sama. **Jangan menghapus aplikasi** jika masih ada transaksi yang belum tersinkron. Siapkan pencatatan sementara dan cocokkan nomor transaksi untuk mencegah pencatatan ganda.

## 6. Pemeriksaan sebelum transaksi nyata

- Coba login, OTP pemulihan, TOTP benar dan salah, CAPTCHA batal dan kedaluwarsa, pencabutan izin, akun nonaktif dan pembatasan antar cabang. Uji peran kasir, dapur, inventaris dan pemilik.
- Terminal terkunci saat masuk latar belakang atau setelah 5 menit tanpa interaksi. Admin keluar setelah 15 menit tidak aktif saat aplikasi berjalan. PIN offline dibatasi 24 jam sejak daftar pegawai terakhir diperbarui. Sambungkan kembali agar perubahan pegawai diterima. Pencabutan akses tidak bisa langsung diterima saat perangkat offline.
- Uji rotasi, Split View, teks besar, buka dan tutup shift, penjualan offline, sinkronisasi, void, refund dan printer LAN atau Bluetooth LE yang akan dipakai. USB tidak ditawarkan di iOS.
- Pastikan antrean kosong dan cocokkan laporan server sebelum pembaruan, pergantian perangkat atau pairing ulang. Database kasir native dienkripsi dengan kunci perangkat. Jangan mengandalkan pemulihan database dari cadangan iCloud. Saat akses perangkat dicabut, antrean tetap tersimpan. Pairing ulang ke toko yang sama akan mencoba mengirim kembali transaksi tertunda. Jika pengguna mengonfirmasi perpindahan ke toko lain, transaksi tertunda diarsipkan di tabel lokal `sync_recovery` dengan identitas toko dan perangkat asal. Arsip tidak dikirim otomatis. Rekonsiliasi memerlukan bantuan teknis dengan akses sah dan pemeriksaan `client_uuid`.
- Lakukan dua siklus perpanjangan nyata, uji restart laptop serta iPad, dan pastikan data serta pairing tetap tersedia. Paket cloud ini belum diuji pada Windows dan iPad fisik atau terhadap Supabase toko.

## Membangun ulang Desk

Gunakan Flutter 3.50.0, Go 1.25 atau lebih baru dan Bash pada Linux. Dari root repositori jalankan `bash tools/desk/build.sh`. EXE dihasilkan di `tools/desk/CashierA-Desk.exe`. Desk memuat hasil build web dari repositori yang sama. Perubahan pada web yang dihosting terpisah memerlukan build ulang Desk. Admin web mandiri tetap dapat di-deploy sesuai panduan rilis dengan konfigurasi publik saat build.
