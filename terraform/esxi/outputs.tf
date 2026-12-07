output "node_ips" {
  value = [for vm in vsphere_virtual_machine.node : try(vm.default_ip_address, "")]
}

output "private_ips" {
  value = [for vm in vsphere_virtual_machine.node : try(vm.guest_ip_addresses, [])]
}

output "instance_ids" {
  value = [for vm in vsphere_virtual_machine.node : vm.uuid]
}

output "provider" {
  value = "esxi"
}

output "region" {
  value = var.region
}

output "ssh_user" {
  value = "ubuntu"
}
