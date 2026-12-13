# pve-remote-migrate

Skrip untuk memindahkan VM **Proxmox VE** ke node lain yang **tidak satu cluster**,
memakai fitur bawaan `qm remote-migrate`. Satu perintah untuk banyak VM, dijalankan
berurutan, dengan pengecekan awal, start otomatis di tujuan, dan cek qemu-guest-agent.

Dites pada PVE 9.1 → PVE 9.3 (AMD EPYC → Intel Xeon, offline).

## Fitur

- Migrasi **offline** (default): VM di-shutdown → disk dicopy → VM di-start di tujuan.
  Aman walau CPU asal/tujuan beda vendor (AMD ↔ Intel).
- Opsi `--online` untuk live migration (hanya jika CPU kompatibel).
- **API token sementara otomatis** (`--ssh-token`): dibuat di tujuan lewat SSH dan
  dihapus lagi setelah selesai, jadi tidak ada token yang tertinggal.
- Fingerprint sertifikat tujuan diambil otomatis.
- Pengecekan awal sebelum menyentuh VM: VMID bentrok, storage tujuan, bridge,
  VM terkunci, passthrough PCI/USB.
- **VM sumber tidak dihapus** (default): dimatikan dan terkunci `migrate`, siap
  dipakai rollback.
- Kalau migrasi gagal, VM di node asal dinyalakan lagi dan proses berhenti.
- `--screen`: berjalan di `screen`, aman kalau SSH/laptop terputus.
- `--dry-run`: hanya cek, tidak mengubah apa pun.
- Log ke `/var/log/pve-remote-migrate-<waktu>.log` + ringkasan di akhir.

## Kebutuhan

- Dua node Proxmox VE 7.3+ (disarankan 8/9), API tujuan (port 8006) bisa diakses
  dari node asal.
- Jalankan di **node asal** sebagai `root`.
- `--ssh-token` butuh SSH key root dari node asal ke node tujuan.
  Tanpa itu, buat token manual (lihat di bawah) dan pakai `-k`.
- `screen` untuk `--screen` (`apt install screen`).

## Instalasi

Di node asal:

```bash
curl -fsSL https://raw.githubusercontent.com/fahry2708/pve-remote-migrate/main/pve-remote-migrate.sh \
  -o /usr/local/sbin/pve-remote-migrate && chmod 700 /usr/local/sbin/pve-remote-migrate
```

## Pemakaian

```bash
# 1. cek dulu (tidak mengubah apa pun)
pve-remote-migrate -t 10.0.0.2 -s storage --ssh-token --dry-run 101 102 103

# 2. jalankan di screen (yang kecil dulu, yang besar belakangan)
pve-remote-migrate -t 10.0.0.2 -s storage --ssh-token --screen 103 102 101

# pantau
screen -ls
screen -r pve-migrate-XXXXXX     # lepas: Ctrl-a d
tail -f /var/log/pve-remote-migrate-*.log
```

### Token manual (tanpa SSH ke tujuan)

Di **node tujuan**:

```bash
pveum user token add root@pam migrate --privsep 0
# catat "value" (secret)
```

Di node asal:

```bash
pve-remote-migrate -t 10.0.0.2 -s storage -k 'root@pam!migrate=SECRET' --screen 101
```

Setelah selesai, hapus token di tujuan: `pveum user token remove root@pam migrate`.

### Opsi

| Opsi | Keterangan |
|---|---|
| `-t, --target HOST` | IP/hostname node tujuan (wajib) |
| `-s, --storage NAME` | storage tujuan (wajib) |
| `-k, --token TOKEN` | API token `user@realm!id=secret` |
| `--ssh-token` | buat & hapus token sementara via SSH |
| `-n, --node NAME` | nama node tujuan (default auto-detect) |
| `-b, --bridge MAP` | `1` = nama bridge sama (default), atau `vmbr0:vmbr1,...` |
| `--api-port N` / `--ssh-port N` | port API (8006) / SSH (22) tujuan |
| `--online` | live migration (CPU harus kompatibel) |
| `--delete-source` | hapus VM sumber setelah sukses |
| `--no-start` | jangan start VM di tujuan |
| `--force-stop` | `qm stop` kalau shutdown gagal |
| `--shutdown-timeout N` / `--agent-timeout N` | default 180 detik |
| `--dry-run` | hanya pengecekan |
| `--screen` | jalankan di `screen` |
| `--log FILE` | file log |

## Catatan

- **Waktu**: kira-kira ukuran disk ÷ bandwidth. Di 1 Gbps ±110 MB/s, jadi
  100 GB ≈ 15 menit. Disk di **LVM-thin** dicopy sebesar **ukuran penuh** disk,
  bukan cuma yang terpakai; qcow2 hanya yang terpakai.
- Disk LVM-thin akan menjadi **raw** di storage tipe *directory*; qcow2 tetap qcow2.
- IP, MAC, dan konfigurasi cloud-init ikut pindah, jadi tidak perlu setting ulang jaringan,
  asal bridge/VLAN di tujuan sama.
- VM dengan `cpu: host` sebaiknya selalu offline kalau CPU tujuan berbeda.
- **Rollback**: matikan VM di tujuan, lalu di node asal `qm unlock <id> && qm start <id>`.
- **Bersih-bersih** setelah semua OK, di node asal: `qm unlock <id> && qm destroy <id> --purge`.

## Lisensi

MIT
