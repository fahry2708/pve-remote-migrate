#!/usr/bin/env bash
# pve-remote-migrate.sh — migrasi VM Proxmox VE antar node yang TIDAK satu cluster
# memakai `qm remote-migrate` (offline secara default), satu per satu, dengan
# pengecekan awal, start otomatis di tujuan dan cek qemu-guest-agent.
#
# Dijalankan di node ASAL sebagai root.
# https://github.com/fahry2708/pve-remote-migrate
set -uo pipefail

VERSION="1.0.3"

# ---------- default ----------
TARGET=""            # IP/hostname node tujuan
TARGET_NODE=""       # nama node tujuan (auto-detect kalau kosong)
TARGET_STORAGE=""    # storage tujuan (wajib)
BRIDGE_MAP="1"       # 1 = nama bridge sama di tujuan, atau "vmbr0:vmbr1,vmbr2:vmbr2"
API_PORT=8006
TOKEN="${PRM_TOKEN:-}" # "user@realm!tokenid=secret" (atau env PRM_TOKEN) (kalau kosong & --ssh-token, dibuat otomatis)
SSH_TOKEN=0          # buat token sementara di tujuan lewat SSH, hapus setelah selesai
SSH_PORT=22
ONLINE=0
DELETE_SOURCE=0
START_TARGET=1
FORCE_STOP=0
SHUTDOWN_TIMEOUT=180
AGENT_TIMEOUT=180
DRY_RUN=0
USE_SCREEN=0
LOG=""
VMIDS=()

usage() {
cat <<EOF
pve-remote-migrate v$VERSION
Migrasi VM Proxmox ke node lain (non-cluster) dengan qm remote-migrate.

Pemakaian (di node ASAL, sebagai root):
  $0 -t <ip-tujuan> -s <storage-tujuan> [opsi] VMID [VMID ...]

Wajib:
  -t, --target HOST[:PORT] IP/hostname node tujuan, opsional dengan port API
                           (mis. 10.0.0.2:2525; default port 8006)
  -s, --storage NAME       storage tujuan (mis. local, storage, local-lvm)
  Salah satu dari:
  -k, --token TOKEN        API token tujuan: 'root@pam!nama=SECRET'
      --ssh-token          buat token sementara di tujuan via SSH (root),
                           otomatis dihapus setelah selesai

Opsi:
  -n, --node NAME          nama node tujuan (default: auto-detect)
  -b, --bridge MAP         mapping bridge (default 1 = nama sama),
                           contoh: vmbr0:vmbr1,vmbr111:vmbr111
      --api-port N         port API tujuan (default 8006; sama dengan HOST:PORT)
  -p, --ssh-port N         port SSH tujuan untuk --ssh-token (default 22)
      --online             live migration (VM tetap jalan). HANYA untuk CPU
                           yang sama vendornya/kompatibel; default: offline
      --delete-source      hapus VM di node asal setelah sukses
                           (default: disimpan, dimatikan & terkunci 'migrate')
      --no-start           jangan start VM di tujuan setelah migrasi
      --start              start VM di tujuan walaupun di asal sudah mati
                           (default: hanya start kalau tadinya running)
      --force-stop         'qm stop' kalau shutdown gagal/timeout
      --shutdown-timeout N detik menunggu shutdown (default 180)
      --agent-timeout N    detik menunggu guest agent (default 180)
      --dry-run            hanya pengecekan, tidak mengubah apa pun
      --screen             jalankan ulang dirinya di 'screen' (aman tutup SSH)
      --log FILE           file log (default /var/log/pve-remote-migrate-<waktu>.log)
  -h, --help

Contoh:
  $0 -t 10.0.0.2 -s storage --ssh-token --screen 101 102 103
  $0 -t 10.0.0.2 -s local -k 'root@pam!migrate=xxxx-xxxx' --dry-run 101
  # API di port 2525, SSH di port 2222:
  $0 -t 10.0.0.2:2525 -p 2222 -s storage --ssh-token --screen 101
EOF
}

die() { echo "ERROR: $*" >&2; exit 1; }

ORIG_ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -t|--target) TARGET="$2"; shift 2 ;;
    -n|--node) TARGET_NODE="$2"; shift 2 ;;
    -s|--storage) TARGET_STORAGE="$2"; shift 2 ;;
    -b|--bridge) BRIDGE_MAP="$2"; shift 2 ;;
    -k|--token) TOKEN="$2"; shift 2 ;;
    --ssh-token) SSH_TOKEN=1; shift ;;
    --api-port) API_PORT="$2"; shift 2 ;;
    -p|--ssh-port) SSH_PORT="$2"; shift 2 ;;
    --online) ONLINE=1; shift ;;
    --delete-source) DELETE_SOURCE=1; shift ;;
    --no-start) START_TARGET=0; shift ;;
    --start) START_TARGET=2; shift ;;
    --force-stop) FORCE_STOP=1; shift ;;
    --shutdown-timeout) SHUTDOWN_TIMEOUT="$2"; shift 2 ;;
    --agent-timeout) AGENT_TIMEOUT="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --screen) USE_SCREEN=1; shift ;;
    --log) LOG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "opsi tidak dikenal: $1 (lihat --help)" ;;
    *) [[ "$1" =~ ^[0-9]+$ ]] || die "VMID tidak valid: $1"; VMIDS+=("$1"); shift ;;
  esac
done

[ "$(id -u)" = 0 ] || die "jalankan sebagai root"
command -v qm >/dev/null || die "qm tidak ditemukan — jalankan di node Proxmox ASAL"
[ -n "$TARGET" ] || die "-t/--target wajib"
# HOST:PORT -> port API
if [[ "$TARGET" =~ ^([^:]+):([0-9]+)$ ]]; then
  TARGET="${BASH_REMATCH[1]}"; API_PORT="${BASH_REMATCH[2]}"
fi
[[ "$TARGET" =~ ^[A-Za-z0-9._-]+$ ]] || die "target tidak valid: $TARGET (pakai HOST atau HOST:PORT)"
[[ "$API_PORT" =~ ^[0-9]+$ ]] && [ "$API_PORT" -ge 1 ] && [ "$API_PORT" -le 65535 ] || die "port API tidak valid: $API_PORT"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 1 ] && [ "$SSH_PORT" -le 65535 ] || die "port SSH tidak valid: $SSH_PORT"
[ -n "$TARGET_STORAGE" ] || die "-s/--storage wajib"
[ ${#VMIDS[@]} -gt 0 ] || die "minimal satu VMID"
[ -n "$TOKEN" ] || [ "$SSH_TOKEN" = 1 ] || die "berikan -k/--token atau --ssh-token"

# ---------- jalankan ulang di screen ----------
if [ "$USE_SCREEN" = 1 ] && [ -z "${STY:-}" ]; then
  command -v screen >/dev/null || die "screen belum terpasang (apt install screen)"
  NAME="pve-migrate-$(date +%H%M%S)"
  ARGS=()
  skip=0
  for a in "${ORIG_ARGS[@]}"; do
    [ $skip = 1 ] && { skip=0; continue; }
    case "$a" in --screen) ;; -k|--token) skip=1 ;; *) ARGS+=("$a") ;; esac
  done
  export PRM_TOKEN="$TOKEN"   # token lewat env, tidak tampil di daftar proses screen
  if [ -z "$LOG" ]; then
    LOG="/var/log/pve-remote-migrate-$(date +%Y%m%d-%H%M%S).log"; ARGS+=(--log "$LOG")
  fi
  screen -dmS "$NAME" bash -c "$(printf '%q ' "$(readlink -f "$0")" "${ARGS[@]}"); echo; echo 'Selesai. Tekan Enter untuk menutup.'; read"
  echo "Berjalan di screen '$NAME'."
  echo "  Lihat : screen -r $NAME   (lepas: Ctrl-a d)"
  echo "  Log   : tail -f $LOG"
  exit 0
fi

LOG="${LOG:-/var/log/pve-remote-migrate-$(date +%Y%m%d-%H%M%S).log}"
exec > >(tee -a "$LOG") 2>&1
log() { echo "[$(date '+%F %T')] $*"; }

# ---------- token ----------
TOKEN_CREATED=""
SSH_OPTS=(-p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
cleanup() {
  if [ -n "$TOKEN_CREATED" ]; then
    log "hapus token sementara $TOKEN_CREATED di tujuan"
    ssh "${SSH_OPTS[@]}" "root@$TARGET" "pveum user token remove root@pam '$TOKEN_CREATED'" \
      || log "PERINGATAN: gagal hapus token, hapus manual: pveum user token remove root@pam $TOKEN_CREATED"
  fi
}
trap cleanup EXIT

if [ -z "$TOKEN" ]; then
  TOKEN_ID="remotemigrate$(date +%s)"
  log "buat token sementara root@pam!$TOKEN_ID di $TARGET via SSH"
  SECRET=$(ssh "${SSH_OPTS[@]}" "root@$TARGET" \
    "pveum user token add root@pam '$TOKEN_ID' --privsep 0 --comment 'pve-remote-migrate temporary' --output-format json" \
    | grep -o '"value" *: *"[^"]*"' | sed -E 's/.*"([^"]*)"$/\1/') \
    || die "gagal membuat token via SSH (cek akses ssh root@$TARGET -p $SSH_PORT)"
  [ -n "$SECRET" ] || die "token kosong — gagal membuat token"
  TOKEN_CREATED="$TOKEN_ID"
  TOKEN="root@pam!$TOKEN_ID=$SECRET"
fi

API="https://$TARGET:$API_PORT/api2/json"
AUTH="Authorization: PVEAPIToken=$TOKEN"
api() { # api METHOD PATH
  curl -sk --max-time 30 -X "$1" -H "$AUTH" "$API$2"
}

# ---------- pengecekan tujuan ----------
FP=$(echo | openssl s_client -connect "$TARGET:$API_PORT" 2>/dev/null \
     | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
[ -n "$FP" ] || die "tidak bisa mengambil fingerprint https://$TARGET:$API_PORT — cek IP/port API (-t HOST:PORT / --api-port)"

NODES_JSON=$(api GET /nodes)
echo "$NODES_JSON" | grep -q '"node"' || die "API tujuan menolak token / tidak terjangkau: $NODES_JSON"
if [ -z "$TARGET_NODE" ]; then
  mapfile -t NODES < <(echo "$NODES_JSON" | grep -o '"node":"[^"]*"' | cut -d'"' -f4)
  [ ${#NODES[@]} -eq 1 ] || die "tujuan punya ${#NODES[@]} node (${NODES[*]}), pilih dengan -n"
  TARGET_NODE="${NODES[0]}"
fi

api GET "/nodes/$TARGET_NODE/storage/$TARGET_STORAGE/status" | grep -q '"active":1' \
  || die "storage '$TARGET_STORAGE' tidak ada / tidak aktif di $TARGET_NODE"
TARGET_BRIDGES=$(api GET "/nodes/$TARGET_NODE/network?type=any_bridge" | grep -o '"iface":"[^"]*"' | cut -d'"' -f4)

ENDPOINT="host=$TARGET,port=$API_PORT,apitoken=PVEAPIToken=$TOKEN,fingerprint=$FP"

log "pve-remote-migrate v$VERSION"
log "tujuan  : $TARGET:$API_PORT (node $TARGET_NODE), storage $TARGET_STORAGE, bridge map $BRIDGE_MAP"
log "mode    : $([ $ONLINE = 1 ] && echo online || echo offline), hapus sumber: $([ $DELETE_SOURCE = 1 ] && echo ya || echo tidak)$([ $DRY_RUN = 1 ] && echo ', DRY-RUN')"
log "VM      : ${VMIDS[*]}"
log "log     : $LOG"

# ---------- pengecekan per VM ----------
PRE_FAIL=0
for ID in "${VMIDS[@]}"; do
  if ! CONF=$(qm config "$ID" 2>/dev/null); then
    log "[$ID] TIDAK ADA di node asal"; PRE_FAIL=1; continue
  fi
  NAME=$(echo "$CONF" | sed -n 's/^name: //p')
  if api GET "/nodes/$TARGET_NODE/qemu/$ID/status/current" | grep -q '"vmid"'; then
    log "[$ID] $NAME: VMID $ID SUDAH DIPAKAI di tujuan"; PRE_FAIL=1; continue
  fi
  if echo "$CONF" | grep -q '^lock:'; then
    log "[$ID] $NAME: VM terkunci ($(echo "$CONF" | sed -n 's/^lock: //p'))"; PRE_FAIL=1; continue
  fi
  if echo "$CONF" | grep -qE '^(hostpci|usb)[0-9]+:'; then
    log "[$ID] $NAME: punya passthrough PCI/USB — cek manual"; PRE_FAIL=1; continue
  fi
  if echo "$CONF" | grep -qE '^(serial|parallel)[0-9]+: /dev/'; then
    log "[$ID] $NAME: serial/parallel memakai device host — lepas dulu"; PRE_FAIL=1; continue
  fi
  # remote-migrate menolak VM dengan snapshot
  SNAPS=$(qm listsnapshot "$ID" 2>/dev/null | grep -vc 'current' || true)
  if [ "${SNAPS:-0}" -gt 0 ]; then
    log "[$ID] $NAME: punya $SNAPS snapshot — hapus dulu (qm delsnapshot $ID <nama>)"; PRE_FAIL=1; continue
  fi
  # CD-ROM berisi ISO (bukan cloud-init / none) tidak bisa ikut dimigrasi
  ISO=$(echo "$CONF" | grep -E 'media=cdrom' | grep -vE ': none,|cloudinit' | cut -d: -f1 | tr '\n' ' ')
  if [ -n "$ISO" ]; then
    log "[$ID] $NAME: ISO masih terpasang di $ISO— lepas dulu: qm set $ID --${ISO%% *} none,media=cdrom"; PRE_FAIL=1; continue
  fi
  # template / linked clone dari template
  if echo "$CONF" | grep -q '^template: 1'; then
    log "[$ID] $NAME: ini template — tidak didukung, migrasi manual (vzdump/restore)"; PRE_FAIL=1; continue
  fi
  if echo "$CONF" | grep -E '^(scsi|sata|ide|virtio|efidisk|tpmstate)[0-9]+:' | grep -qE 'base-[0-9]+-disk-[0-9]+[^,]*/'; then
    log "[$ID] $NAME: linked clone dari template — tidak didukung, buat full clone dulu"; PRE_FAIL=1; continue
  fi
  # replication
  if command -v pvesr >/dev/null && pvesr list 2>/dev/null | awk 'NR>1{print $1}' | grep -q "^$ID-"; then
    log "[$ID] $NAME: punya job replication — hapus dulu (pvesr delete)"; PRE_FAIL=1; continue
  fi
  # bridge: cek bridge hasil mapping ada di tujuan
  BRFAIL=0
  for br in $(echo "$CONF" | grep -oE 'bridge=[^,]+' | cut -d= -f2 | sort -u); do
    dst="$br"
    if [ "$BRIDGE_MAP" != 1 ]; then
      dst=$(echo "$BRIDGE_MAP" | tr ',' '\n' | awk -F: -v b="$br" '$1==b{print $2}')
      [ -n "$dst" ] || { log "[$ID] $NAME: bridge $br tidak ada di mapping -b"; BRFAIL=1; continue; }
    fi
    echo "$TARGET_BRIDGES" | grep -qx "$dst" || { log "[$ID] $NAME: bridge $dst tidak ada di tujuan (pakai -b)"; BRFAIL=1; }
  done
  [ "$BRFAIL" = 0 ] || { PRE_FAIL=1; continue; }
  log "[$ID] $NAME: OK ($(qm status "$ID" | awk '{print $2}'))"
done
[ "$PRE_FAIL" = 0 ] || die "pengecekan awal gagal, tidak ada yang dimigrasi"
[ "$DRY_RUN" = 0 ] || { log "dry-run selesai, semua pengecekan OK"; exit 0; }

# ---------- migrasi ----------
RESULT=(); MIGRATED=(); FAILED=0
for ID in "${VMIDS[@]}"; do
  CONF=$(qm config "$ID")
  NAME=$(echo "$CONF" | sed -n 's/^name: //p')
  HAS_AGENT=0; echo "$CONF" | grep -qE '^agent: (enabled=)?1' && HAS_AGENT=1
  WAS_RUNNING=0; qm status "$ID" | grep -q running && WAS_RUNNING=1
  log "===== [$ID] $NAME ====="
  T0=$(date +%s)

  if [ "$ONLINE" = 0 ] && [ "$WAS_RUNNING" = 1 ]; then
    log "[$ID] shutdown (timeout ${SHUTDOWN_TIMEOUT}s)"
    if ! qm shutdown "$ID" --timeout "$SHUTDOWN_TIMEOUT"; then
      if [ "$FORCE_STOP" = 1 ]; then log "[$ID] shutdown gagal → qm stop"; qm stop "$ID"
      else
        log "[$ID] shutdown gagal/timeout, VM dibiarkan jalan di asal. Pilihan: matikan dari dalam OS lalu ulangi,"
        log "[$ID]   --online (live, kalau CPU kompatibel), atau --force-stop (paksa, berisiko untuk Windows)"
        RESULT+=("$ID $NAME: GAGAL shutdown (VM tetap jalan di asal)"); FAILED=1; continue
      fi
    fi
  fi

  OPTS=(--target-bridge "$BRIDGE_MAP" --target-storage "$TARGET_STORAGE")
  [ "$ONLINE" = 1 ] && OPTS+=(--online)
  [ "$DELETE_SOURCE" = 1 ] && OPTS+=(--delete 1) || OPTS+=(--delete 0)

  log "[$ID] qm remote-migrate → $TARGET_NODE:$TARGET_STORAGE"
  qm remote-migrate "$ID" "$ID" "$ENDPOINT" "${OPTS[@]}" 2>&1 \
    | grep --line-buffered -vE 'copied, [0-9.]+ s,|^tunnel: (->|<-)'
  RC=${PIPESTATUS[0]}

  if [ "$RC" != 0 ] || ! api GET "/nodes/$TARGET_NODE/qemu/$ID/status/current" | grep -q '"vmid"'; then
    log "[$ID] MIGRASI GAGAL (rc=$RC)"
    if [ "$WAS_RUNNING" = 1 ] && [ "$ONLINE" = 0 ] && qm config "$ID" >/dev/null 2>&1; then
      qm unlock "$ID" 2>/dev/null; log "[$ID] start lagi di node asal"; qm start "$ID"
    fi
    RESULT+=("$ID $NAME: GAGAL migrasi, berhenti"); FAILED=1; break
  fi

  STATE="dipindah (mati)"
  [ "$ONLINE" = 1 ] && [ "$WAS_RUNNING" = 1 ] && STATE="running (live migration)"
  DO_START=0
  if [ "$ONLINE" = 0 ] || [ "$WAS_RUNNING" = 0 ]; then
    { [ "$START_TARGET" = 1 ] && [ "$WAS_RUNNING" = 1 ]; } || [ "$START_TARGET" = 2 ] && DO_START=1
  fi
  if [ "$DO_START" = 1 ]; then
    log "[$ID] start di tujuan"
    api POST "/nodes/$TARGET_NODE/qemu/$ID/status/start" >/dev/null
    sleep 10
    if ! api GET "/nodes/$TARGET_NODE/qemu/$ID/status/current" | grep -q '"status":"running"'; then
      STATE="TIDAK running setelah start, cek manual"; FAILED=1
    elif [ "$HAS_AGENT" = 1 ]; then
      STATE="running, agent tidak respon (belum terpasang di guest?)"
      END=$(( $(date +%s) + AGENT_TIMEOUT ))
      while [ "$(date +%s)" -lt "$END" ]; do
        if curl -sk --max-time 10 -X POST -H "$AUTH" "$API/nodes/$TARGET_NODE/qemu/$ID/agent/ping" | grep -q '"result"'; then
          STATE="running, agent OK"; break
        fi
        sleep 5
      done
    else
      STATE="running (tanpa guest agent)"
    fi
  fi
  MIGRATED+=("$ID")
  DUR=$(( $(date +%s) - T0 ))
  log "[$ID] selesai dalam $((DUR/60))m$((DUR%60))s — $STATE"
  RESULT+=("$ID $NAME: OK $((DUR/60))m$((DUR%60))s — $STATE")
done

log "========== RINGKASAN =========="
for r in "${RESULT[@]}"; do log "  $r"; done
if [ "$DELETE_SOURCE" = 0 ] && [ ${#MIGRATED[@]} -gt 0 ]; then
  log "VM sumber ${MIGRATED[*]} disimpan (mati & terkunci 'migrate'). Setelah yakin, hapus di node asal:"
  log "  qm unlock <id> && qm destroy <id> --purge"
fi
exit "$FAILED"
