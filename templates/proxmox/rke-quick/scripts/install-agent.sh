#!/bin/sh
set -ex  # Exit on error and print commands

echo "=== Starting RKE2 Agent Installation ==="

# Display version configuration
echo "=== RKE2 Version Configuration ==="
if [ -n "$INSTALL_RKE2_VERSION" ]; then
    echo "Installing specific version: $INSTALL_RKE2_VERSION"
else
    echo "Using channel: ${INSTALL_RKE2_CHANNEL:-stable}"
fi

echo "=== Expanding root logical volume to fill disk ==="
# Ubuntu cloud-image LVM leaves the rest of the disk unallocated in the VG.
# cloud-init growpart extends the partition/PV, but not the LV, so reclaim it here.
ROOT_LV=$(findmnt -no SOURCE / 2>/dev/null || true)
if [ -n "$ROOT_LV" ] && sudo lvs "$ROOT_LV" >/dev/null 2>&1; then
    sudo lvextend -l +100%FREE "$ROOT_LV" && echo "LV extended" || echo "No free extents to claim (already full)"
    sudo resize2fs "$ROOT_LV" || echo "resize2fs reported no change"
else
    echo "Root ($ROOT_LV) is not an LVM volume; skipping LV extend"
fi

echo "=== Downloading RKE2 installer ==="
curl -sfL https://get.rke2.io --output install.sh
sudo chmod +x install.sh

echo "=== Running RKE2 agent installer ==="
sudo INSTALL_RKE2_TYPE="agent" ./install.sh

echo "=== Configuring RKE2 agent ==="
sudo mkdir -p /etc/rancher/rke2
sudo cp ~/packertmp/agent-config.yaml /etc/rancher/rke2/config.yaml
echo "=== Configuration file copied ==="
cat /etc/rancher/rke2/config.yaml

echo "=== Enabling RKE2 agent service ==="
sudo systemctl enable rke2-agent.service

echo "=== Starting RKE2 agent service ==="
sudo systemctl start rke2-agent.service

echo "=== Waiting for RKE2 agent to be ready ==="
timeout 300 sh -c 'until sudo systemctl is-active --quiet rke2-agent.service; do echo "Waiting for rke2-agent..."; sleep 5; done' || (echo "=== RKE2 agent failed to start! Checking logs ===" && sudo journalctl -u rke2-agent --no-pager -n 50 && exit 1)

echo "=== Setting vm.max_map_count for Elastic ==="
echo 'vm.max_map_count=262144' | sudo tee -a /etc/sysctl.conf
sudo sysctl -p

echo "=== Disabling cloud-init (drive removed by provisioner; stop service from rescanning each boot) ==="
sudo touch /etc/cloud/cloud-init.disabled
sudo systemctl disable --now cloud-init.service cloud-config.service cloud-final.service cloud-init-local.service 2>/dev/null || true

echo "=== Cleaning up provisioning artifacts ==="
rm -f ~/install.sh
rm -rf ~/packertmp

echo "=== RKE2 Agent Installation Complete ==="
sync