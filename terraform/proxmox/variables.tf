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

variable "ssh_public_key" {
  type = string
}

variable "ssh_allowed_cidrs" {
  description = "IPv4 CIDRs allowed to SSH to the runner nodes."
  type        = list(string)

  validation {
    condition     = length(var.ssh_allowed_cidrs) > 0
    error_message = "At least one operator CIDR is required."
  }
}

variable "nodes" {
  description = "Desired runner nodes. Removing a node removes its state-managed VM."
  type = map(object({
    vm_id         = number
    role          = string
    ansible_host  = string
    internal_ip   = string
    cloud_init_ip = string
    cloud_init_gw = optional(string)
    mac_address   = optional(string)
    cores         = number
    memory_mb     = number
    disk_gb       = number
    adopted       = optional(bool, false)
  }))

  validation {
    condition     = alltrue([for node in values(var.nodes) : contains(["server", "agent"], node.role)])
    error_message = "Every node role must be server or agent."
  }
}
