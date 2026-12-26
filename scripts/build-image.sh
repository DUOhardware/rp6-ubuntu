#!/bin/bash
set -euo pipefail

KERNEL_DEB="$1"
GITHUB_REPO="$2"
OUT_IMG="RP6-Ubuntu-Gaming-$(date +%Y%m%d).img"
ROOTFS_DIR="/tmp/rp6-rootfs"

echo "=== 1. Bootstrap Ubuntu 24.04 (noble) arm64 ==="
mkdir -p "$ROOTFS_DIR"
debootstrap --arch=arm64 --variant=minbase noble "$ROOTFS_DIR" http://ports.ubuntu.com/ubuntu-ports/

for dir in dev dev/pts proc sys run; do
  mount --bind "/$dir" "$ROOTFS_DIR/$dir"
done
cp /etc/resolv.conf "$ROOTFS_DIR/etc/resolv.conf"

cleanup() {
  for dir in run sys proc dev/pts dev; do
    umount -lf "$ROOTFS_DIR/$dir" 2>/dev/null || true
  done
  losetup -D 2>/dev/null || true
}
trap cleanup EXIT

echo "=== 2. Install Base OS, Turnip Mesa, Bluetooth, Desktop & Gamescope ==="
cp "$KERNEL_DEB" "$ROOTFS_DIR/tmp/rocknix-kernel.deb"

chroot "$ROOTFS_DIR" /bin/bash -e <<'EOF'
export DEBIAN_FRONTEND=noninteractive

cat <<SOURCES > /etc/apt/sources.list
deb http://ports.ubuntu.com/ubuntu-ports/ noble main restricted universe multiverse
deb http://ports.ubuntu.com/ubuntu-ports/ noble-updates main restricted universe multiverse
deb http://ports.ubuntu.com/ubuntu-ports/ noble-security main restricted universe multiverse
SOURCES

apt-get update
apt-get install -y systemd-sysv sudo network-manager software-properties-common \
  curl wget git locales pipewire pipewire-pulse wireplumber seatd gamescope \
  vulkan-tools mesa-vulkan-drivers libgl1-mesa-dri squashfs-tools python3 socat \
  zram-tools bluez blueman labwc waybar pcmanfm lxterminal xwayland cloud-guest-utils

# Lock generic Ubuntu kernels so apt never overwrites ROCKNIX's kernel
apt-mark hold linux-image-* linux-headers-*

# Add kisak-mesa PPA for Adreno 740 Turnip Vulkan drivers
add-apt-repository -y ppa:kisak/kisak-mesa
apt-get update && apt-get upgrade -y

# Configure ZRAM
cat <<ZRAM > /etc/default/zramswap
ALGO=zstd
PERCENT=50
ZRAM

# Create gamer user (password: gamer)
useradd -m -s /bin/bash -G sudo,video,render,input,seat,bluetooth gamer
echo "gamer:gamer" | chpasswd
echo "gamer ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/gamer

# Install ROCKNIX SM8550 Kernel DEB
dpkg -i /tmp/rocknix-kernel.deb
rm -f /tmp/rocknix-kernel.deb
EOF

echo "=== 3. Install FEX-Emu, Steam & Proton-CachyOS (arm64) ==="
chroot "$ROOTFS_DIR" su - gamer -c "bash -e" <<'EOF'
sudo add-apt-repository -y ppa:fex-emu/fex
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y fex-emu-armv8.4

# Fetch x86_64 RootFS for FEX
FEXRootFSFetcher -y -x

# Enable Vulkan Thunking to host Adreno Turnip driver
mkdir -p ~/.fex-emu
cat <<FEXCFG > ~/.fex-emu/Config.json
{
  "Config": {
    "ThunkHostLibs": "libvulkan.so",
    "Multiblock": "1"
  }
}
FEXCFG

# Install Steam Launcher
wget -q https://repo.steampowered.com/steam/archive/stable/steam-launcher_latest_all.deb -O /tmp/steam.deb
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/steam.deb
rm -f /tmp/steam.deb

# Install Proton-CachyOS (arm64 SLR build)
mkdir -p ~/.local/share/Steam/compatibilitytools.d/
PROTON_URL=$(curl -s https://api.github.com/repos/CachyOS/proton-cachyos/releases/latest \
  | grep "browser_download_url.*slr-arm64.tar.xz\"" | cut -d '"' -f 4)
wget -q "$PROTON_URL" -O /tmp/proton-cachyos-arm64.tar.xz
tar -xJf /tmp/proton-cachyos-arm64.tar.xz -C ~/.local/share/Steam/compatibilitytools.d/
touch ~/.local/share/Steam/compatibilitytools.d/.installed_$(basename "$PROTON_URL")
rm -f /tmp/proton-cachyos-arm64.tar.xz
EOF

echo "=== 4. Configure Fan Control, Gaming/Desktop Switcher & Auto-Updater ==="
chroot "$ROOTFS_DIR" /bin/bash -e <<EOF
# --- A. RP6 PWM Fan Curve & Performance Profile Daemon ---
mkdir -p /etc/rp6
echo "balanced" > /etc/rp6/profile

cat <<'FAN' > /usr/local/bin/rp6-fan-daemon
#!/bin/bash
while true; do
  PROFILE=\$(cat /etc/rp6/profile 2>/dev/null || echo "balanced")
  MAX_TEMP=0
  for z in /sys/class/thermal/thermal_zone*/temp; do
    [ -r "\$z" ] || continue
    T=\$(cat "\$z" 2>/dev/null || echo 0)
    [ "\$T" -gt "\$MAX_TEMP" ] && MAX_TEMP=\$T
  done
  TEMP_C=\$((MAX_TEMP / 1000))

  PWM=0
  case "\$PROFILE" in
    quiet)
      if [ "\$TEMP_C" -ge 80 ]; then PWM=180
      elif [ "\$TEMP_C" -ge 65 ]; then PWM=100
      elif [ "\$TEMP_C" -ge 55 ]; then PWM=60
      else PWM=0; fi
      ;;
    performance)
      if [ "\$TEMP_C" -ge 70 ]; then PWM=255
      elif [ "\$TEMP_C" -ge 55 ]; then PWM=190
      elif [ "\$TEMP_C" -ge 45 ]; then PWM=130
      else PWM=90; fi
      ;;
    *) # balanced
      if [ "\$TEMP_C" -ge 75 ]; then PWM=255
      elif [ "\$TEMP_C" -ge 62 ]; then PWM=165
      elif [ "\$TEMP_C" -ge 50 ]; then PWM=100
      else PWM=0; fi
      ;;
  esac

  for hw in /sys/class/hwmon/hwmon*/pwm1; do
    if [ -w "\$hw" ]; then
      DIR=\$(dirname "\$hw")
      [ -w "\$DIR/pwm1_enable" ] && echo 1 > "\$DIR/pwm1_enable" 2>/dev/null || true
      echo "\$PWM" > "\$hw" 2>/dev/null || true
    fi
  done
  sleep 3
done
FAN
chmod +x /usr/local/bin/rp6-fan-daemon

cat <<'MODE' > /usr/local/bin/rp6-mode
#!/bin/bash
case "\${1:-}" in
  quiet|balanced|performance)
    echo "\$1" | sudo tee /etc/rp6/profile >/dev/null
    GOV="schedutil"
    [ "\$1" = "performance" ] && GOV="performance"
    [ "\$1" = "quiet" ] && GOV="powersave"
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
      [ -w "\$g" ] && echo "\$GOV" | sudo tee "\$g" >/dev/null || true
    done
    echo "RP6 profile set to: \$1 (CPU governor: \$GOV)"
    ;;
  *)
    echo "Usage: rp6-mode [quiet|balanced|performance]"
    echo "Current profile: \$(cat /etc/rp6/profile 2>/dev/null || echo balanced)"
    ;;
esac
MODE
chmod +x /usr/local/bin/rp6-mode

cat <<FANSVC > /etc/systemd/system/rp6-fan.service
[Unit]
Description=RP6 PWM Fan Curve Controller
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/bin/rp6-fan-daemon
Restart=always

[Install]
WantedBy=multi-user.target
FANSVC

# --- B. Gaming Mode <-> Desktop Mode Session Loop ---
cat <<'SESSION' > /usr/local/bin/rp6-session-manager
#!/bin/bash
export STEAMOS=1
export STEAM_RUNTIME=1
export PROTON_USE_ARM64=1

while true; do
  if [ -f /tmp/rp6-desktop-mode ]; then
    rm -f /tmp/rp6-desktop-mode
    labwc
  else
    gamescope -W 1920 -H 1080 -r 120 -e -- FEXBash -c "steam -gamepadui -steamos3" || true
    if [ ! -f /tmp/rp6-rebooting ]; then
      touch /tmp/rp6-desktop-mode
    fi
  fi
done
SESSION
chmod +x /usr/local/bin/rp6-session-manager

mkdir -p /home/gamer/Desktop /home/gamer/.config/labwc
cat <<'RET' > /home/gamer/Desktop/Return-to-Gaming-Mode.desktop
[Desktop Entry]
Name=Return to Gaming Mode
Comment=Switch back to Steam Big Picture Gaming Mode
Exec=pkill -TERM labwc
Icon=steam
Terminal=false
Type=Application
RET

cat <<'FANPERF' > /home/gamer/Desktop/Fan-Performance-Mode.desktop
[Desktop Entry]
Name=Fan: Performance Mode
Comment=Set RP6 Fan & CPU to Performance
Exec=lxterminal -e "rp6-mode performance; sleep 1"
Icon=utilities-system-monitor
Terminal=false
Type=Application
FANPERF

cat <<'FANBAL' > /home/gamer/Desktop/Fan-Balanced-Mode.desktop
[Desktop Entry]
Name=Fan: Balanced Mode
Comment=Set RP6 Fan & CPU to Balanced
Exec=lxterminal -e "rp6-mode balanced; sleep 1"
Icon=utilities-system-monitor
Terminal=false
Type=Application
FANBAL

chmod +x /home/gamer/Desktop/*.desktop

cat <<'AUTOSTART' > /home/gamer/.config/labwc/autostart
waybar >/dev/null 2>&1 &
pcmanfm --desktop >/dev/null 2>&1 &
blueman-applet >/dev/null 2>&1 &
AUTOSTART
chown -R gamer:gamer /home/gamer/Desktop /home/gamer/.config

mkdir -p /etc/systemd/system/getty@tty1.service.d
cat <<AUTOLOGIN > /etc/systemd/system/getty@tty1.service.d/autologin.conf
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin gamer --noclear %I \$TERM
AUTOLOGIN

cat <<'PROFILE' >> /home/gamer/.profile
if [ -z "\$DISPLAY" ] && [ "\$(tty)" = "/dev/tty1" ]; then
  exec /usr/local/bin/rp6-session-manager
fi
PROFILE
chown gamer:gamer /home/gamer/.profile

# --- C. Background Auto-Updater (Kernel + Proton + FEX + Ubuntu) ---
cat <<'UPDATER' > /usr/local/bin/rp6-auto-update
#!/bin/bash
set -e
REPO="$GITHUB_REPO"
COMP_DIR="/home/gamer/.local/share/Steam/compatibilitytools.d"

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
sudo -u gamer FEXRootFSFetcher -y -x || true

PROTON_URL=\$(curl -s https://api.github.com/repos/CachyOS/proton-cachyos/releases/latest \
  | grep "browser_download_url.*slr-arm64.tar.xz\"" | cut -d '"' -f 4)
if [ -n "\$PROTON_URL" ]; then
  FNAME=\$(basename "\$PROTON_URL")
  if [ ! -f "\$COMP_DIR/.installed_\$FNAME" ]; then
    curl -L "\$PROTON_URL" -o "/tmp/\$FNAME"
    sudo -u gamer tar -xJf "/tmp/\$FNAME" -C "\$COMP_DIR/"
    rm -f "/tmp/\$FNAME" "\$COMP_DIR"/.installed_*
    touch "\$COMP_DIR/.installed_\$FNAME"
  fi
fi

KERNEL_URL=\$(curl -s "https://api.github.com/repos/\$REPO/releases/latest" \
  | grep "browser_download_url.*rocknix-rp6-kernel.*arm64.deb\"" | cut -d '"' -f 4)
if [ -n "\$KERNEL_URL" ]; then
  DEB_NAME=\$(basename "\$KERNEL_URL")
  if [ ! -f "/var/lib/\$DEB_NAME.installed" ]; then
    curl -L "\$KERNEL_URL" -o "/tmp/\$DEB_NAME"
    dpkg -i "/tmp/\$DEB_NAME"
    rm -f "/tmp/\$DEB_NAME" /var/lib/rocknix-rp6-kernel*.installed
    touch "/var/lib/\$DEB_NAME.installed"
  fi
fi
UPDATER
chmod +x /usr/local/bin/rp6-auto-update

cat <<SVC > /etc/systemd/system/rp6-auto-update.service
[Unit]
Description=Auto-update RP6 Ubuntu, Turnip Mesa, FEX, Proton-CachyOS, and ROCKNIX Kernel
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/rp6-auto-update
SVC

cat <<TMR > /etc/systemd/system/rp6-auto-update.timer
[Unit]
Description=Daily Background RP6 OS & Kernel Update

[Timer]
OnBootSec=2min
OnUnitActiveSec=24h
Persistent=true

[Install]
WantedBy=timers.target
TMR

systemctl enable rp6-auto-update.timer rp6-fan.service bluetooth NetworkManager seatd zramswap

# 4GB disk swapfile
fallocate -l 4G /swapfile
chmod 600 /swapfile
mkswap /swapfile
echo "/swapfile none swap sw 0 0" >> /etc/fstab

apt-get clean
EOF

for dir in run sys proc dev/pts dev; do
  umount -lf "$ROOTFS_DIR/$dir"
done

echo "=== 5. Assemble Flashable Image Using Official ROCKNIX SM8550 Boot Partition ==="
ROCKNIX_URL=$(curl -s https://api.github.com/repos/ROCKNIX/distribution/releases/latest \
  | grep "browser_download_url.*SM8550.*img.gz\"" | head -n 1 | cut -d '"' -f 4)
wget -q "$ROCKNIX_URL" -O /tmp/rocknix.img.gz
gunzip /tmp/rocknix.img.gz

truncate -s 16G "$OUT_IMG"
parted -s "$OUT_IMG" mklabel gpt
parted -s "$OUT_IMG" mkpart primary fat32 16MiB 528MiB
parted -s "$OUT_IMG" set 1 esp on
parted -s "$OUT_IMG" mkpart primary ext4 528MiB 100%

LOOP_SRC=$(losetup --find --show --partscan /tmp/rocknix.img)
LOOP_DST=$(losetup --find --show --partscan "$OUT_IMG")

mkfs.vfat -F 32 -n ROCKNIX_BOOT "${LOOP_DST}p1"
mkfs.ext4 -F -L RP6_UBUNTU "${LOOP_DST}p2"

mkdir -p /mnt/src_p1 /mnt/dst_p1 /mnt/dst_p2
mount "${LOOP_SRC}p1" /mnt/src_p1
mount "${LOOP_DST}p1" /mnt/dst_p1
mount "${LOOP_DST}p2" /mnt/dst_p2

cp -a /mnt/src_p1/* /mnt/dst_p1/
cp -a "$ROOTFS_DIR"/* /mnt/dst_p2/

cp /mnt/dst_p2/boot/Image /mnt/dst_p1/
cp -r /mnt/dst_p2/boot/dtbs /mnt/dst_p1/

P1_UUID=$(blkid -s UUID -o value "${LOOP_DST}p1")
P2_UUID=$(blkid -s UUID -o value "${LOOP_DST}p2")

cat <<FSTAB >> /mnt/dst_p2/etc/fstab
UUID=$P1_UUID  /boot  vfat  defaults,umask=0000  0  2
UUID=$P2_UUID  /      ext4  defaults,noatime     0  1
FSTAB

find /mnt/dst_p1 -type f -name "*.conf" -exec sed -i \
  -e "s|boot=[^ ]*||g" \
  -e "s|disk=[^ ]*||g" \
  -e "s|options |options root=UUID=$P2_UUID rootwait rw |g" {} +

umount /mnt/src_p1 /mnt/dst_p1 /mnt/dst_p2
losetup -d "$LOOP_SRC" "$LOOP_DST"
rm -f /tmp/rocknix.img

echo "=== 6. Compressing Final Image ==="
gzip -6 "$OUT_IMG"
echo "Built ${OUT_IMG}.gz successfully!"
