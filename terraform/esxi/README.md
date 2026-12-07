# Terraform ESXi/vSphere (esqueleto BlackWall)

Este diretório contém um **esqueleto** para provisionamento de 3 VMs clonadas de template no vSphere/ESXi.

## Antes de usar
1. Copie `terraform.tfvars.example` para `terraform.tfvars`.
2. Preencha credenciais e nomes reais (`vsphere_*`, `template_name`, `network_name`, `datastore`).
3. Garanta acesso ao endpoint vSphere a partir do host bw-auto.

## Execução manual
```bash
terraform init
terraform validate
terraform apply -auto-approve
```

> Este material é base para integração futura e pode precisar de ajustes no clone/customize conforme o template Linux usado.
