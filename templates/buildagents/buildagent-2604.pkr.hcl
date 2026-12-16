packer {
  required_plugins {
    proxmox = {
      version = ">= 1.2.4"
      source  = "github.com/hashicorp/proxmox"
    }
  }
}

# --- VM creation (see templates/proxmox/rke-node/rke-node.pkr.hcl) ---

variable "cpus" {
  type    = string
  default = "4"
}

variable "memory" {
  type    = string
  default = "8192"
}

variable "disk_size" {
  type    = string
  default = "120G"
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
  default = "buildagent-2604"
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

# --- Build-agent provisioning (see templates/buildagents/null-2604.pkr.hcl) ---

variable "files_dirs" {
  type    = list(string)
  default = ["./templates/buildagents/files/"]
}

variable "helper_script_folder" {
  type    = string
  default = "/imagegeneration/helpers"
}

variable "image_folder" {
  type    = string
  default = "/imagegeneration"
}

variable "image_os" {
  type    = string
  default = "ubuntu26"
}

variable "image_version" {
  type    = string
  default = "dev"
}

variable "imagedata_file" {
  type    = string
  default = "/imagegeneration/imagedata.json"
}

variable "installer_script_folder" {
  type    = string
  default = "/imagegeneration/installers"
}

variable "ms_agent_org_url" {
  type    = string
  default = ""
}

variable "ms_agent_pool" {
  type    = string
  default = "Default"
}

variable "ms_agent_pat" {
  type      = string
  default   = ""
  sensitive = true
}

variable "ms_agent_url" {
  type    = string
  default = "https://vstsagentpackage.azureedge.net/agent/3.234.0"
}

variable "ms_agent_filename" {
  type    = string
  default = "vsts-agent-linux-x64-3.234.0.tar.gz"
}

variable "provisioning_scripts" {
  type    = list(string)
  default = ["./templates/buildagents/scripts/buildagent-prov.sh"]
}

variable "run_validation_diskspace" {
  type    = string
  default = "false"
}

variable "dockerhub_login" {
  type    = string
  default = ""
}

variable "dockerhub_password" {
  type    = string
  default = ""
}

source "proxmox-iso" "buildagent" {
  boot_command        = [ "<esc><wait>",
                          "c",
                          "linux /casper/vmlinuz quiet autoinstall ip=dhcp multipath=off ds=nocloud-net\\;s=http://${var.runner_ip_address}:{{ .HTTPPort }}/", "<enter><wait3s>",
                          "initrd /casper/initrd", "<enter><wait3s>","boot", "<enter>"]
  boot_wait           = "10s"
  disks {
    disk_size         = "${var.disk_size}"
    storage_pool      = "${var.storage_pool}"
    type              = "scsi"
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
  sources = ["source.proxmox-iso.buildagent"]

  provisioner "shell" {
    inline = ["cloud-init status --wait"]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    remote_folder   = "/var/tmp"
    inline          = [
      "growpart /dev/sda 3 || true",
      "pvresize /dev/sda3",
      "lvextend -l +100%FREE /dev/ubuntu-vg/ubuntu-lv",
      "resize2fs /dev/ubuntu-vg/ubuntu-lv",
      "systemctl stop tmp.mount",
      "systemctl mask tmp.mount"
    ]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline          = ["mkdir ${var.image_folder}", "chmod 777 ${var.image_folder}"]
  }

  provisioner "file" {
    destination = "${var.image_folder}"
    sources     = "${var.files_dirs}"
  }

  provisioner "shell" {
    scripts = "${var.provisioning_scripts}"
  }

  provisioner "file" {
    destination = "${var.helper_script_folder}"
    source      = "${path.root}/lib/virtual-environments/images/ubuntu/scripts/helpers"
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    script          = "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-apt-mock.sh"
  }

  # configure-apt-sources.sh only rewrites the Azure mirror URL into the mirror list;
  # the autoinstall pins archive.ubuntu.com, so point it back at the Azure URL first.
  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline          = [
      "sed -i 's|http://archive\\.ubuntu\\.com/ubuntu/\\?$|http://azure.archive.ubuntu.com/ubuntu/|' /etc/apt/sources.list.d/ubuntu.sources"
    ]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}","DEBIAN_FRONTEND=noninteractive"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = [
                        "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-ms-repos.sh",
                        "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-apt-sources.sh",
                        "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-apt.sh"]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    script          = "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-limits.sh"
  }

  provisioner "file" {
    destination = "${var.installer_script_folder}"
    source      = "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build"
  }

  provisioner "file" {
    destination = "${var.image_folder}"
    sources     = [
      "${path.root}/lib/virtual-environments/images/ubuntu/assets/post-gen",
      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/tests",
      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/docs-gen"
    ]
  }

  provisioner "file" {
    destination = "${var.image_folder}/docs-gen/"
    source      = "${path.root}/lib/virtual-environments/helpers/software-report-base"
  }

  provisioner "file" {
    destination = "${var.installer_script_folder}/toolset.json"
    source      = "${path.root}/lib/virtual-environments/images/ubuntu/toolsets/toolset-2604.json"
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline          = [
      "mv ${var.image_folder}/docs-gen ${var.image_folder}/SoftwareReport",
      "mv ${var.image_folder}/post-gen ${var.image_folder}/post-generation"
    ]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "IMAGE_VERSION=${var.image_version}", "IMAGEDATA_FILE=${var.imagedata_file}"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-image-data.sh"]
  }

  provisioner "shell" {
    environment_vars = ["IMAGE_VERSION=${var.image_version}", "IMAGE_OS=${var.image_os}", "HELPER_SCRIPTS=${var.helper_script_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/scripts/configure-environment.sh"]
  }

  provisioner "shell" {
    environment_vars = ["DEBIAN_FRONTEND=noninteractive", "HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-apt-vital.sh"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-powershell.sh"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} pwsh -f {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/Install-PowerShellModules.ps1", "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/Install-PowerShellAzModules.ps1"]
  }

  provisioner "shell" {
  environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}", "DEBIAN_FRONTEND=noninteractive"]
  execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
  scripts          = [
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-actions-cache.sh",

                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-apt-common.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-azcopy.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-azure-cli.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-azure-devops-cli.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-bicep.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-apache.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-aws-tools.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-clang.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-cmake.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-codeql-bundle.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-awf.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-container-tools.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-dotnetcore-sdk.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-microsoft-edge.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-gcc-compilers.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-firefox.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-gfortran.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-git.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-git-lfs.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-github-cli.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-google-chrome.sh",
		                  "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-google-cloud-cli.sh",
		                  "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-haskell.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-java-tools.sh",

                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-kubernetes-tools.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-kotlin.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-mysql.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-nginx.sh",
		                  "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-nvm.sh",

                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-nodejs.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-copilot-cli.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-bazel.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-php.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-postgresql.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-ruby.sh",

                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-rust.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-selenium.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-packer.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-vcpkg.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-dpkg.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-yq.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-android-sdk.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-pypy.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-python.sh",
                      "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-zstd.sh",
		                  "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-ninja.sh",
                      "${path.root}/scripts/install-opentofu.sh"
                      ]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}", "DOCKERHUB_LOGIN=${var.dockerhub_login}", "DOCKERHUB_PASSWORD=${var.dockerhub_password}", "DOCKERHUB_PULL_IMAGES=NO"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-docker.sh"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} pwsh -f {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/Install-Toolset.ps1", "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/Configure-Toolset.ps1"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-pipx-packages.sh"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}", "DEBIAN_FRONTEND=noninteractive", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    execute_command  = "/bin/sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/install-homebrew.sh"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPTS=${var.helper_script_folder}"]
    execute_command   = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts           = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-snap.sh"]
  }
  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    script          = "${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/list-dpkg.sh"
  }

  provisioner "shell" {
    execute_command   = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    expect_disconnect = true
    inline            = ["echo 'Reboot VM'", "sudo reboot"]
  }

  provisioner "shell" {
    execute_command     = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    pause_before        = "5m0s"
    scripts             = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/cleanup.sh"]
    start_retry_timeout = "10m"
  }

  provisioner "shell" {
    environment_vars = ["IMAGE_VERSION=${var.image_version}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}"]
    inline           = ["pwsh -File ${var.image_folder}/SoftwareReport/Generate-SoftwareReport.ps1 -OutputDirectory ${var.image_folder}", "pwsh -File ${var.image_folder}/tests/RunAll-Tests.ps1 -OutputDirectory ${var.image_folder}"]
  }

  provisioner "shell" {
    environment_vars = ["HELPER_SCRIPT_FOLDER=${var.helper_script_folder}", "INSTALLER_SCRIPT_FOLDER=${var.installer_script_folder}", "IMAGE_FOLDER=${var.image_folder}"]
    execute_command  = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts          = ["${path.root}/lib/virtual-environments/images/ubuntu/scripts/build/configure-system.sh"]
  }

  provisioner "shell" {
    environment_vars = ["MS_AGENT_URL=${var.ms_agent_url}", "MS_AGENT_FILENAME=${var.ms_agent_filename}", "MS_AGENT_PAT=${var.ms_agent_pat}", "MS_AGENT_ORG_URL=${var.ms_agent_org_url}", "MS_AGENT_POOL_NAME=${var.ms_agent_pool}"]
    scripts          = ["${path.root}/scripts/configure-buildagent.sh"]
  }

  provisioner "shell" {
    inline = ["sudo usermod -aG docker $USER", "sudo sed -i 's/#PasswordAuthentication yes/PasswordAuthentication no/g' /etc/ssh/sshd_config"]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline          = ["find /tmp -mindepth 1 -delete"]
  }

}
