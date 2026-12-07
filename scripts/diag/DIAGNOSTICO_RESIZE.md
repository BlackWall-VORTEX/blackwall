# DIAGNOSTICO_RESIZE — Erro "Not Found" no resize do portal BlackWall

Documento objetivo para interpretar a saída do `diagnostico_resize.sh` e aplicar a correção com segurança.

> Escopo: **resize no portal** e divergência de rota API/Frontend.
> Regras: comandos marcados **🔍 somente leitura** e **⚠️ escrita**; sempre com backup e rollback.

---

## 1) Como interpretar os códigos HTTP da sonda sem credencial

A seção **C** do script testa candidatas de rota sem token:

- `PATCH /environments/<id>/limits`
- `POST /environments/<id>/resize`
- `POST /environments/<id>/resize-limits`
- `PUT /environments/<id>/limits`

Usa `id` fictício (`bw-000000`) só para detectar **existência da rota**.

### Significado dos retornos

- **401/403** → a rota **existe**, mas faltou autenticação/permissão.
- **404** → a rota **não existe** na API atual.
- **405** → o caminho existe, mas o **método HTTP está errado** para esse caminho.
- **400** → rota existe e validou payload/entrada, porém a requisição enviada não atende o contrato esperado.
- **500/501** → rota existe, mas houve erro interno ou limitação de provider/lógica.

---

## 2) Árvore de decisão rápida por veredito

O script finaliza com:

```text
VEREDITO: <...>
PROXIMO_PASSO: <...>
```

Use esta árvore:

1. **VEREDITO = URL_DO_PORTAL_DIVERGENTE** → ir para **Seção 3.1**.
2. **VEREDITO = ROTA_AUSENTE_NA_API** → ir para **Seção 3.2**.
3. **VEREDITO = API_DESATUALIZADA** → ir para **Seção 3.2** (com foco em imagem/tag).
4. **VEREDITO = AUTENTICACAO** → ir para **Seção 3.4**.
5. **VEREDITO = INCONCLUSIVO** → ir para **Seção 4**.

---

## 3) Correção por cenário

### 3.1 Cenário obrigatório (i): API só expõe `PATCH /environments/{id}/limits` e portal chama `/resize`

Sintoma típico:

- Seção B mostra `PATCH /environments/{id}/limits`.
- Seção D mostra `fetch(.../resize...)` no `script.js`.
- Seção C dá `404` em `/resize` e `401/403/405` em `/limits`.

#### Passo a passo de correção no portal

##### 3.1.1 Localizar arquivo e linha no portal (bw-k3s)

- 🔍
```bash
sudo kubectl -n blackwall exec deploy/blackwall-portal -- sh -c 'grep -RInE "resize|limits|environments/|fetch\(|PATCH|POST" /usr/share/nginx/html --include="*.js" --include="*.html"'
```

##### 3.1.2 Fazer backup do `script.js` antes de editar

- ⚠️
```bash
sudo kubectl -n blackwall exec deploy/blackwall-portal -- sh -c '
set -e
f="/usr/share/nginx/html/script.js"
cp -a "$f" "${f}.bak-$(date +%Y%m%d-%H%M%S)"
ls -l "${f}.bak-"* | tail -n 1
'
```

##### 3.1.3 Editar URL/método para o contrato real da API

Exemplo esperado quando API é v0.8 confirmada:

- endpoint: `/environments/${id}/limits`
- método: `PATCH`

- ⚠️ (edição pontual no host onde o asset fonte é mantido; depois sincronizar para o PVC/pod)
```bash
# Exemplo de intenção (ajuste no arquivo fonte real do portal):
# trocar POST .../resize por PATCH .../limits
```

> **Importante:** não inventar patch às cegas. Use as linhas exatas da seção D para trocar somente o trecho comprovado.

##### 3.1.4 Publicar/sincronizar para a bw-k3s

- ⚠️
```bash
# Rode o script de sincronização já adotado no seu fluxo interno de portal
# (o mesmo usado para publicar assets em /usr/share/nginx/html no blackwall-portal).
```

##### 3.1.5 Verificar publicação

- 🔍
```bash
sudo kubectl -n blackwall exec deploy/blackwall-portal -- sh -c 'grep -nE "resize|limits|PATCH|POST" /usr/share/nginx/html/script.js | sed -n "1,120p"'
```

- 🔍
```bash
# no navegador com sessão válida:
# salvar limites e verificar que não retorna mais {"detail":"Not Found"}
```

##### Rollback do portal

- ⚠️
```bash
sudo kubectl -n blackwall exec deploy/blackwall-portal -- sh -c '
set -e
f="/usr/share/nginx/html/script.js"
last_bak=$(ls -1t ${f}.bak-* | head -n1)
cp -a "$last_bak" "$f"
'
```

---

### 3.2 Cenário obrigatório (ii): API sem rota de resize/limits (imagem antiga ou incompatível)

Sintoma típico:

- Seção B não mostra rota de resize/limits esperada.
- Seção C retorna `404` para praticamente todas as candidatas.
- Seção A mostra imagem antiga/incompatível.

#### 3.2.1 Confirmar imagem atual no deployment

- 🔍
```bash
sudo kubectl -n blackwall get deploy blackwall-api -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

#### 3.2.2 Confirmar que o código-fonte em `/opt/blackwall/api-v08/app/` tem a rota esperada

- 🔍
```bash
grep -RInE "@app\.(patch|post|put).*environments/.*/(limits|resize)|def .*limits|def .*resize" /opt/blackwall/api-v08/app/main.py
```

#### 3.2.3 Backup antes de build/publicação

- ⚠️
```bash
sudo cp -a /opt/blackwall/api-v08 /opt/blackwall/api-v08.bak-$(date +%Y%m%d-%H%M%S)
sha256sum /opt/blackwall/api-v08/app/*.py
```

#### 3.2.4 Publicar imagem nova (somente após confirmação do código)

- ⚠️
```bash
# Construir nova imagem a partir de /opt/blackwall/api-v08/app/
# com tag nova (ex.: blackwall-api:0.8-YYYYmmdd-HHMMSS)
# e atualizar deployment blackwall-api
```

#### 3.2.5 Verificar rota publicada após rollout

- 🔍
```bash
sudo kubectl -n blackwall rollout status deploy/blackwall-api
sudo kubectl -n blackwall exec deploy/blackwall-api -- python3 - <<'PY'
import json, urllib.request
j=json.loads(urllib.request.urlopen('http://127.0.0.1:8000/openapi.json',timeout=8).read().decode())
for p,m in sorted((p,m) for p,m in j.get('paths',{}).items() if 'environments' in p and ('limits' in p or 'resize' in p)):
    print(','.join(x.upper() for x in m.keys()), p)
PY
```

#### Rollback explícito de imagem

- ⚠️
```bash
# voltar para tag conhecida de rollback
sudo kubectl -n blackwall set image deploy/blackwall-api api=blackwall-api:0.8-20261119-112643
sudo kubectl -n blackwall rollout status deploy/blackwall-api
```

---

### 3.3 Cenário obrigatório (iii): rota existe, mas 404 por ambiente não encontrado

Sintoma típico:

- Seção B confirma a rota correta.
- Com token e `env_id` real, retorno é 404 com mensagem de ambiente inexistente (não o `Not Found` genérico de rota).

#### Como validar o `env_id` corretamente

- 🔍
```bash
# com sessão/token válido, listar ambientes e copiar id real
curl -sS http://127.0.0.1:8000/environments \
  -H "Authorization: Bearer <TOKEN>" | python3 -m json.tool
```

#### O que fazer

1. Confirmar o `id` enviado pelo portal no request (DevTools > Network).
2. Conferir se o ambiente existe no `/environments`.
3. Se não existir: ajustar UI para usar o `id` real selecionado na linha/tabela.
4. Se existir e mesmo assim 404: revisar filtro de escopo/permissão do usuário na API.

---

### 3.4 Cenário obrigatório (iv): rota existe e erro real é 400/501/500

Isso já não é “rota ausente”; é regra de negócio/execução.

- **400** → não cabe no Proxmox (capacidade insuficiente, teto de vCPU/memória, ou aumento inválido).  
  Ação: conferir `capacity`, tetos `BW_PROXMOX_MAX_VCPU/BW_PROXMOX_MAX_MEM_GB` e reserva de memória.
- **501** → provider do ambiente não é Proxmox para esse fluxo de resize.  
  Ação: confirmar `provider` do ambiente e usar fluxo adequado.
- **500** → falha interna (runner, DB, exceção).  
  Ação: correlacionar com logs da API e do runner, corrigir causa raiz.

#### Teste autenticado da rota real

- 🔍
```bash
curl -i -X PATCH "http://127.0.0.1:8000/environments/<ID_REAL>/limits" \
  -H "Authorization: Bearer <TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"vcpu":3,"memory_gb":6,"disk_gb":40}'
```

---

## 4) Se der INCONCLUSIVO

Rodar checklist mínimo:

1. Confirmar pod/API e pod/portal corretos em execução (Seção A).
2. Recoletar OpenAPI (Seção B) e grep de assets (Seção D).
3. Verificar rewrite `/api/` no nginx (Seção E).
4. Repetir o teste no portal com DevTools aberto e correlacionar com logs (Seção F).

---

## 5) O que **NÃO** fazer (obrigatório)

- **Não rodar** `api-v09-capacity.sh` neste diagnóstico.
- **Não aplicar** pacote “do Claude” sem revisão linha a linha contra o código real.
- **Não usar** `crictl rmi --prune`.
- Não fazer rollout sem backup e plano de rollback testável.
- Não alterar rede/pfSense/switch para resolver esse erro de rota HTTP.

---

## 6) Referência rápida de backups e rollback

### Backup de arquivos (API/portal)

- ⚠️
```bash
# API
sudo cp -a /opt/blackwall/api-v08 /opt/blackwall/api-v08.bak-$(date +%Y%m%d-%H%M%S)

# Portal (dentro do pod)
sudo kubectl -n blackwall exec deploy/blackwall-portal -- sh -c 'cp -a /usr/share/nginx/html/script.js /usr/share/nginx/html/script.js.bak-$(date +%Y%m%d-%H%M%S)'
```

### Rollback de deployment da API por imagem

- ⚠️
```bash
sudo kubectl -n blackwall set image deploy/blackwall-api api=blackwall-api:0.8-20261119-112643
sudo kubectl -n blackwall rollout status deploy/blackwall-api
```

---

## 7) Resultado esperado após correção

- O modal “Alterar hardware do ambiente” não retorna mais `{"detail":"Not Found"}` ao salvar.
- A chamada do frontend usa endpoint/método compatíveis com OpenAPI da API em execução.
- Em caso de erro de regra (400/501), a mensagem passa a refletir capacidade/provider, não rota inexistente.


---

## 8) Falha de desligar/excluir ambiente (aba de status do banco)

Esta seção complementa o diagnóstico de resize para cobrir a **segunda falha relatada**: ação de desligar/excluir não funciona no portal.

### 8.1 O que verificar primeiro (evidência mínima)

1. Rodar `diagnostico_resize.sh` atualizado e coletar:
   - seção **D** (linhas do `script.js`/assets com `destroy|delete|desligar|excluir|shutdown|stop`);
   - seção **C** (sondas sem credencial para rotas de destroy);
   - seção **B.1** (rotas da API contendo `destroy/delete`).
2. Comparar **URL + método** usados pelo portal com o que a API realmente expõe em `/openapi.json`.
3. Correlacionar com logs da API (seção **F**) para identificar `404`, `405` ou erro de negócio (`400/409/500`).

### 8.2 Árvore de decisão — desligar/excluir

#### Caso (i) Portal chama rota que não existe na API (`404`)

Sinal típico:
- Seção D mostra URL de destroy/delete no frontend.
- Seção C retorna `404` para a chamada equivalente.
- Seção B.1/OpenAPI não contém aquela rota/método.

Correção:
1. Fazer backup do `script.js` antes de qualquer edição.
2. Corrigir no frontend **apenas** URL/método comprovadamente divergentes.
3. Republicar via script de sincronização já usado no projeto para a `bw-k3s`.
4. Reexecutar `diagnostico_resize.sh` para confirmar que saiu de `404` para `401/403` ou `405` (rota existe).

#### Caso (ii) Rota existe, mas método HTTP está errado (`405`)

Sinal típico:
- Seção C retorna `405` para uma combinação URL+método.
- Seção B.1 mostra o mesmo caminho com método diferente.

Correção:
- Ajustar o método no frontend (`fetch`/client HTTP) para o método real da OpenAPI.
- Publicar e validar novamente no portal.

#### Caso (iii) Rota existe e retorna erro de negócio (`400`, `409`, `500`)

Interpretação no fluxo de destroy:
- **400**: requisição inválida para o estado atual (ex.: ambiente ainda em `provisioning`, parâmetros faltando, estado local inconsistente).
- **409**: conflito de estado/operação concorrente (ex.: destroy já em andamento, lock ativo, estado intermediário).
- **500**: falha interna de execução (ex.: erro no `bw-runner destroy`, exceção de integração, timeout interno sem tratamento adequado).

Ação:
1. Confirmar estado do ambiente em `/environments` antes do destroy.
2. Correlacionar logs da API + logs do runner (`bw-runner destroy`) pelo `env_id`.
3. Corrigir causa raiz (estado, concorrência, runner, timeout) antes de retestar.

#### Caso (iv) **Resize e destroy falham com 404**

Sinal típico:
- Seção C: candidatas de resize e destroy retornando `404` em bloco.
- Seção D: portal chama endpoints que não aparecem no OpenAPI real.

Tratamento:
- Classificar como **divergência sistêmica portal×API**.
- Veredito esperado do script: `VEREDITO: PORTAL_E_API_DIVERGENTES`.

Procedimento seguro (alinhar tudo de uma vez):
1. **Backup** dos assets do portal e da fonte da API.
2. Extrair/guardar `openapi.json` real da API em execução.
3. Fazer diff entre URLs/métodos do `script.js` e rotas reais do `openapi.json`.
4. Corrigir frontend (e API, se necessário) de forma consistente.
5. Republicar portal/API com versão rastreável.
6. Validar novamente resize e destroy no mesmo ciclo.

### 8.3 Referência documentada (v0.8) para comparação rápida

> Esta lista é **referência de projeto**; a fonte de verdade operacional é o `openapi.json` real da imagem em execução.

| Rota de referência (v0.8) | Uso esperado |
|---|---|
| `/provision` | Disparo de provisionamento |
| `/provision/{env_id}` | Consulta/status do provisionamento |
| `/environments` | Listagem de ambientes |
| `/environments/{id}` | Consulta/ação sobre ambiente específico |
| `/environments/{id}/limits` | Ajuste de limites (resize) |
| `/destroy` | Fluxo de destruição (conforme contrato implementado) |
| `/auth/me` | Validação de sessão/identidade |
| `/options` | Opções/configurações expostas ao frontend |

### 8.4 Comandos de apoio (somente leitura)

- 🔍 localizar chamadas de destroy/delete no frontend publicado:
```bash
sudo kubectl -n blackwall exec deploy/blackwall-portal -- sh -c 'grep -RInE "destroy|delete|desligar|excluir|shutdown|stop|environments/" /usr/share/nginx/html --include="*.js" --include="*.html"'
```

- 🔍 listar rotas reais com destroy/delete na API:
```bash
sudo kubectl -n blackwall exec deploy/blackwall-api -- python3 - <<'PY'
import json, urllib.request
j=json.loads(urllib.request.urlopen('http://127.0.0.1:8000/openapi.json',timeout=8).read().decode())
for p,m in sorted(j.get('paths',{}).items()):
    if 'destroy' in p.lower() or 'delete' in p.lower():
        print(','.join(x.upper() for x in m.keys()), p)
PY
```
