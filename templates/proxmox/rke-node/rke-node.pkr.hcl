packer {
  required_plugins {
    proxmox = {
      version = ">= 1.2.4"
      source  = "github.com/hashicorp/proxmox"
    }
  }
}

variable "cpus" {
  type    = string
  default = "2"
}

variable "memory" {
  type    = string
  default = "4096"
}

variable "disk_size" {
  type    = string
  default = "64G"
}

variable "files_dirs" {
  type    = list(string)
  default = ["./templates/proxmox/rke-node/files/"]
}

variable "http" {
  type    = string
  default = "http"
}

variable "iso_checksum" {
  type    = string
  default = "sha256:cc8a95cde20f6ced61a322420de00f10cc3c90ced545daa46cb9c1a117f1d927"
}

variable "iso_file" {
  type    = string
  default = "local:iso/ubuntu-26.04.1-live-server-amd64.iso"
}

variable "mac_address" {
  type    = string
  default = ""
}

variable "password" {
  type    = string
  default = "ubuntu"
}

variable "provisioning_scripts" {
  type    = list(string)
}

variable "kernel_pin_version" {
  type        = string
  default     = "7.0.0-38"
  description = "Kernel ABI to install, make the GRUB default and hold (e.g. 7.0.0-38). Empty disables pinning."
}

variable "px_node" {
  type    = string
  default = "pmxdell"
}

variable "px_cluster_address" {
  type    = string
  default = "pxhp.gerega.net"
}

variable "storage_pool" {
  type    = string
  default = "local-lvm"
}

variable "switch" {
  type    = string
  default = "vmbr0"
}

variable "username" {
  type    = string
  default = "ubuntu"
}

variable "vm_name" {
  type    = string
  default = "rke2-node"
}

variable "px_user" {
  type    = string
  default = ""
}

variable "px_token" {
  type      = string
  default   = ""
  sensitive = true
}

variable "runner_ip_address" {
  type    = string
  default = env("RUNNER_IP_ADDRESS")
}

variable "vlan_tag" {
  type    = number
  default = 50
}

variable "vm_id" {
  type    = string
}

variable "rke2_version" {
  type    = string
  default = ""
  description = "RKE2 version to install (e.g., 'v1.28.5+rke2r1'). Leave empty to use channel."
}

variable "rke2_channel" {
  type    = string
  default = "stable"
  description = "RKE2 channel to use (stable, latest, testing, or specific minor like v1.28). Ignored if rke2_version is set."
}

source "proxmox-iso" "rke2_node" {
  boot_command        = [ "<esc><wait>",
                          "c",
                          "linux /casper/vmlinuz quiet autoinstall ip=dhcp multipath=off ds=nocloud-net\\;s=http://${var.runner_ip_address}:{{ .HTTPPort }}/", "<enter><wait3s>",
                          "initrd /casper/initrd", "<enter><wait3s>","boot", "<enter>"]
  boot_wait           = "10s"
  disks {
    disk_size         = "${var.disk_size}"
    storage_pool      = "${var.storage_pool}"
    type              = "scsi"
    discard           = true
    ssd               = true
  }

  machine                  = "q35"
  scsi_controller          = "virtio-scsi-single"
  http_directory           = "${var.http}"
  insecure_skip_tls_verify = true
  qemu_agent               = true
  task_timeout             = "5m"

  boot_iso {
    iso_checksum        = "${var.iso_checksum}"
    iso_file            = "${var.iso_file}"
    iso_storage_pool    = "local"
  }

  network_adapters {
    bridge = "${var.switch}"
    model  = "virtio"
    vlan_tag = var.vlan_tag
    mac_address = var.mac_address == "" ? null : var.mac_address
  }

  node                 = "${var.px_node}"
  proxmox_url          = "https://${var.px_cluster_address}:8006/api2/json"
  ssh_password         = "${var.password}"
  ssh_timeout          = "1h"
  ssh_username         = "${var.username}"
  template_name        = "${var.vm_name}"
  username             = "${var.px_user}"
  token                = "${var.px_token}"

  skip_convert_to_template = true

  cpu_type            = "host"
  cores               = "${var.cpus}"
  memory              = "${var.memory}"
  vm_name             = "${var.vm_name}"
  vm_id               = "${var.vm_id}"
}

build {
  sources = ["source.proxmox-iso.rke2_node"]

  # Base OS prep: waits for cloud-init itself, updates packages, disables swap.
  provisioner "shell" {
    inline = ["mkdir -p ~/packertmp"]
  }

  provisioner "shell" {
    script           = "${path.root}/scripts/base-prov.sh"
    environment_vars = ["KERNEL_PIN_VERSION=${var.kernel_pin_version}"]
  }

  # RKE2 install: copy generated node config, then run the server/agent install script.
  provisioner "file" {
    destination = "~/packertmp"
    sources     = "${var.files_dirs}"
  }

  provisioner "shell" {
    scripts           = "${var.provisioning_scripts}"
    expect_disconnect = false
    environment_vars  = [
      "INSTALL_RKE2_VERSION=${var.rke2_version}",
      "INSTALL_RKE2_CHANNEL=${var.rke2_channel}"
    ]
  }
}
