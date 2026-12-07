# 08 - Operação / Runbook

## Deploy API (resumo)
1. Aplicar patch necessário (`scripts/k3s/*`).
2. Build/rollout com `scripts/k3s/03_build_rollout_v09.sh`.
3. Validar `/health` e rotas no `openapi.json`.

## Rollback API
- Usar parâmetros de rollback dos scripts quando disponíveis.
- Referenciar imagem anterior registrada em `_meta/previous_image.txt` no fluxo de build.

## Backups
- Backups operacionais da API ficam em `/home/ubuntu/blackwall_api_backups/`.
- **Não** versionar backup no git.

## Diagnóstico rápido
- API: logs do deployment `blackwall-api`.
- Portal: logs do deployment `blackwall-portal` e inspeção de `script.js` no pod.
- Runner: stdout/stderr do `bw-runner` no host bw-auto.

## Comandos úteis (executar no ambiente real)
```bash
kubectl -n blackwall get pods
kubectl -n blackwall rollout status deploy/blackwall-api
kubectl -n blackwall logs deploy/blackwall-api --tail=200
kubectl -n blackwall logs deploy/blackwall-portal --tail=200
```

## Limitação desta VM
Sem SSH/rota para hosts do laboratório. Este runbook indica sequência e critérios, mas execução real é do operador no ambiente alvo.