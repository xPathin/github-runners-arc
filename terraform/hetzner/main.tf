locals {
  servers = {
    for index in range(var.control_plane_count) :
    "${var.cluster_name}-${index + 1}" => {
      role        = "server"
      primary     = index == 0
      internal_ip = cidrhost(var.subnet_cidr, 10 + index)
    }
  }
  agents = {
    for index in range(var.worker_count) :
    "${var.cluster_name}-worker-${index + 1}" => {
      role        = "agent"
      primary     = false
      internal_ip = cidrhost(var.subnet_cidr, 50 + index)
    }
  }
  nodes = merge(local.servers, local.agents)
}

resource "terraform_data" "identity" {
  input = {
    deployment_id = var.deployment_id
    platform      = "hetzner"
  }
}

resource "hcloud_network" "cluster" {
  depends_on = [terraform_data.identity]

  name     = var.cluster_name
  ip_range = var.network_cidr
}

resource "hcloud_network_subnet" "cluster" {
  network_id   = hcloud_network.cluster.id
  type         = "cloud"
  network_zone = var.network_zone
  ip_range     = var.subnet_cidr
}

resource "hcloud_ssh_key" "operator" {
  depends_on = [terraform_data.identity]

  for_each = {
    for key in var.ssh_public_keys : substr(sha256(trimspace(key)), 0, 12) => trimspace(key)
  }

  name       = "${var.cluster_name}-operator-${each.key}"
  public_key = each.value
}

resource "hcloud_firewall" "cluster" {
  depends_on = [terraform_data.identity]

  name = var.cluster_name
  labels = {
    managed-by = "opentofu"
    service    = "github-runners"
  }

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "22"
    source_ips = ["0.0.0.0/0", "::/0"]
  }

  rule {
    direction  = "in"
    protocol   = "icmp"
    source_ips = ["0.0.0.0/0", "::/0"]
  }

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "2379-2380"
    source_ips = [var.network_cidr]
  }

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "6443"
    source_ips = [var.network_cidr]
  }

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "10250"
    source_ips = [var.network_cidr]
  }

  rule {
    direction  = "in"
    protocol   = "udp"
    port       = "8472"
    source_ips = [var.network_cidr]
  }
}

resource "hcloud_server" "node" {
  for_each = local.nodes

  name                     = each.key
  image                    = var.image
  server_type              = var.server_type
  location                 = var.location
  ssh_keys                 = [for key in hcloud_ssh_key.operator : key.id]
  firewall_ids             = [hcloud_firewall.cluster.id]
  shutdown_before_deletion = true

  labels = {
    managed-by = "opentofu"
    service    = "github-runners"
    role       = each.value.role
  }

  public_net {
    ipv4_enabled = true
    ipv6_enabled = true
  }

  network {
    subnet_id = hcloud_network_subnet.cluster.id
    ip        = each.value.internal_ip
    alias_ips = []
  }

  user_data = yamlencode({
    users = [{
      name                = "root"
      ssh_authorized_keys = [for key in var.ssh_public_keys : trimspace(key)]
    }]
    disable_root = false
    ssh_pwauth   = false
  })

  lifecycle {
    ignore_changes = [ssh_keys, user_data]
  }
}
