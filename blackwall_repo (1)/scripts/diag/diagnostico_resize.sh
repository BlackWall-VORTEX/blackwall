#!/usr/bin/env bash
# 🔍 diagnostico_resize.sh
# Coleta SOMENTE LEITURA para diagnosticar erro "Not Found" no resize do portal BlackWall.
# Seguro para produção: não escreve, não reinicia, não deleta, não faz rollout.

set -u
set -o pipefail

NAMESPACE="blackwall"
FAKE_ENV_ID="bw-000000"
API_DEPLOY="blackwall-api"
PORTAL_DEPLOY="blackwall-portal"

# Seções do documento de correção (DIAGNOSTICO_RESIZE.md)
PASSO_URL_DIVERGENTE="Seção 3.1 (Portal chama /resize, API expõe /limits)"
PASSO_ROTA_AUSENTE="Seção 3.2 (Rota ausente na API)"
PASSO_API_DESATUALIZADA="Seção 3.2 (Imagem antiga / API desatualizada)"
PASSO_AUTH="Seção 3.4 (Autenticação e sessão)"
PASSO_DIVERGENCIA_SISTEMICA="Seção 8 (Falha de desligar/excluir e divergência sistêmica portal×API)"
PASSO_INCONCLUSIVO="Seção 4 (Checklist de confirmação rápida)"

# Cores discretas
c_reset="\033[0m"
c_title="\033[1;36m"
c_warn="\033[1;33m"

# Flags para veredito
api_has_patch_limits=0
api_has_post_resize=0
api_has_post_resize_limits=0
api_has_put_limits=0
api_has_any_resize=0
api_has_any_limits=0
api_has_any_destroy_delete=0
portal_calls_resize=0
portal_calls_limits=0
portal_calls_resize_limits=0
portal_calls_destroy_delete=0
probe_auth_hits=0
probe_404_hits=0
probe_405_hits=0
probe_resize_auth_hits=0
probe_resize_405_hits=0
probe_resize_404_hits=0
probe_destroy_404_hits=0

api_image=""
portal_image=""
api_pod=""
portal_pod=""

has_cmd() { command -v "$1" >/dev/null 2>&1; }

print_section() {
  echo
  echo -e "${c_title}==== $1 ====${c_reset}"
}

warn() {
  echo -e "${c_warn}[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] AVISO:${c_reset} $*"
}

k() {
  # Usa kubectl direto; se falhar, tenta sudo kubectl.
  if has_cmd kubectl; then
    kubectl "$@" 2>/dev/null && return 0
  fi
  if has_cmd sudo && has_cmd kubectl; then
    sudo kubectl "$@" 2>/dev/null && return 0
  fi
  return 1
}

k_exec() {
  local pod="$1"
  shift
  if has_cmd kubectl; then
    kubectl -n "$NAMESPACE" exec "$pod" -- "$@" 2>/dev/null && return 0
  fi
  if has_cmd sudo && has_cmd kubectl; then
    sudo kubectl -n "$NAMESPACE" exec "$pod" -- "$@" 2>/dev/null && return 0
  fi
  return 1
}

k_logs() {
  local pod="$1"
  shift
  if has_cmd kubectl; then
    kubectl -n "$NAMESPACE" logs "$pod" "$@" 2>/dev/null && return 0
  fi
  if has_cmd sudo && has_cmd kubectl; then
    sudo kubectl -n "$NAMESPACE" logs "$pod" "$@" 2>/dev/null && return 0
  fi
  return 1
}

pick_running_pod() {
  local label_selector="$1"
  local pod_name=""
  pod_name="$(k -n "$NAMESPACE" get pods -l "$label_selector" -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' | head -n1 || true)"
  if [[ -n "$pod_name" ]]; then
    echo "$pod_name"
    return 0
  fi
  pod_name="$(k -n "$NAMESPACE" get pods -l "$label_selector" -o jsonpath='{.items[0].metadata.name}' || true)"
  echo "$pod_name"
}

if ! has_cmd kubectl; then
  warn "kubectl não encontrado no PATH. Instale/configure kubectl na bw-k3s antes de rodar este diagnóstico."
fi
if ! has_cmd python3; then
  warn "python3 não encontrado no host. O script continua, mas alguns parseamentos podem ficar limitados."
fi
if ! has_cmd jq; then
  warn "jq não encontrado no host. Não é obrigatório; o script usa fallback em Python/shell."
fi

print_section "A) Coleta inicial: data/hora, imagem em execução, réplicas e estado"
echo "Data/hora local: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "Data/hora UTC:   $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "Namespace:       ${NAMESPACE}"

echo
if k -n "$NAMESPACE" get deploy "$API_DEPLOY" >/dev/null 2>&1; then
  api_image="$(k -n "$NAMESPACE" get deploy "$API_DEPLOY" -o jsonpath='{.spec.template.spec.containers[0].image}' || true)"
  echo "Deployment API encontrado: ${API_DEPLOY}"
  echo "Imagem API: ${api_image:-<indisponível>}"
  echo "Réplicas API (spec/ready/available): $(k -n "$NAMESPACE" get deploy "$API_DEPLOY" -o jsonpath='{.spec.replicas}/{.status.readyReplicas}/{.status.availableReplicas}' || true)"
else
  warn "Deployment ${API_DEPLOY} não encontrado."
fi

if k -n "$NAMESPACE" get deploy "$PORTAL_DEPLOY" >/dev/null 2>&1; then
  portal_image="$(k -n "$NAMESPACE" get deploy "$PORTAL_DEPLOY" -o jsonpath='{.spec.template.spec.containers[0].image}' || true)"
  echo
  echo "Deployment Portal encontrado: ${PORTAL_DEPLOY}"
  echo "Imagem Portal: ${portal_image:-<indisponível>}"
  echo "Réplicas Portal (spec/ready/available): $(k -n "$NAMESPACE" get deploy "$PORTAL_DEPLOY" -o jsonpath='{.spec.replicas}/{.status.readyReplicas}/{.status.availableReplicas}' || true)"
else
  warn "Deployment ${PORTAL_DEPLOY} não encontrado."
fi

echo
echo "Pods (visão geral):"
k -n "$NAMESPACE" get pods -o wide || true

# Detecta pod real por label (sem assumir nome)
api_pod="$(pick_running_pod 'app=blackwall-api')"
if [[ -z "$api_pod" ]]; then
  api_pod="$(k -n "$NAMESPACE" get pods -o jsonpath='{range .items[?(@.metadata.labels.app=="api")]}{.metadata.name}{"\n"}{end}' | head -n1 || true)"
fi
if [[ -z "$api_pod" ]]; then
  api_pod="$(k -n "$NAMESPACE" get pods --no-headers 2>/dev/null | awk '/blackwall-api/{print $1; exit}' || true)"
fi

portal_pod="$(pick_running_pod 'app=blackwall-portal')"
if [[ -z "$portal_pod" ]]; then
  portal_pod="$(k -n "$NAMESPACE" get pods -o jsonpath='{range .items[?(@.metadata.labels.app=="portal")]}{.metadata.name}{"\n"}{end}' | head -n1 || true)"
fi
if [[ -z "$portal_pod" ]]; then
  portal_pod="$(k -n "$NAMESPACE" get pods --no-headers 2>/dev/null | awk '/blackwall-portal/{print $1; exit}' || true)"
fi

echo
echo "Pod API detectado por label/fallback: ${api_pod:-<não encontrado>}"
echo "Pod Portal detectado por label/fallback: ${portal_pod:-<não encontrado>}"

print_section "B) Rotas realmente expostas pela API (OpenAPI dentro do pod)"
if [[ -n "$api_pod" ]]; then
  k_exec "$api_pod" python3 -c '
import json, urllib.request, sys
url = "http://127.0.0.1:8000/openapi.json"
keys = ["environ", "resize", "limits", "capacity", "provision", "destroy", "delete", "shutdown", "stop"]
try:
    with urllib.request.urlopen(url, timeout=8) as r:
        data = json.loads(r.read().decode("utf-8", "replace"))
except Exception as e:
    print(f"ERRO: não foi possível ler {url}: {e}")
    sys.exit(0)
paths = data.get("paths", {}) or {}
hits = []
for p, methods in paths.items():
    pl = str(p).lower()
    if any(k in pl for k in keys):
        if isinstance(methods, dict):
            for m in methods.keys():
                hits.append((str(m).upper(), p))
if not hits:
    print("Nenhuma rota com os termos-alvo foi encontrada no openapi.json")
else:
    print("Método\tCaminho")
    for m,p in sorted(hits):
        print(f"{m}\t{p}")
' || warn "Falha ao consultar OpenAPI dentro do pod da API."

  openapi_lines="$(k_exec "$api_pod" python3 -c '
import json, urllib.request, sys
keys = ["environ", "resize", "limits", "capacity", "provision", "destroy", "delete", "shutdown", "stop"]
try:
    data = json.loads(urllib.request.urlopen("http://127.0.0.1:8000/openapi.json", timeout=8).read().decode("utf-8", "replace"))
except Exception:
    print("")
    raise SystemExit(0)
paths = data.get("paths", {}) or {}
out=[]
for p, methods in paths.items():
    pl = str(p).lower()
    if any(k in pl for k in keys):
        if isinstance(methods, dict):
            for m in methods.keys():
                out.append(f"{str(m).upper()} {p}")
print("\n".join(sorted(out)))
' || true)"

  if echo "$openapi_lines" | grep -qE '^PATCH /environments/\{id\}/limits$'; then api_has_patch_limits=1; fi
  if echo "$openapi_lines" | grep -qE '^POST /environments/\{id\}/resize$'; then api_has_post_resize=1; fi
  if echo "$openapi_lines" | grep -qE '^POST /environments/\{id\}/resize-limits$'; then api_has_post_resize_limits=1; fi
  if echo "$openapi_lines" | grep -qE '^PUT /environments/\{id\}/limits$'; then api_has_put_limits=1; fi
  if echo "$openapi_lines" | grep -qiE ' /environments/\{id\}/resize'; then api_has_any_resize=1; fi
  if echo "$openapi_lines" | grep -qiE ' /environments/\{id\}/limits'; then api_has_any_limits=1; fi
  if echo "$openapi_lines" | grep -qiE '(destroy|delete)'; then api_has_any_destroy_delete=1; fi
else
  warn "Pod da API não identificado; seção B parcial."
fi

print_section "B.1) Rotas da API contendo destroy/delete (comparação direta)"
if [[ -n "$api_pod" ]]; then
  k_exec "$api_pod" python3 -c '
import json, urllib.request, sys
url = "http://127.0.0.1:8000/openapi.json"
try:
    with urllib.request.urlopen(url, timeout=8) as r:
        data = json.loads(r.read().decode("utf-8", "replace"))
except Exception as e:
    print(f"ERRO: não foi possível ler {url}: {e}")
    raise SystemExit(0)
paths = data.get("paths", {}) or {}
hits = []
for p, methods in paths.items():
    pl = str(p).lower()
    if "destroy" in pl or "delete" in pl:
        if isinstance(methods, dict):
            for m in methods.keys():
                hits.append((str(m).upper(), p))
if not hits:
    print("Nenhuma rota com destroy/delete foi encontrada no openapi.json")
else:
    print("Método\tCaminho")
    for m,p in sorted(hits):
        print(f"{m}\t{p}")
' || warn "Falha ao listar rotas destroy/delete da API."
else
  warn "Pod da API não identificado; seção B.1 parcial."
fi

print_section "C) Sonda SEM credencial para rotas candidatas (resize + desligar)"
if [[ -n "$api_pod" ]]; then
  k_exec "$api_pod" python3 -c '
import urllib.request, urllib.error
base = "http://127.0.0.1:8000"
env_id = "bw-000000"
probes = [
    ("RESIZE",  "PATCH", f"/environments/{env_id}/limits"),
    ("RESIZE",  "POST",  f"/environments/{env_id}/resize"),
    ("RESIZE",  "POST",  f"/environments/{env_id}/resize-limits"),
    ("RESIZE",  "PUT",   f"/environments/{env_id}/limits"),
    ("DESTROY", "DELETE", f"/environments/{env_id}"),
    ("DESTROY", "POST",   f"/environments/{env_id}/destroy"),
    ("DESTROY", "POST",   f"/environments/{env_id}/delete"),
    ("DESTROY", "DELETE", f"/environments/{env_id}/destroy"),
]
for family, method, path in probes:
    url = base + path
    req = urllib.request.Request(url=url, method=method)
    req.add_header("Content-Type", "application/json")
    body = b"{}"
    code = None
    text = ""
    try:
        with urllib.request.urlopen(req, data=body, timeout=8) as r:
            code = r.getcode()
            text = r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        code = e.code
        try:
            text = e.read().decode("utf-8", "replace")
        except Exception:
            text = ""
    except Exception as e:
        code = "ERR"
        text = str(e)

    print(f"[{family}] {method} {path}")
    print(f"HTTP {code}")
    print(f"BODY {text}")
    if str(code) in {"401", "403"}:
        print("INTERPRETACAO rota existe (falta autenticação/permissão)")
    elif str(code) == "404":
        print("INTERPRETACAO rota não existe")
    elif str(code) == "405":
        print("INTERPRETACAO método incorreto para rota existente")
    else:
        print("INTERPRETACAO outro retorno (avaliar contexto)")
    print("---")
' || warn "Falha na sonda HTTP sem credencial."

  probe_dump="$(k_exec "$api_pod" python3 -c '
import urllib.request, urllib.error
base = "http://127.0.0.1:8000"
env_id = "bw-000000"
probes = [
    ("RESIZE",  "PATCH", f"/environments/{env_id}/limits"),
    ("RESIZE",  "POST",  f"/environments/{env_id}/resize"),
    ("RESIZE",  "POST",  f"/environments/{env_id}/resize-limits"),
    ("RESIZE",  "PUT",   f"/environments/{env_id}/limits"),
    ("DESTROY", "DELETE", f"/environments/{env_id}"),
    ("DESTROY", "POST",   f"/environments/{env_id}/destroy"),
    ("DESTROY", "POST",   f"/environments/{env_id}/delete"),
    ("DESTROY", "DELETE", f"/environments/{env_id}/destroy"),
]
for family, method, path in probes:
    url = base + path
    req = urllib.request.Request(url=url, method=method)
    req.add_header("Content-Type", "application/json")
    body = b"{}"
    code = "ERR"
    try:
        with urllib.request.urlopen(req, data=body, timeout=8) as r:
            code = str(r.getcode())
    except urllib.error.HTTPError as e:
        code = str(e.code)
    except Exception:
        code = "ERR"
    print(f"{family} {method} {path} => {code}")
' || true)"

  auth_hits_local=$(echo "$probe_dump" | grep -Ec '=> (401|403)$' || true)
  notfound_hits_local=$(echo "$probe_dump" | grep -Ec '=> 404$' || true)
  wrongmethod_hits_local=$(echo "$probe_dump" | grep -Ec '=> 405$' || true)
  resize_auth_local=$(echo "$probe_dump" | grep -Ec '^RESIZE .* => (401|403)$' || true)
  resize_405_local=$(echo "$probe_dump" | grep -Ec '^RESIZE .* => 405$' || true)
  resize_404_local=$(echo "$probe_dump" | grep -Ec '^RESIZE .* => 404$' || true)
  destroy_404_local=$(echo "$probe_dump" | grep -Ec '^DESTROY .* => 404$' || true)
  probe_auth_hits=$((probe_auth_hits + auth_hits_local))
  probe_404_hits=$((probe_404_hits + notfound_hits_local))
  probe_405_hits=$((probe_405_hits + wrongmethod_hits_local))
  probe_resize_auth_hits=$((probe_resize_auth_hits + resize_auth_local))
  probe_resize_405_hits=$((probe_resize_405_hits + resize_405_local))
  probe_resize_404_hits=$((probe_resize_404_hits + resize_404_local))
  probe_destroy_404_hits=$((probe_destroy_404_hits + destroy_404_local))
else
  warn "Pod da API não identificado; seção C parcial."
fi

print_section "D) URL que o portal realmente chama (script.js e demais .js/.html)"
if [[ -n "$portal_pod" ]]; then
  k_exec "$portal_pod" sh -c '
set +e
ROOT="/usr/share/nginx/html"
if [ ! -d "$ROOT" ]; then
  echo "Diretório $ROOT não encontrado no pod do portal"
  exit 0
fi

echo "[Arquivos analisados em $ROOT]"
find "$ROOT" -type f \( -name "*.js" -o -name "*.html" \) 2>/dev/null | sed "s|^| - |"

echo
echo "[Linhas com resize|limits|destroy|delete|desligar|excluir|shutdown|stop|environments/|fetch\(|PATCH|POST|DELETE]"
grep -RInE "resize|limits|destroy|delete|desligar|excluir|shutdown|stop|environments/|fetch\(|PATCH|POST|DELETE" "$ROOT" --include="*.js" --include="*.html" 2>/dev/null || true
' || warn "Falha ao inspecionar assets no pod do portal."

  portal_grep="$(k_exec "$portal_pod" sh -c 'grep -RInE "resize|resize-limits|/environments/.*/limits|/environments/.*/destroy|/environments/.*/delete|destroy|delete|desligar|excluir|shutdown|stop|environments/|fetch\(|PATCH|POST|DELETE" /usr/share/nginx/html --include="*.js" --include="*.html" 2>/dev/null || true' || true)"
  if echo "$portal_grep" | grep -qi "resize-limits"; then portal_calls_resize_limits=1; fi
  if echo "$portal_grep" | grep -qiE 'resize'; then portal_calls_resize=1; fi
  if echo "$portal_grep" | grep -qiE '/environments/.*/limits|limits'; then portal_calls_limits=1; fi
  if echo "$portal_grep" | grep -qiE '/environments/.*/destroy|/environments/.*/delete|destroy|delete|desligar|excluir|shutdown|stop'; then portal_calls_destroy_delete=1; fi
else
  warn "Pod do portal não identificado; seção D parcial."
fi

print_section "E) Configuração nginx do portal (/api/) e base URL/env do frontend"
if [[ -n "$portal_pod" ]]; then
  k_exec "$portal_pod" sh -c '
set +e
echo "[Nginx: blocos relevantes em /etc/nginx]"
for f in /etc/nginx/nginx.conf /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/*.conf; do
  [ -f "$f" ] || continue
  echo "--- $f ---"
  nl -ba "$f" | grep -E "location|proxy_pass|rewrite|/api/|try_files|set \$|upstream" || true
  echo
 done

echo "[Variáveis de ambiente relevantes do container]"
env | grep -Ei "API|BASE|URL|VITE|NEXT_PUBLIC|BLACKWALL" | sed -E "s/(TOKEN|SECRET|PASSWORD|PASS)=.*/\1=***REDACTED***/I" || true

echo
ROOT="/usr/share/nginx/html"
if [ -d "$ROOT" ]; then
  echo "[Pistas de baseURL/API_URL nos assets]"
  grep -RInE "baseURL|apiUrl|API_URL|BASE_URL|/api/" "$ROOT" --include="*.js" --include="*.html" 2>/dev/null || true
fi
' || warn "Falha ao coletar configuração nginx/env do portal."
else
  warn "Pod do portal não identificado; seção E parcial."
fi

print_section "F) Logs recentes da API (filtrados por environments|resize|limits|destroy|delete|DELETE|404|405)"
if [[ -n "$api_pod" ]]; then
  filt="$(k_logs "$api_pod" --tail=300 | grep -Ei 'environments|resize|limits|destroy|delete|DELETE|404|405' | tail -n 80 || true)"
  if [[ -n "$filt" ]]; then
    echo "$filt"
  else
    warn "Nenhuma linha filtrada encontrada nas últimas 300 linhas; exibindo tail bruto de 80 linhas."
    k_logs "$api_pod" --tail=80 || true
  fi
else
  warn "Pod da API não identificado; seção F parcial."
fi

print_section "G) Veredito automático"

veredito="INCONCLUSIVO"
proximo_passo="$PASSO_INCONCLUSIVO"

# Heurística principal
if (( probe_resize_404_hits >= 4 && probe_destroy_404_hits >= 4 )); then
  veredito="PORTAL_E_API_DIVERGENTES"
  proximo_passo="$PASSO_DIVERGENCIA_SISTEMICA"
elif (( probe_resize_auth_hits > 0 )); then
  veredito="AUTENTICACAO"
  proximo_passo="$PASSO_AUTH"
elif (( api_has_patch_limits == 1 && api_has_any_resize == 0 && portal_calls_resize == 1 )); then
  veredito="URL_DO_PORTAL_DIVERGENTE"
  proximo_passo="$PASSO_URL_DIVERGENTE"
elif (( api_has_patch_limits == 0 && api_has_any_resize == 0 && probe_resize_404_hits >= 3 )); then
  if echo "$api_image" | grep -q "20261119-112643"; then
    veredito="API_DESATUALIZADA"
    proximo_passo="$PASSO_API_DESATUALIZADA"
  else
    veredito="ROTA_AUSENTE_NA_API"
    proximo_passo="$PASSO_ROTA_AUSENTE"
  fi
elif (( probe_resize_405_hits > 0 )); then
  veredito="URL_DO_PORTAL_DIVERGENTE"
  proximo_passo="$PASSO_URL_DIVERGENTE"
else
  veredito="INCONCLUSIVO"
  proximo_passo="$PASSO_INCONCLUSIVO"
fi

echo "Resumo de sinais:"
echo " - api_has_patch_limits=${api_has_patch_limits}"
echo " - api_has_any_resize=${api_has_any_resize}"
echo " - api_has_any_limits=${api_has_any_limits}"
echo " - api_has_any_destroy_delete=${api_has_any_destroy_delete}"
echo " - portal_calls_resize=${portal_calls_resize}"
echo " - portal_calls_limits=${portal_calls_limits}"
echo " - portal_calls_destroy_delete=${portal_calls_destroy_delete}"
echo " - probe_auth_hits=${probe_auth_hits}"
echo " - probe_404_hits=${probe_404_hits}"
echo " - probe_resize_404_hits=${probe_resize_404_hits}"
echo " - probe_destroy_404_hits=${probe_destroy_404_hits}"
echo " - probe_405_hits=${probe_405_hits}"
echo " - api_image=${api_image:-<indisponível>}"

echo
echo "VEREDITO: ${veredito}"
echo "PROXIMO_PASSO: ${proximo_passo}"

echo
echo "Fim do diagnóstico (somente leitura)."
