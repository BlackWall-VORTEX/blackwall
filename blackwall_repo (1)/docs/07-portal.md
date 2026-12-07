# 07 - Portal e RouteLLM

## Portal
- Deployment: `blackwall-portal` (nginx)
- Exposição: `NodePort 30080`
- Proxy API: `/api/` → `blackwall-api:8000/`

## Caminho do frontend no pod
`/usr/share/nginx/html/script.js`

## Ajustes funcionais já aplicados (histórico)
- Correção das rotas de energia no frontend.
- Correção do body de resize (`PATCH /environments/{env_id}/limits`) para objeto JSON válido.

## Erro típico observado
Mensagem no modal:
`Input should be a valid dictionary or object to extract fields from`

Causa provável: body inválido enviado pelo frontend.

## RouteLLM
Existe script para integração (`scripts/k3s/10_portal_routellm.sh`) com aplicação de patch no portal.

## Aplicação de patch no pod (conceito)
1. Localizar pod do portal.
2. Substituir/editar `script.js`.
3. Validar chamadas de energia e resize.
4. Confirmar persistência da alteração no ciclo de deploy (ideal: imagem/versionamento).

## Nota desta réplica
A integração RouteLLM não foi executada nesta VM, apenas consolidada em documentação e scripts.