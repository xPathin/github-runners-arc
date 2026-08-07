variable "cluster_name" {
  type    = string
  default = "github-runners"
}

variable "control_plane_count" {
  type    = number
  default = 1

  validation {
    condition     = contains([1, 3], var.control_plane_count)
    error_message = "control_plane_count must be 1 or 3."
  }
}

variable "worker_count" {
  type    = number
  default = 0

  validation {
    condition     = var.worker_count >= 0 && floor(var.worker_count) == var.worker_count
    error_message = "worker_count must be a non-negative integer."
  }
}

variable "location" {
  type    = string
  default = "nbg1"
}

variable "server_type" {
  type    = string
  default = "cpx42"
}

variable "image" {
  type    = string
  default = "debian-13"
}

variable "network_cidr" {
  type    = string
  default = "10.50.0.0/16"
}

variable "subnet_cidr" {
  type    = string
  default = "10.50.1.0/24"
}

variable "network_zone" {
  type    = string
  default = "eu-central"
}

variable "ssh_allowed_cidrs" {
  description = "Public IPv4 CIDRs allowed to SSH to the nodes."
  type        = list(string)

  validation {
    condition     = length(var.ssh_allowed_cidrs) > 0 && alltrue([for cidr in var.ssh_allowed_cidrs : can(cidrnetmask(cidr))])
    error_message = "At least one IPv4 operator CIDR is required."
  }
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
