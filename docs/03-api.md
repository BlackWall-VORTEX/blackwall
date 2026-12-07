# 03 - API

## Escopo
Documenta endpoints, contratos e regras de permissão da API BlackWall v0.9.

## Rotas críticas
- `PATCH /environments/{env_id}/limits`
- `POST /environments/{env_id}/shutdown`
- `POST /environments/{env_id}/start`
- `POST /environments/{env_id}/restart`

## Contrato de resize (`/limits`)
Payload esperado (JSON):
```json
{
  "vcpu": 3,
  "memory_gb": 6,
  "storage_gb": 99
}
```

## Matriz de permissões (confirmada)
| Ação | Dono do ambiente | Admin |
|---|---:|---:|
| Energia (shutdown/start/restart) | ✅ | ✅ |
| Alterar hardware (`/limits`) | ✅ | ✅ |
| Bloquear/desbloquear acesso | ❌ | ✅ |
| Gerenciar usuários | ❌ | ✅ |
| Alterar `environment_limit` | ❌ | ✅ |

## Status canônico (exemplos)
- Transitórios: `starting`, `stopping`, `restarting`, `provisioning`, `destroying`
- Estáveis: `ready`, `stopped`

## Códigos de erro comuns
- `400`: payload inválido (ex.: body fora do formato).
- `401/403`: autenticação/permissão.
- `404`: ambiente/rota não encontrado.
- `409`: estado transitório bloqueando operação.
- `500`: falha interna (runner, integração ou exceção não tratada).

## Observação de campo
A mensagem `Input should be a valid dictionary or object to extract fields from` indica body inválido na rota, típica de mismatch frontend→backend.

## Validação recomendada
1. Testar login.
2. Validar cada rota com usuário dono e usuário admin.
3. Registrar `status` e `detail` do retorno.
4. Conferir `openapi.json` após cada rollout.