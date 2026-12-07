#!/usr/bin/env bash
# 🔍 SOMENTE LEITURA
# Inspeção defensiva da API BlackWall na bw-k3s antes de qualquer patch.

set -u
set -o pipefail

BUILD_BASE="/home/ubuntu/blackwall-api-build-0.8"
BUILD_APP="${BUILD_BASE}/app"
DOCKERFILE_PATH="${BUILD_BASE}/Dockerfile"
API_APP_CANDIDATES=(
  "/opt/blackwall/api-v08/app"
  "/home/ubuntu/blackwall-api-build-0.8/app"
)
API_APP_DIR=""
NAMESPACE="blackwall"
DEPLOY="blackwall-api"

hr() {
  printf '\n%s\n' "============================================================"
}

show_file_hash() {
  local f="$1"
  if [[ -f "$f" ]]; then
    sha256sum "$f" || true
  else
    echo "ARQUIVO AUSENTE: $f"
  fi
}

grep_signature() {
  local file="$1"
  local pattern="$2"
  if [[ -f "$file" ]]; then
    grep -nE "$pattern" "$file" || true
  else
    echo "ARQUIVO AUSENTE: $file"
  fi
}

detect_api_app_dir() {
  local d
  for d in "${API_APP_CANDIDATES[@]}"; do
    if [[ -f "$d/main.py" && -f "$d/runner.py" && -f "$d/database.py" ]]; then
      API_APP_DIR="$d"
      return 0
    fi
  done
  API_APP_DIR="${API_APP_CANDIDATES[0]}"
  return 1
}

extract_endpoint_block() {
  local file="$1"
  local decorator="$2"
  local titulo="$3"

  echo "$titulo"
  if [[ ! -f "$file" ]]; then
    echo "ARQUIVO AUSENTE: $file"
    return 0
  fi

  python3 - "$file" "$decorator" <<'PY' || true
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
needle = sys.argv[2]
text = p.read_text(encoding="utf-8", errors="replace")
lines = text.splitlines()
indices = [i for i, ln in enumerate(lines) if needle in ln]
if len(indices) != 1:
    print(f"ÂNCORA '{needle}' encontrada {len(indices)} vez(es).")
    raise SystemExit(0)
start = indices[0]
end = len(lines)
for i in range(start + 1, len(lines)):
    if re.match(r'^\s*@app\.', lines[i]):
        end = i
        break
for i in range(start, end):
    print(f"{i+1:5d}: {lines[i]}")
PY
}

hr
echo "INSPEÇÃO BLACKWALL API v0.8 (somente leitura)"
echo "Data/Hora local: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "Data/Hora UTC:   $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

if detect_api_app_dir; then
  echo "Diretório-fonte detectado: $API_APP_DIR"
else
  echo "AVISO: nenhum diretório completo detectado; usando alvo padrão: $API_APP_DIR"
fi

echo
echo "[1] SHA256 dos arquivos principais"
show_file_hash "${API_APP_DIR}/main.py"
show_file_hash "${API_APP_DIR}/runner.py"
show_file_hash "${API_APP_DIR}/database.py"

echo
echo "[2] Assinaturas reais (grep -nE)"
grep_signature "${API_APP_DIR}/main.py" '^def[[:space:]]+log_audit\('
grep_signature "${API_APP_DIR}/main.py" '^def[[:space:]]+decide_provider\('
grep_signature "${API_APP_DIR}/runner.py" '^def[[:space:]]+run_bw_runner\('
grep_signature "${API_APP_DIR}/runner.py" '^def[[:space:]]+run_bw_runner_aws\('
grep_signature "${API_APP_DIR}/auth.py" '^def[[:space:]]+require_admin\('
grep_signature "${API_APP_DIR}/auth.py" '^def[[:space:]]+get_current_user\('

echo
echo "[3] Bloco completo do endpoint PATCH /environments/{env_id}/limits"
extract_endpoint_block "${API_APP_DIR}/main.py" '@app.patch("/environments/{env_id}/limits")' "--- BLOCO PATCH LIMITS ---"

echo
echo "[4] Como está implementado DELETE /environments/{env_id}"
extract_endpoint_block "${API_APP_DIR}/main.py" '@app.delete("/environments/{env_id}")' "--- BLOCO DELETE ENVIRONMENT ---"

echo
echo "[5] Conteúdo do Dockerfile do build"
if [[ -f "$DOCKERFILE_PATH" ]]; then
  nl -ba "$DOCKERFILE_PATH" || true
else
  echo "DOCKERFILE AUSENTE: $DOCKERFILE_PATH"
fi

echo
echo "[6] Listagem da estrutura de build base (${BUILD_BASE})"
if [[ -d "$BUILD_BASE" ]]; then
  find "$BUILD_BASE" -maxdepth 2 -mindepth 1 -printf '%y %p\n' | sort || true
else
  echo "DIRETÓRIO AUSENTE: $BUILD_BASE"
fi

echo
echo "[7] Listagem do diretório app do build base (${BUILD_APP})"
if [[ -d "$BUILD_APP" ]]; then
  find "$BUILD_APP" -maxdepth 2 -mindepth 1 -printf '%y %p\n' | sort || true
else
  echo "DIRETÓRIO AUSENTE: $BUILD_APP"
fi

echo
echo "[8] Imagem/tag atual do deployment blackwall-api"
if command -v kubectl >/dev/null 2>&1; then
  kubectl -n "$NAMESPACE" get deploy "$DEPLOY" -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}' 2>/dev/null || true
  kubectl -n "$NAMESPACE" get pods -l app=blackwall-api -o wide 2>/dev/null || true
else
  echo "kubectl não encontrado no host."
fi

echo
echo "Fim da inspeção (nenhuma escrita realizada)."
