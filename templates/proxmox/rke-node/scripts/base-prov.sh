#!/bin/bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

while [ ! -f /var/lib/cloud/instance/boot-finished ]; do echo 'Waiting for cloud-init...'; sleep 1; done

while sudo fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do echo 'Waiting for apt lock...'; sleep 1; done

sudo rm /etc/ssh/ssh_host_*
sudo truncate -s 0 /etc/machine-id
#sudo lvextend -l+100%FREE $(sudo lvdisplay -C -o "lv_path" --noheadings)
#sudo resize2fs $(df / --output=source | sed -e /Filesystem/d)
sudo apt update
sudo apt install -y nfs-common apt-transport-https ca-certificates curl

# Prevent grub-pc's postinst from blocking on the critical-priority
# grub-pc/install_devices debconf question during unattended upgrades.
# This does not touch the existing bootloader; it just skips re-running
# grub-install, which isn't needed since it's already installed.
echo "grub-pc grub-pc/install_devices_empty boolean true" | sudo debconf-set-selections
echo "grub-pc grub-pc/install_devices multiselect" | sudo debconf-set-selections

if [ -n "${KERNEL_PIN_VERSION:-}" ]; then
    echo "=== Pinning kernel to ${KERNEL_PIN_VERSION}-generic ==="
    sudo apt install -y "linux-image-${KERNEL_PIN_VERSION}-generic" "linux-headers-${KERNEL_PIN_VERSION}-generic"
    KERNEL_METAS=$( (dpkg -l 'linux-generic*' 'linux-image-generic*' 'linux-headers-generic*' 2>/dev/null || true) | awk '/^ii/ {print $2}')
    if [ -n "$KERNEL_METAS" ]; then
        sudo apt-mark hold $KERNEL_METAS
    fi
    sudo sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
    sudo update-grub
    GRUB_ID=$(sudo grep -oE 'gnulinux-advanced-[0-9a-f-]+' /boot/grub/grub.cfg | head -1 | sed 's/gnulinux-advanced-//')
    if ! sudo grep -q "gnulinux-${KERNEL_PIN_VERSION}-generic-advanced-${GRUB_ID}" /boot/grub/grub.cfg; then
        echo "GRUB entry for ${KERNEL_PIN_VERSION}-generic not found in grub.cfg" >&2
        exit 1
    fi
    sudo grub-set-default "gnulinux-advanced-${GRUB_ID}>gnulinux-${KERNEL_PIN_VERSION}-generic-advanced-${GRUB_ID}"
    sudo grub-editenv list
fi

sudo apt upgrade -y -o Dpkg::Options::="--force-confold"
sudo apt autoremove -y --purge
sudo apt -y clean
sudo apt -y autoclean

sudo swapoff -a
sudo sed -i '/swap/d' /etc/fstab
sudo rm -f /swap.img

sudo sync