output "nodes" {
  description = "Inventory inputs consumed by the shared cluster reconciler."
  value = {
    for name, node in var.nodes : name => {
      ansible_host      = node.ansible_host
      internal_ip       = node.internal_ip
      role              = node.role
      primary           = node.primary
      platform          = "proxmox"
      resource_id       = proxmox_virtual_environment_vm.node[name].vm_id
      ssh_allowed_cidrs = var.ssh_allowed_cidrs
    }
  }
}

output "deployment_id" {
  value = var.deployment_id
}
