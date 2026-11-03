#!/bin/sh
set -ex  # Exit on error and print commands

echo "=== Starting RKE2 Server Installation ==="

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

echo "=== Running RKE2 server installer ==="
sudo env INSTALL_RKE2_VERSION="$INSTALL_RKE2_VERSION" INSTALL_RKE2_CHANNEL="${INSTALL_RKE2_CHANNEL:-stable}" ./install.sh

echo "=== Configuring RKE2 server ==="
sudo mkdir -p /etc/rancher/rke2
sudo cp ~/packertmp/server-config.yaml /etc/rancher/rke2/config.yaml
echo "=== Configuration file copied ==="
cat /etc/rancher/rke2/config.yaml

# A joining server is neither enabled nor started here; Start-Rke2OnNode starts it after the
# post-build power cycles so no image pull can be interrupted by a forced shutdown.
# Only the first server must run during the build, to produce node-token and rke2.yaml.
if grep -q "^server:" /etc/rancher/rke2/config.yaml; then
    echo "=== Joining server - rke2-server will be started after provisioning completes ==="
else
    echo "=== Enabling RKE2 server service ==="
    sudo systemctl enable rke2-server.service

    echo "=== Starting RKE2 server service ==="
    # Don't exit on failure - service might take time to start
    sudo systemctl start rke2-server.service || echo "Initial start command returned non-zero, but will wait for service to become active..."

    echo "=== Waiting for RKE2 server to be ready ==="
    timeout 600 sh -c 'until sudo systemctl is-active --quiet rke2-server.service; do echo "Waiting for rke2-server..."; sleep 5; done' || (echo "=== RKE2 server failed to start! Checking logs ===" && sudo journalctl -u rke2-server --no-pager -n 100 && exit 1)

    echo "=== First server - waiting for node-token file ==="
    timeout 300 sh -c 'until [ -f /var/lib/rancher/rke2/server/node-token ]; do echo "Waiting for node-token..."; sleep 5; done' || (echo "=== node-token file not created! Checking logs ===" && sudo journalctl -u rke2-server --no-pager -n 50 && exit 1)

    echo "=== Copying credentials and token ==="
    sudo cp /etc/rancher/rke2/rke2.yaml .
    sudo chown $USER:$USER rke2.yaml
    sudo cp /var/lib/rancher/rke2/server/node-token .
    sudo chown $USER:$USER node-token
fi

echo "=== Setting vm.max_map_count for Elastic ==="
echo 'vm.max_map_count=262144' | sudo tee -a /etc/sysctl.conf
printf 'fs.inotify.max_user_instances=1280\nfs.inotify.max_user_watches=655360\n' | sudo tee /etc/sysctl.d/99-inotify.conf
sudo sysctl -p
sudo sysctl -p /etc/sysctl.d/99-inotify.conf

echo "=== Disabling cloud-init (no datasource present on real boots; stop it from timing out searching every boot) ==="
sudo touch /etc/cloud/cloud-init.disabled
sudo systemctl disable --now cloud-init.service cloud-config.service cloud-final.service cloud-init-local.service 2>/dev/null || true

echo "=== Cleaning up provisioning artifacts ==="
rm -f ~/install.sh
rm -rf ~/packertmp
# Note: ~/rke2.yaml and ~/node-token are intentionally left for first-server bootstrap retrieval.

echo "=== RKE2 Server Installation Complete ==="
sync