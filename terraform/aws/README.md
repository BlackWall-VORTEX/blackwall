# Terraform AWS (estado nesta réplica)

No momento da montagem deste repositório, o diretório de origem `/opt/blackwall/aws` **não estava disponível** nesta VM.

## O que fazer no ambiente real
1. No host runner (bw-auto), localizar `/opt/blackwall/aws`.
2. Copiar os arquivos de infraestrutura para este diretório (`terraform/aws/`) sem incluir:
   - `.terraform/`
   - `*.tfstate*`
   - `terraform.tfvars` com valores reais
   - credenciais/chaves

## Observação
O suporte operacional de overflow AWS segue documentado em `docs/05-overflow-aws.md` e nos scripts de `scripts/auto/`.