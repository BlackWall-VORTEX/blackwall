# 04 - Runner (bw-auto)

## Papel
O `bw-runner` é a camada de execução remota acionada pela API. Ele centraliza comandos de provisionamento, energia, capacidade e integrações cloud.

## Caminhos esperados
- Runner principal: `/opt/blackwall/scripts/bw-runner`
- Overflow AWS: `/opt/blackwall/scripts/aws_overflow.py`
- Multicloud: `/opt/blackwall/scripts/cloud_overflow.py`

## Capacidades
- Provisionamento no Proxmox
- Ações de energia (`shutdown/start/restart`)
- Ajuste de capacidade/resize
- Overflow AWS
- Preparação multicloud (Azure/ESXi)

## Estado atual confirmado
- Energia e resize já funcionais em produção, após patches aplicados.
- Overflow AWS: script de teste pronto, execução ainda pendente em runtime nesta esteira.
- Azure/ESXi: estrutura e comandos preparados, sem validação real de provisionamento aqui.

## Fluxo simplificado
```mermaid
flowchart TD
  API[blackwall-api] -->|SSH| RUN[bw-runner]
  RUN --> PVE[Proxmox]
  RUN --> AWS[AWS Overflow]
  RUN --> AZ[Azure via Terraform]
  RUN --> ES[ESXi/vSphere via Terraform]
```

## Boas práticas operacionais
- Guardar backups antes de patch em runner.
- Rodar `bash -n` após alterações shell.
- Validar sessão cloud antes de `apply/destroy`.
- Isolar credenciais por host (não versionar).