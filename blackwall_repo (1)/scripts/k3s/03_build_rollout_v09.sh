#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Build e rollout seguro da API BlackWall v0.9 com suporte a rollback.

set -Eeuo pipefail

SRC_APP_DEFAULT="/opt/blackwall/api-v08/app"
SRC_APP_BUILD="/home/ubuntu/blackwall-api-build-0.8/app"
SRC_APP=""
BASE_BUILD="/home/ubuntu/blackwall-api-build-0.8"
TARGET_BUILD="/home/ubuntu/blackwall-api-build-0.9"
TARGET_APP="${TARGET_BUILD}/app"
NAMESPACE="blackwall"
DEPLOY="blackwall-api"
CONTAINER_NAME="api"

META_DIR="${TARGET_BUILD}/_meta"
PREV_IMAGE_FILE="${META_DIR}/previous_image.txt"
LAST_IMAGE_FILE="${META_DIR}/last_built_image.txt"

MODE="apply"
REUSE_BUILD_DIR=0
DO_ROLLBACK=0

usage() {
  cat <<'EOF'
Uso:
  bash 03_build_rollout_v09.sh
  bash 03_build_rollout_v09.sh --reuse-build-dir
  bash 03_build_rollout_v09.sh --rollback

Opções:
  --reuse-build-dir   Reutiliza /home/ubuntu/blackwall-api-build-0.9 se já existir.
  --rollback          Volta deployment para a imagem anterior registrada.

Observações:
- Não executa 'crictl rmi --prune'.
- Não remove diretório de build existente automaticamente.
EOF
}

log() {
  echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*"
}

fail() {
  echo "ERRO: $*" >&2
  exit 1
}

k() {
  kubectl "$@"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --reuse-build-dir)
        REUSE_BUILD_DIR=1
        shift
        ;;
      --rollback)
        DO_ROLLBACK=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        fail "Argumento inválido: $1"
        ;;
    esac
  done
}

ensure_cmds() {
  command -v kubectl >/dev/null 2>&1 || fail "kubectl não encontrado no PATH."
  command -v docker >/dev/null 2>&1 || fail "docker não encontrado no PATH."
  command -v python3 >/dev/null 2>&1 || fail "python3 não encontrado no PATH."
}

get_current_image() {
  k -n "$NAMESPACE" get deploy "$DEPLOY" -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}'
}

extract_tag() {
  local image="$1"
  echo "$image" | awk -F: '{print $NF}'
}

resolve_src_app() {
  if [[ -f "${SRC_APP_DEFAULT}/main.py" && -f "${SRC_APP_DEFAULT}/runner.py" && -f "${SRC_APP_DEFAULT}/database.py" ]]; then
    SRC_APP="$SRC_APP_DEFAULT"
  elif [[ -f "${SRC_APP_BUILD}/main.py" && -f "${SRC_APP_BUILD}/runner.py" && -f "${SRC_APP_BUILD}/database.py" ]]; then
    SRC_APP="$SRC_APP_BUILD"
  else
    fail "Nenhuma fonte app válida encontrada (testado: ${SRC_APP_DEFAULT} e ${SRC_APP_BUILD})"
  fi
}

prepare_build_tree() {
  resolve_src_app
  log "Fonte app detectada: $SRC_APP"
  [[ -d "$SRC_APP" ]] || fail "Fonte app ausente: $SRC_APP"
  [[ -d "$BASE_BUILD" ]] || fail "Build base ausente: $BASE_BUILD"
  [[ -f "$BASE_BUILD/Dockerfile" ]] || fail "Dockerfile ausente em $BASE_BUILD"

  if [[ -d "$TARGET_BUILD" ]]; then
    if (( REUSE_BUILD_DIR == 0 )); then
      fail "${TARGET_BUILD} já existe. Use --reuse-build-dir para reutilizar sem apagar."
    fi
    log "Reutilizando diretório existente: $TARGET_BUILD"
  else
    mkdir -p "$TARGET_BUILD"
    cp -a "${BASE_BUILD}/." "$TARGET_BUILD/"
    log "Diretório de build criado a partir da base: $TARGET_BUILD"
  fi

  mkdir -p "$TARGET_APP"
  mkdir -p "$META_DIR"

  # Sincronização controlada do app sem apagar o diretório de build inteiro
  find "$TARGET_APP" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
  cp -a "${SRC_APP}/." "$TARGET_APP/"

  [[ -f "$TARGET_BUILD/Dockerfile" ]] || fail "Dockerfile ausente em $TARGET_BUILD após preparação."
}

build_image() {
  local ts image
  ts="$(date +%Y%m%d-%H%M%S)"
  image="blackwall-api:0.9-${ts}"

  log "Build da imagem: $image" >&2
  docker build -t "$image" "$TARGET_BUILD" >&2

  echo "$image" > "$LAST_IMAGE_FILE"
  log "Imagem registrada em $LAST_IMAGE_FILE" >&2

  echo "$image"
}

import_into_k3s() {
  local image="$1"
  local tar_path="${TARGET_BUILD}/_meta/${image//[:\/]/_}.tar"

  log "Exportando imagem para TAR: $tar_path"
  docker save "$image" -o "$tar_path"

  log "Importando imagem no containerd do k3s"
  sudo k3s ctr images import "$tar_path"

  log "Importação concluída"
}

rollout_image() {
  local new_image="$1"
  local current_image

  current_image="$(get_current_image)"
  [[ -n "$current_image" ]] || fail "Não foi possível identificar imagem atual do deployment."

  echo "$current_image" > "$PREV_IMAGE_FILE"
  log "Imagem anterior registrada em $PREV_IMAGE_FILE: $current_image"

  log "Atualizando deployment para $new_image"
  k -n "$NAMESPACE" set image "deploy/${DEPLOY}" "${CONTAINER_NAME}=${new_image}"

  log "Aguardando rollout"
  k -n "$NAMESPACE" rollout status "deploy/${DEPLOY}" --timeout=180s
}

validate_health_and_routes() {
  local pod
  pod="$(k -n "$NAMESPACE" get pods -l app=blackwall-api -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' | head -n1)"
  [[ -n "$pod" ]] || fail "Nenhum pod Running da API encontrado para validação."

  log "Pod para validação: $pod"

  log "Validando /health (com retry)"
  local ok=0 i
  for i in $(seq 1 20); do
    if k -n "$NAMESPACE" exec "$pod" -c "$CONTAINER_NAME" -- python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/health", timeout=5).read().decode("utf-8","replace"))' 2>/dev/null; then
      ok=1
      break
    fi
    log "tentativa ${i}/20 sem resposta; aguardando 3s"
    sleep 3
  done
  (( ok == 1 )) || fail "API não respondeu em /health após 20 tentativas."

  log "Validando rotas no openapi.json (shutdown/start/restart)"
  k -n "$NAMESPACE" exec "$pod" -c "$CONTAINER_NAME" -- python3 -c '
import json, urllib.request
j=json.loads(urllib.request.urlopen("http://127.0.0.1:8000/openapi.json", timeout=8).read().decode())
paths=j.get("paths", {})
required = [
    ("/environments/{env_id}/shutdown", "POST"),
    ("/environments/{env_id}/start", "POST"),
    ("/environments/{env_id}/restart", "POST"),
    ("/environments/{env_id}/limits", "PATCH"),
]
for p, method in required:
    methods = {k.upper() for k in (paths.get(p) or {}).keys()}
    if method not in methods:
        raise SystemExit(f"ERRO: rota obrigatória ausente/inválida: {method} {p}")
for p, m in sorted(paths.items()):
    if any(x in p for x in ("shutdown", "start", "restart", "limits")):
        joined = ",".join(sorted(x.upper() for x in m.keys()))
        print(f"{joined}\t{p}")
'
}

do_rollback() {
  [[ -f "$PREV_IMAGE_FILE" ]] || fail "Arquivo com imagem anterior não encontrado: $PREV_IMAGE_FILE"
  local previous_image
  previous_image="$(cat "$PREV_IMAGE_FILE")"
  [[ -n "$previous_image" ]] || fail "Imagem anterior vazia em $PREV_IMAGE_FILE"

  log "Rollback para imagem anterior: $previous_image"
  k -n "$NAMESPACE" set image "deploy/${DEPLOY}" "${CONTAINER_NAME}=${previous_image}"
  k -n "$NAMESPACE" rollout status "deploy/${DEPLOY}" --timeout=180s

  log "Validação pós-rollback (/health)"
  local pod
  pod="$(k -n "$NAMESPACE" get pods -l app=blackwall-api -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' | head -n1)"
  [[ -n "$pod" ]] || fail "Nenhum pod Running da API após rollback."
  k -n "$NAMESPACE" exec "$pod" -- python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/health", timeout=8).read().decode("utf-8","replace"))'

  log "Rollback concluído."
}

main() {
  parse_args "$@"
  ensure_cmds

  if (( DO_ROLLBACK == 1 )); then
    do_rollback
    exit 0
  fi

  prepare_build_tree

  local new_image
  new_image="$(build_image)"

  import_into_k3s "$new_image"
  rollout_image "$new_image"
  validate_health_and_routes

  log "Build + rollout concluídos com sucesso."
  log "Imagem atual: $new_image"
  log "Imagem anterior para rollback: $(cat "$PREV_IMAGE_FILE" 2>/dev/null || echo '<não registrada>')"
}

main "$@"
