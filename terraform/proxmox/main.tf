resource "terraform_data" "identity" {
  input = {
    deployment_id = var.deployment_id
    platform      = "proxmox"
  }
}

resource "proxmox_download_file" "debian_cloud_image" {
  depends_on = [terraform_data.identity]

  content_type       = "import"
  datastore_id       = var.image_datastore
  node_name          = var.proxmox_node_name
  url                = var.debian_image_url
  file_name          = var.debian_image_file_name
  checksum           = var.debian_image_sha512
  checksum_algorithm = "sha512"
  overwrite          = false
}

resource "proxmox_virtual_environment_vm" "node" {
  for_each = var.nodes

  node_name           = var.proxmox_node_name
  pool_id             = "github-runners"
  vm_id               = each.value.vm_id
  name                = each.key
  description         = "Ephemeral GitHub Actions runner node managed by OpenTofu"
  tags                = sort(["github-actions", "iac", "k3s"])
  started             = true
  on_boot             = true
  boot_order          = ["scsi0"]
  scsi_hardware       = "virtio-scsi-single"
  reboot_after_update = true
  stop_on_destroy     = true

  agent {
    enabled = true
    trim    = true
    wait_for_ip {
      disabled = true
    }
  }

  cpu {
    cores   = each.value.cores
    sockets = 1
    type    = "host"
    units   = each.value.cpu_units
  }

  memory {
    dedicated = each.value.memory_mb
    floating  = 0
  }

  disk {
    datastore_id = var.vm_datastore
    interface    = "scsi0"
    import_from  = proxmox_download_file.debian_cloud_image.id
    size         = each.value.disk_gb
    discard      = "on"
    iothread     = true
    ssd          = true
  }

  initialization {
    datastore_id = var.vm_datastore

    dns {
      domain  = var.dns_domain
      servers = var.dns_servers
    }

    ip_config {
      ipv4 {
        address = each.value.cloud_init_ip
        gateway = try(each.value.cloud_init_gw, null)
      }
      ipv6 {
        address = "auto"
      }
    }

    user_account {
      username = "root"
      keys     = [for key in var.ssh_public_keys : trimspace(key)]
    }
  }

  network_device {
    bridge      = var.bridge
    firewall    = true
    mac_address = try(each.value.mac_address, null)
    model       = "virtio"
  }

  operating_system {
    type = "l26"
  }

  serial_device {}

  startup {
    order    = "3"
    up_delay = "30"
  }

  vga {
    type = "serial0"
  }
}
