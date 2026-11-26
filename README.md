# setup-remote

Skrip untuk menyiapkan akses remote ke server Ubuntu on-premis (cng-prod):
IP LAN tetap, SSH key, Tailscale, dan user `claudeops` untuk Claude.

## Pemakaian

Jalankan dari konsol fisik server, sebagai user admin (bukan root):

```
curl -fsSL https://raw.githubusercontent.com/krisbimantara/setup-remote/main/setup-remote-access.sh -o setup.sh
sudo bash setup.sh
```

Skrip akan menanyakan:

1. IP statis (Enter untuk melewati)
2. Tailscale auth key (input tersembunyi)
3. Konfirmasi `netplan try` (tekan Enter dalam 120 detik bila jaringan normal)

Log: `/var/log/setup-remote-access.log`

## Catatan

- Repo ini public. Jangan pernah commit auth key Tailscale atau rahasia lain.
- `claudeops` diberi `NOPASSWD:ALL` sementara. Cabut setelah setup:
  `sudo rm /etc/sudoers.d/90-claudeops`
