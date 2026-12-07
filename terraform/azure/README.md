# Terraform Azure (esqueleto BlackWall)

Este diretório contém um **esqueleto** para provisionar 3 nós Linux na Azure.

## Antes de usar
1. Copie `terraform.tfvars.example` para `terraform.tfvars`.
2. Preencha os valores reais, principalmente `admin_ssh_public_key`.
3. Faça login na Azure CLI (`az login`) no host bw-auto.

## Execução manual
```bash
terraform init
terraform validate
terraform apply -auto-approve
```

> Este material foi preparado para integração futura. Ajuste tamanho de VM, rede e políticas conforme o ambiente real.
