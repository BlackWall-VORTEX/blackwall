# 10 - Checklist de replicação (outro cliente)

## Objetivo
Executar uma réplica controlada do BlackWall do zero.

## Checklist por ordem
1. [ ] Ler `README.md` e `docs/01-arquitetura.md`.
2. [ ] Provisionar host k3s e host runner.
3. [ ] Confirmar conectividade runner → Proxmox.
4. [ ] Configurar namespace `blackwall` e deployments (`blackwall-api`, `blackwall-portal`).
5. [ ] Configurar chave SSH da API para runner (`/etc/bw-ssh/id_rsa`).
6. [ ] Copiar scripts de `scripts/k3s/` e executar sequência controlada (começando por inspeção).
7. [ ] Copiar scripts de `scripts/auto/` e aplicar patches do runner.
8. [ ] Validar `/health` e presença de rotas no OpenAPI.
9. [ ] Testar energia e resize pelo portal.
10. [ ] Validar permissões (dono/admin).
11. [ ] Validar overflow AWS em runtime com credenciais ativas.
12. [ ] Opcional: validar Azure/ESXi com `terraform plan/apply` no ambiente real.
13. [ ] Registrar versão de imagem e política de rollback.
14. [ ] Habilitar monitoramento/logs e plano de operação contínua.

## Evidências mínimas exigidas
- Saída de `/health`
- Recorte de `openapi.json` com rotas críticas
- Logs de rollout
- Resultado de operações de energia/resize no portal
- Resultado de teste de overflow

## O que este repositório já entrega
- Scripts reais consolidados
- Documentação técnica em português
- Esqueletos Terraform Azure/ESXi extraídos do patch oficial
- Referências originais do projeto

## O que depende de execução no cliente
Tudo que requer acesso aos hosts reais (k3s, bw-auto, Proxmox, AWS/Azure/ESXi).