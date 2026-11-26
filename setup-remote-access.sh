#!/usr/bin/env bash
# =============================================================================
# setup-remote-access.sh
# Menyiapkan jalur akses remote ke server ERPNext on-prem:
#   Langkah 0  IP LAN tetap (netplan)            [opsional: SKIP_NETPLAN=1]
#   Langkah 1  SSH key untuk user admin
#   Langkah 2  Tailscale
#   Langkah 4  User claudeops untuk Claude
#   Verifikasi akhir
#
# Jalankan dari KONSOL FISIK server (bukan SSH), sebagai root:
#   sudo bash setup-remote-access.sh
#
# Skrip ini aman dijalankan ulang (idempotent). Hardening (matikan password SSH,
# ufw, fail2ban) dan ERPNext TIDAK dikerjakan di sini; itu tugas Claude nanti.
# =============================================================================
set -euo pipefail

# ----------------------------- KONFIGURASI -----------------------------------
# Aman disimpan di Git: TIDAK ADA rahasia di sini.
# Nilai yang kosong akan DITANYAKAN saat skrip dijalankan.
# Semua nilai juga bisa diberikan lewat environment, contoh:
#   sudo STATIC_IP=192.168.1.20 bash setup-remote-access.sh

SERVER_HOSTNAME="${SERVER_HOSTNAME:-cng-prod}"
ADMIN_USER="${ADMIN_USER:-${SUDO_USER:-}}"   # default: user yang menjalankan sudo
CLAUDE_USER="${CLAUDE_USER:-claudeops}"

# --- Langkah 0: IP statis ---
SKIP_NETPLAN="${SKIP_NETPLAN:-}"   # 1 = lewati; kosong = ditanyakan
IFACE="${IFACE:-}"                 # kosong = deteksi dari default route
STATIC_IP="${STATIC_IP:-}"         # kosong = ditanyakan
PREFIX="${PREFIX:-24}"
GATEWAY="${GATEWAY:-}"             # kosong = gateway saat ini
DNS_SERVERS="${DNS_SERVERS:-}"     # kosong = "<gateway>, 1.1.1.1"

# --- Langkah 1 & 4: SSH PUBLIC key laptop (aman dipublikasikan) ---
# Tempel isi id_ed25519_cng.pub di sini. Kosong = ditanyakan.
ADMIN_PUBKEY="${ADMIN_PUBKEY:-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPfNDZTAegr0Rq2rV6qeV3YrB+J1AsvnYcBjayrdxa7E krist-laptop-cng}"
CLAUDE_PUBKEY="${CLAUDE_PUBKEY:-}" # kosong = sama dengan ADMIN_PUBKEY

# --- Langkah 2: Tailscale ---
# Boleh diisi HANYA bila file ini tidak dipublikasikan (repo private / flashdisk).
# Kosong = ditanyakan saat jalan (input tersembunyi). Hapus file ini setelah dipakai.
TS_AUTHKEY="${TS_AUTHKEY:-}"

# --- Langkah 4: hak sudo claudeops ---
CLAUDE_SUDO_NOPASSWD="${CLAUDE_SUDO_NOPASSWD:-1}"  # NOPASSWD:ALL sementara
# -----------------------------------------------------------------------------

LOG_FILE="/var/log/setup-remote-access.log"
BACKUP_DIR="/root/setup-remote-access-backup/$(date +%Y%m%d-%H%M%S)"

c_ok()   { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
c_info() { printf '\033[36m[INFO]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
c_err()  { printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; }
die()    { c_err "$*"; exit 1; }
step()   { printf '\n\033[1m==== %s ====\033[0m\n' "$*"; }

exec > >(tee -a "$LOG_FILE") 2>&1

# ----------------------------- PREFLIGHT -------------------------------------
preflight() {
  step "Preflight"
  [[ $EUID -eq 0 ]] || die "Jalankan sebagai root: sudo bash $0"
  grep -qi ubuntu /etc/os-release || die "Skrip ini untuk Ubuntu."
  [[ -t 0 ]] || die "Jalankan dari terminal interaktif (skrip akan menanyakan beberapa nilai)."

  # Info jaringan saat ini, untuk membantu memilih IP
  local cur_if cur_ip cur_gw
  cur_if="$(ip route show default | awk '/default/ {print $5; exit}')"
  cur_gw="$(ip route show default | awk '/default/ {print $3; exit}')"
  cur_ip="$(ip -4 -br addr show "$cur_if" 2>/dev/null | awk '{print $3}')"
  c_info "Jaringan saat ini: interface=$cur_if ip=$cur_ip gateway=$cur_gw"

  if [[ -z "$ADMIN_USER" || "$ADMIN_USER" == "root" ]]; then
    read -r -p "User admin Ubuntu (yang dibuat saat install, bukan root): " ADMIN_USER
  fi
  [[ "$ADMIN_USER" != "root" ]] || die "User admin tidak boleh root."
  id "$ADMIN_USER" >/dev/null 2>&1 || die "User admin '$ADMIN_USER' tidak ditemukan."

  if [[ -z "$SKIP_NETPLAN" ]]; then
    if [[ -z "$STATIC_IP" ]]; then
      echo "IP statis untuk server (contoh: 192.168.1.20, di luar pool DHCP router)."
      read -r -p "Kosongkan untuk melewati pengaturan IP: " STATIC_IP
    fi
    if [[ -z "$STATIC_IP" ]]; then SKIP_NETPLAN=1; else SKIP_NETPLAN=0; fi
  fi
  if [[ $SKIP_NETPLAN -eq 0 ]]; then
    [[ "$STATIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Format IP tidak valid: $STATIC_IP"
    # IP harus satu subnet /24 dengan gateway (cek sederhana untuk PREFIX=24)
    if [[ "$PREFIX" == "24" && "${STATIC_IP%.*}" != "${cur_gw%.*}" && -z "$GATEWAY" ]]; then
      die "IP $STATIC_IP tidak satu subnet dengan gateway $cur_gw."
    fi
  fi

  if [[ -z "$ADMIN_PUBKEY" ]]; then
    read -r -p "Tempel SSH public key laptop (ssh-ed25519 AAAA...): " ADMIN_PUBKEY
  fi
  # Validasi sebelum mengubah apa pun
  if [[ -n "$ADMIN_PUBKEY" ]]; then
    [[ "$ADMIN_PUBKEY" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9]+)\ [A-Za-z0-9+/=]{40,} ]] \
      || die "ADMIN_PUBKEY tidak valid. Harus satu baris 'ssh-ed25519 AAAA... komentar'."
  else
    c_warn "ADMIN_PUBKEY kosong: login dengan key belum bisa sampai key dipasang manual."
  fi

  if [[ -z "$TS_AUTHKEY" ]] && ! tailscale status >/dev/null 2>&1; then
    read -r -s -p "Tailscale auth key (tidak tampil; kosongkan untuk login via URL): " TS_AUTHKEY
    echo
  fi

  if [[ -n "${SSH_CONNECTION:-}" && $SKIP_NETPLAN -eq 0 ]]; then
    c_warn "Anda menjalankan skrip lewat SSH. Mengubah IP bisa memutus sesi ini."
    read -r -p "Lanjutkan tetap? (ketik YA): " ans
    [[ "$ans" == "YA" ]] || die "Dibatalkan. Jalankan dari konsol fisik."
  fi

  [[ -n "$IFACE" ]] || IFACE="$(ip route show default | awk '/default/ {print $5; exit}')"
  [[ -n "$IFACE" ]] || die "Tidak bisa mendeteksi interface. Isi IFACE."
  [[ -n "$GATEWAY" ]] || GATEWAY="$(ip route show default | awk '/default/ {print $3; exit}')"
  [[ -n "$GATEWAY" ]] || die "Tidak bisa mendeteksi gateway. Isi GATEWAY."
  [[ -n "$DNS_SERVERS" ]] || DNS_SERVERS="$GATEWAY, 1.1.1.1"

  mkdir -p "$BACKUP_DIR"
  c_ok "Interface: $IFACE | Gateway: $GATEWAY | DNS: $DNS_SERVERS"
  c_ok "Backup disimpan di $BACKUP_DIR, log di $LOG_FILE"
}

# ----------------------------- LANGKAH 0: IP -----------------------------------
setup_static_ip() {
  step "Langkah 0: IP LAN tetap"
  if [[ $SKIP_NETPLAN -eq 1 ]]; then
    c_info "Dilewati (SKIP_NETPLAN=1)."
    return
  fi
  [[ -n "$STATIC_IP" ]] || die "STATIC_IP kosong. Isi atau set SKIP_NETPLAN=1."
  [[ -t 0 ]] || die "netplan try butuh terminal interaktif. Jalankan dari konsol."

  local current_ip
  current_ip="$(ip -4 -br addr show "$IFACE" | awk '{print $3}' | cut -d/ -f1)"

  if [[ "$current_ip" == "$STATIC_IP" ]] && grep -rqs "$STATIC_IP/$PREFIX" /etc/netplan/; then
    c_ok "IP $STATIC_IP sudah terpasang statis. Dilewati."
    return
  fi

  # Pastikan IP pilihan belum dipakai perangkat lain
  if [[ "$current_ip" != "$STATIC_IP" ]]; then
    if ! command -v arping >/dev/null; then
      apt-get update -qq && apt-get install -y -qq iputils-arping >/dev/null
    fi
    if arping -D -q -I "$IFACE" -c 3 "$STATIC_IP"; then
      c_ok "IP $STATIC_IP kosong."
    else
      die "IP $STATIC_IP sudah dipakai perangkat lain. Pilih IP lain."
    fi
  fi

  mkdir -p "$BACKUP_DIR/netplan"
  cp -a /etc/netplan/. "$BACKUP_DIR/netplan/"
  c_ok "Backup netplan lama ke $BACKUP_DIR/netplan"

  # Pindahkan file lama agar tidak bentrok, lalu tulis satu file baru
  find /etc/netplan -maxdepth 1 -name '*.yaml' ! -name '01-static.yaml' -exec mv {} "$BACKUP_DIR/netplan/" \;

  local dns_list
  dns_list="$(echo "$DNS_SERVERS" | tr -d ' ')"
  cat > /etc/netplan/01-static.yaml <<EOF
network:
  version: 2
  ethernets:
    $IFACE:
      dhcp4: false
      addresses: [$STATIC_IP/$PREFIX]
      routes:
        - to: default
          via: $GATEWAY
      nameservers:
        addresses: [$dns_list]
EOF
  chmod 600 /etc/netplan/01-static.yaml

  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    echo 'network: {config: disabled}' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    c_ok "Pengelolaan jaringan oleh cloud-init dimatikan."
  fi

  netplan generate || { c_err "Konfigurasi netplan tidak valid. Mengembalikan file lama."; restore_netplan; die "Gagal."; }

  c_warn "netplan try: tekan ENTER dalam 120 detik bila jaringan masih normal,"
  c_warn "atau biarkan saja agar konfigurasi lama dipulihkan otomatis."
  # Langsung ke terminal (bukan lewat log tee) agar hitung mundur & ENTER berfungsi
  if netplan try --timeout 120 </dev/tty >/dev/tty 2>&1; then
    c_ok "IP statis $STATIC_IP diterapkan."
  else
    c_err "netplan try dibatalkan/gagal. Memulihkan file lama."
    restore_netplan
    die "IP statis tidak diterapkan."
  fi
}

restore_netplan() {
  rm -f /etc/netplan/01-static.yaml
  cp -a "$BACKUP_DIR/netplan/"*.yaml /etc/netplan/ 2>/dev/null || true
  rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
  netplan apply || true
}

# ----------------------------- LANGKAH 1: PAKET & SSH KEY -------------------------
setup_packages() {
  step "Paket dasar"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq tmux curl git ca-certificates openssh-server >/dev/null
  systemctl enable --now ssh >/dev/null 2>&1 || true
  hostnamectl set-hostname "$SERVER_HOSTNAME"
  c_ok "Paket terpasang, hostname = $SERVER_HOSTNAME"
}

install_pubkeys() {
  # $1 = user, $2 = key(s)
  local user="$1" keys="$2" home
  home="$(getent passwd "$user" | cut -d: -f6)"
  install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
  touch "$home/.ssh/authorized_keys"
  while IFS= read -r key; do
    [[ -z "$key" ]] && continue
    [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-) ]] || die "Format public key tidak valid: ${key:0:30}..."
    grep -qxF "$key" "$home/.ssh/authorized_keys" || echo "$key" >> "$home/.ssh/authorized_keys"
  done <<< "$keys"
  chown "$user:$user" "$home/.ssh/authorized_keys"
  chmod 600 "$home/.ssh/authorized_keys"
}

setup_admin_key() {
  step "Langkah 1: SSH key untuk $ADMIN_USER"
  if [[ -z "$ADMIN_PUBKEY" ]]; then
    c_warn "ADMIN_PUBKEY kosong. Dilewati; pasang manual dengan ssh-copy-id dari laptop."
    return
  fi
  install_pubkeys "$ADMIN_USER" "$ADMIN_PUBKEY"
  c_ok "Public key terpasang untuk $ADMIN_USER"
}

# ----------------------------- LANGKAH 2: TAILSCALE ----------------------------
setup_tailscale() {
  step "Langkah 2: Tailscale"
  if ! command -v tailscale >/dev/null; then
    curl -fsSL https://tailscale.com/install.sh | sh
  fi
  systemctl enable --now tailscaled

  if tailscale status >/dev/null 2>&1; then
    c_ok "Tailscale sudah login."
    return
  fi

  if [[ -n "$TS_AUTHKEY" ]]; then
    tailscale up --hostname="$SERVER_HOSTNAME" --authkey="$TS_AUTHKEY"
  else
    c_info "Buka URL di bawah dari laptop/HP, login, lalu setujui device."
    tailscale up --hostname="$SERVER_HOSTNAME"
  fi
  c_ok "Tailscale aktif: $(tailscale ip -4 | head -n1)"
}

# ----------------------------- LANGKAH 4: CLAUDEOPS -----------------------------
setup_claude_user() {
  step "Langkah 4: user $CLAUDE_USER"
  if ! id "$CLAUDE_USER" >/dev/null 2>&1; then
    adduser --disabled-password --gecos "" "$CLAUDE_USER" >/dev/null
    c_ok "User $CLAUDE_USER dibuat (tanpa password, hanya SSH key)."
  else
    c_ok "User $CLAUDE_USER sudah ada."
  fi

  local keys="${CLAUDE_PUBKEY:-$ADMIN_PUBKEY}"
  if [[ -n "$keys" ]]; then
    install_pubkeys "$CLAUDE_USER" "$keys"
    c_ok "Public key terpasang untuk $CLAUDE_USER"
  else
    c_warn "Tidak ada public key untuk $CLAUDE_USER. Tambahkan manual."
  fi

  if [[ $CLAUDE_SUDO_NOPASSWD -eq 1 ]]; then
    local f="/etc/sudoers.d/90-$CLAUDE_USER" tmp
    tmp="$(mktemp)"
    echo "$CLAUDE_USER ALL=(ALL) NOPASSWD:ALL" > "$tmp"
    if visudo -cf "$tmp" >/dev/null; then
      install -m 440 -o root -g root "$tmp" "$f"
      c_warn "$CLAUDE_USER diberi NOPASSWD:ALL (setara root). Cabut setelah setup: rm $f"
    else
      die "File sudoers tidak valid."
    fi
    rm -f "$tmp"
  fi
}

# ----------------------------- VERIFIKASI ---------------------------------------
verify() {
  step "Verifikasi"
  local fail=0 ip4 ts_ip
  ip4="$(ip -4 -br addr show "$IFACE" | awk '{print $3}')"
  ts_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"

  check() { if eval "$2" >/dev/null 2>&1; then c_ok "$1"; else c_err "$1"; fail=1; fi; }

  check "Gateway $GATEWAY terjangkau"         "ping -c 2 -W 2 $GATEWAY"
  check "Internet (1.1.1.1) terjangkau"       "ping -c 2 -W 2 1.1.1.1"
  check "DNS berfungsi (tailscale.com)"       "getent hosts tailscale.com"
  check "Layanan ssh aktif"                   "systemctl is-active ssh"
  check "Layanan tailscaled aktif"            "systemctl is-active tailscaled"
  check "Tailscale terhubung"                 "tailscale status"
  check "Akses HTTPS ke Anthropic (untuk Claude Code)" "curl -sS -o /dev/null --max-time 10 https://claude.ai"
  if id "$CLAUDE_USER" >/dev/null 2>&1 && [[ $CLAUDE_SUDO_NOPASSWD -eq 1 ]]; then
    check "sudo tanpa password untuk $CLAUDE_USER" "sudo -u $CLAUDE_USER sudo -n true"
  fi

  cat <<EOF

------------------------------------------------------------
 RINGKASAN
   Hostname       : $SERVER_HOSTNAME
   IP LAN         : $ip4 (interface $IFACE)
   Gateway / DNS  : $GATEWAY / $DNS_SERVERS
   IP Tailscale   : ${ts_ip:-belum ada}
   User admin     : $ADMIN_USER
   User Claude    : $CLAUDE_USER
   Backup         : $BACKUP_DIR
   Log            : $LOG_FILE
------------------------------------------------------------
 LANGKAH MANUAL BERIKUTNYA
   1. Admin console Tailscale > Machines: pastikan $SERVER_HOSTNAME bertag
      tag:server (otomatis bila pakai auth key bertag; bila login via URL,
      beri tag manual lewat "Edit ACL tags").
   2. Dari laptop (hotspot HP): ssh cng-prod  dan  ssh cng-claude -> sudo -n true
   3. Reboot server sekali, lalu ulangi tes no. 2.
   4. Hapus skrip ini dari server & flashdisk bila berisi auth key:
        shred -u $(readlink -f "$0")
------------------------------------------------------------
EOF
  [[ $fail -eq 0 ]] && c_ok "Semua pemeriksaan lolos." || c_warn "Ada pemeriksaan yang gagal, lihat di atas."
}

main() {
  preflight
  setup_static_ip
  setup_packages
  setup_admin_key
  setup_tailscale
  setup_claude_user
  verify
}

main "$@"
