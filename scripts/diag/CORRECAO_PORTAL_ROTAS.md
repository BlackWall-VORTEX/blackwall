# BlackWall — correção das rotas do portal (resize e desligar)

**Data:** 03/12/2026
**Base:** saída real do `diagnostico_resize.sh` executado na bw-k3s e o `grep` no `script.js` do pod `blackwall-portal`.
**Imagem da API no momento da coleta:** `docker.io/library/blackwall-api:0.8-20261127-135122`
**Imagem do portal:** `docker.io/library/blackwall-portal:0.1`

---

## 1. O que a evidência mostrou

O portal chama rotas que a API não expõe. Não é autenticação: os 404 chegaram ao log da API vindos do IP do próprio pod do portal (`10.42.0.122`), ou seja, com cookie de sessão válido.

| Ação no portal | Linha do `script.js` | O que o portal chama | O que a API expõe | Resultado |
|---|---:|---|---|---|
| Salvar limites | 2978 | `PATCH /environments/{id}/resize` | `PATCH /environments/{id}/limits` | **404 Not Found** |
| Desligar ambiente | 2895 | `POST /environments/{id}/shutdown` | não existe | **404 Not Found** |
| Reiniciar ambiente | 3054 | `POST /environments/{id}/restart` | não existe | **404 Not Found** |
| Excluir permanentemente | 3006 | `DELETE /environments/{id}` | `DELETE /environments/{id}` | correto |

Rotas realmente expostas pela API (lidas do `openapi.json` dentro do pod):

```
DELETE  /environments/{env_id}
GET     /environments
GET     /environments/{env_id}
GET     /environments/{env_id}/connection
GET     /environments/{env_id}/connection-string
GET     /environments/{env_id}/progress
GET     /provision/{env_id}
PATCH   /environments/{env_id}/limits
POST    /provision
```

Nenhuma rota com `destroy` no caminho, e nenhuma rota de `shutdown`, `start` ou `restart`.

O próprio código do portal já registra a divergência no comentário da linha 2459:

```js
// Endpoints esperados para energia: POST /environments/{id}/shutdown e /start; exclusão usa DELETE /environments/{id}.
```

Ou seja: o frontend foi escrito esperando endpoints de energia que a API v0.8 nunca teve.

---

## 2. Correção do resize (resolvida pelo script)

É uma troca de uma única string: `/resize` → `/limits`, mantendo `PATCH` e o corpo JSON. O corpo já enviado (`vcpu`, `memory_gb`, `disk_gb`) é compatível com o que o `PATCH /limits` espera.

O script `patch_portal_rotas.sh` faz isso com backup e verificação:

```bash
# 🔍 conferir sem alterar
sudo bash patch_portal_rotas.sh --check

# ⚠️ aplicar
sudo bash patch_portal_rotas.sh

# ⚠️ reverter
sudo bash patch_portal_rotas.sh --rollback
```

O que ele garante:

- localiza o pod por label, sem assumir nome fixo;
- confere se `/usr/share/nginx/html` é volume montado (se não for, avisa que a edição se perde ao recriar o pod);
- cria backup dentro do pod (`script.js.bak-<timestamp>`) e cópia no host em `/home/ubuntu/blackwall_portal_backups/`;
- aplica o `sed` apenas no padrão `/resize` seguido de crase, preservando `resizeAboutCanvas`, `addEventListener("resize")` e `resizeApiLogoCanvas`;
- falha e orienta o rollback se sobrar alguma chamada `/resize` ou se nenhuma `/limits` aparecer;
- confere o que o nginx entrega.

Depois de aplicar, recarregue o portal com **Ctrl+Shift+R**. O nginx envia `Cache-Control: public` com `expires 1h` para arquivos `.js`, então um F5 simples pode continuar servindo o script antigo do cache do navegador.

---

## 3. Desligar e reiniciar: não é troca de URL

Aqui não existe correção de frontend possível. A API v0.8 não tem endpoint de energia. Três caminhos, em ordem de custo:

### Opção A — implementar `shutdown` / `start` na API (correto)

Exige alterar `main.py` (duas rotas novas), `runner.py` (duas ações novas) e o `bw-runner` na bw-auto (chamar a API do Proxmox para parar e iniciar as VMs do ambiente), depois construir e publicar uma imagem nova. É a única opção que faz o botão funcionar com o significado que ele tem na tela.

Cuidados obrigatórios: backup com checksum antes de tocar em `/opt/blackwall/api-v08/app/`, `python3 -m py_compile` antes do build, tag de imagem nova, registro da tag anterior para rollback, e nenhum `crictl rmi --prune`.

### Opção B — mapear "desligar" para `DELETE /environments/{id}` (não recomendado)

Funcionaria tecnicamente, mas destrói o ambiente e o replica set. O botão "DESLIGAR AMBIENTE" passaria a apagar dados. Não faço essa alteração sem sua decisão explícita.

### Opção C — esconder as ações sem suporte (paliativo)

Remove ou desabilita os botões DESLIGAR e REINICIAR até a API suportar, para o portal não oferecer uma ação que sempre falha. É rápido, mas não entrega a função.

---

## 4. Validação depois da correção do resize

1. Abrir o ambiente `bw-80efca` no portal e salvar limites com valores válidos.
2. Esperado: mensagem de sucesso, sem "Not Found".
3. Conferir no log da API que a chamada foi aceita:

```bash
kubectl -n blackwall logs deploy/blackwall-api --tail=50 | grep -E 'limits|resize'
```

4. Conferir o resultado no registro do ambiente:

```bash
kubectl -n blackwall exec deploy/blackwall-api -- python3 -c "import urllib.request,json;print(json.load(urllib.request.urlopen('http://127.0.0.1:8000/openapi.json'))['info']['title'])"
```

5. Se a resposta for **400**, o pedido não cabe no Proxmox (teto `BW_PROXMOX_MAX_VCPU` / `BW_PROXMOX_MAX_MEM_GB` ou RAM livre menos a reserva de 1024 MB). Se for **501**, o ambiente não é Proxmox. Nenhum dos dois é bug de rota.

---

## 5. Rollback

```bash
sudo bash patch_portal_rotas.sh --rollback
```

Restaura o backup mais recente `script.js.bak-*` de dentro do pod. A cópia no host, em `/home/ubuntu/blackwall_portal_backups/script.js.<timestamp>`, serve como referência externa caso o pod seja recriado.

---

## 6. O que não fazer

- Não rodar `api-v09-capacity.sh`: é incompatível com o código real e falha antes de escrever, mas não é seguro.
- Não aplicar o pacote do Claude sem revisão: ele propõe `POST /environments/{id}/resize`, que é justamente a rota que não existe.
- Não usar `crictl rmi --prune`: as imagens são locais e a API usa `imagePullPolicy: Never`.
- Não alterar rede, pfSense ou switch.
