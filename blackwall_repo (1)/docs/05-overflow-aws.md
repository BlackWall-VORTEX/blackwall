# 05 - Overflow AWS

## Objetivo
Acionar AWS quando a capacidade local no Proxmox atingir limite configurado.

## Credenciais
- Credenciais AWS Academy ficam em `~/.aws/credentials` no host bw-auto.
- Expiram em aproximadamente 4 horas.
- Renovação é manual.
- Não existe `creds.sh`.

## Arquivos de referência
- `referencia/aws_overflow.py`
- `scripts/auto/09_test_overflow_aws.sh`
- `scripts/diag/TESTE_OVERFLOW_AWS.md`

## Fluxo operacional esperado
1. Verificar sessão AWS válida.
2. Verificar capacidade local.
3. Forçar cenário de overflow (quando aplicável).
4. Validar ambiente criado e registro no catálogo.

## Observações de segurança
- Nunca commitar chaves, tokens, `credentials` ou `terraform.tfvars` com valores reais.
- Usar placeholders em exemplos.

## Situação nesta réplica
A execução fim a fim do overflow AWS **não foi realizada nesta VM**, por ausência de rota para os hosts do laboratório.