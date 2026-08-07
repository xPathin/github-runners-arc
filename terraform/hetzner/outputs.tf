output "nodes" {
  description = "Inventory inputs consumed by the shared cluster reconciler."
  value = {
    for name, node in hcloud_server.node : name => {
      ansible_host      = node.ipv4_address
      internal_ip       = local.nodes[name].internal_ip
      role              = local.nodes[name].role
      primary           = local.nodes[name].primary
      platform          = "hetzner"
      resource_id       = node.id
      ssh_allowed_cidrs = var.ssh_allowed_cidrs
    }
  }
}

output "deployment_id" {
  value = var.deployment_id
}
