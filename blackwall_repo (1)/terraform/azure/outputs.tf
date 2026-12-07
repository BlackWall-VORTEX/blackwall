output "node_ips" {
  value = [for p in azurerm_public_ip.pip : p.ip_address]
}

output "private_ips" {
  value = [for n in azurerm_network_interface.nic : n.ip_configuration[0].private_ip_address]
}

output "instance_ids" {
  value = [for vm in azurerm_linux_virtual_machine.node : vm.id]
}

output "provider" {
  value = "azure"
}

output "region" {
  value = var.region
}

output "ssh_user" {
  value = "ubuntu"
}
