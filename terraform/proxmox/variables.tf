variable "proxmox_endpoint" {
  description = "Proxmox API endpoint."
  type        = string
}

variable "proxmox_api_token" {
  description = "Dedicated Proxmox API token supplied through TF_VAR_proxmox_api_token."
  type        = string
  sensitive   = true
}

variable "proxmox_insecure" {
  description = "Allow the Proxmox host's self-signed TLS certificate."
  type        = bool
  default     = false
}

variable "proxmox_node_name" {
  description = "Proxmox cluster node on which to create the VMs."
  type        = string
}

variable "image_datastore" {
  type    = string
  default = "local"
}

variable "vm_datastore" {
  type = string
}

variable "bridge" {
  type    = string
  default = "vmbr0"
}

variable "dns_servers" {
  type = list(string)
}

variable "dns_domain" {
  type    = string
  default = ""
}

variable "debian_image_url" {
  type = string
}

variable "debian_image_sha512" {
  type = string
}

variable "debian_image_file_name" {
  type = string
}

variable "ssh_public_keys" {
  type = list(string)

  validation {
    condition     = length(var.ssh_public_keys) > 0
    error_message = "At least one operator SSH public key is required."
  }
}

variable "deployment_id" {
  type = string
}

variable "ssh_allowed_cidrs" {
  description = "IPv4 CIDRs allowed to SSH to the runner nodes."
  type        = list(string)

  validation {
    condition     = length(var.ssh_allowed_cidrs) > 0 && alltrue([for cidr in var.ssh_allowed_cidrs : can(cidrnetmask(cidr))])
    error_message = "At least one IPv4 operator CIDR is required."
  }
}

variable "nodes" {
  description = "Desired runner nodes. Removing a node removes its state-managed VM."
  type = map(object({
    vm_id         = number
    role          = string
    primary       = optional(bool, false)
    ansible_host  = string
    internal_ip   = string
    cloud_init_ip = string
    cloud_init_gw = optional(string)
    mac_address   = optional(string)
    cores         = number
    cpu_units     = number
    memory_mb     = number
    disk_gb       = number
    adopted       = optional(bool, false)
  }))

  validation {
    condition     = alltrue([for node in values(var.nodes) : contains(["server", "agent"], node.role)])
    error_message = "Every node role must be server or agent."
  }

  validation {
    condition     = length(distinct([for node in values(var.nodes) : node.vm_id])) == length(var.nodes)
    error_message = "Every node vm_id must be unique."
  }

  validation {
    condition = alltrue([
      for node in values(var.nodes) : node.cpu_units >= 1 && node.cpu_units <= 10000 && floor(node.cpu_units) == node.cpu_units
    ])
    error_message = "Every node cpu_units value must be an integer from 1 through 10000."
  }

  validation {
    condition = alltrue([
      for node in values(var.nodes) : node.adopted || (
        can(cidrnetmask(node.cloud_init_ip)) && try(split("/", node.cloud_init_ip)[0] == node.internal_ip, false)
      )
    ])
    error_message = "Every new node cloud_init_ip must be a static CIDR matching internal_ip."
  }

  validation {
    condition = (
      length(distinct([for node in values(var.nodes) : node.ansible_host])) == length(var.nodes) &&
      length(distinct([for node in values(var.nodes) : node.internal_ip])) == length(var.nodes)
    )
    error_message = "Every node ansible_host and internal_ip must be unique."
  }

  validation {
    condition     = contains([1, 3], length([for node in values(var.nodes) : node if node.role == "server"]))
    error_message = "The cluster must have 1 or 3 servers."
  }

  validation {
    condition = length([for node in values(var.nodes) : node if node.primary]) == 1 && alltrue([
      for node in values(var.nodes) : !node.primary || node.role == "server"
    ])
    error_message = "Exactly one server must be primary."
  }
}
