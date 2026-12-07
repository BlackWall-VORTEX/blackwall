# 09 - Histórico de versões (0.7 → 0.9)

## Linha do tempo resumida
- **v0.7**: base inicial de portal/API com fluxo principal.
- **v0.8**: consolidação do fluxo k3s + runner e endpoints operacionais.
- **v0.9**: inclusão/estabilização de energia e resize via API + portal.

## Patches relevantes no ciclo atual
- `02_patch_api_v09.sh`: adiciona/ajusta rotas de energia e limites.
- `03_build_rollout_v09.sh`: build e rollout controlados com rollback.
- `04_hotfix_status.sh`: correções de transição de status e robustez de erro.
- `07_fix_energia_resize.sh`: correções de energia no fluxo API/portal.
- `08_fix_resize_body.sh`: correção de body de resize (JSON válido).
- `09_patch_multicloud.sh` e `10_patch_runner_multicloud.sh`: preparação para Azure/ESXi.

## Estado funcional reportado pelo usuário
- Energia (desligar/ligar/reiniciar): funcionando.
- Resize de hardware: funcionando, com divisão por 3 nós.
- Permissões: dono OU admin para energia/hardware; admin-only para controles críticos.

## Imagem de produção informada
- Atual: `blackwall-api:0.9-20261204-121419`
- Rollbacks anteriores conhecidos:
  - `0.9-20261204-120342`
  - `0.9-20261204-113444`
  - `0.9-20261203-132139`
  - `0.8-20261127-135122`
