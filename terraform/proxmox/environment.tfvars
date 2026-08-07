proxmox_endpoint  = "https://10.115.1.1:8006/"
proxmox_insecure  = true
proxmox_node_name = "proxmox"
image_datastore   = "local"
vm_datastore      = "local-zfs"
bridge            = "vmbr0"
dns_servers       = ["10.115.0.1"]
dns_domain        = "lan"

debian_image_url       = "https://cloud.debian.org/images/cloud/trixie/20260803-2559/debian-13-genericcloud-amd64-20260803-2559.qcow2"
debian_image_sha512    = "769562604ecaac26b661167891ef922f71f4d87d50a11423fc04e51444fda0d882c87996dd1181170d233627f4728e6722db2695c0ef753dad762c4ac4ed32e1"
debian_image_file_name = "debian-13-genericcloud-amd64-20260803-2559.qcow2"

nodes = {
  github-runners = {
    vm_id         = 102
    role          = "server"
    primary       = true
    ansible_host  = "10.115.2.3"
    internal_ip   = "10.115.2.3"
    cloud_init_ip = "10.115.2.3/16"
    cloud_init_gw = "10.115.0.1"
    mac_address   = "BC:24:11:46:CD:1F"
    cores         = 16
    cpu_units     = 1000
    memory_mb     = 24576
    disk_gb       = 200
    adopted       = true
  }
}
