cluster_name        = "github-runners"
control_plane_count = 1
worker_count        = 0
location            = "nbg1"
server_type         = "cpx42"
image               = "debian-13"
network_cidr        = "10.50.0.0/16"
subnet_cidr         = "10.50.1.0/24"
network_zone        = "eu-central"

# Replace with the operator's current public /32 before applying.
ssh_allowed_cidrs = ["203.0.113.1/32"]
