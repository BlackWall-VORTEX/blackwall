#!/usr/bin/env bash
# =====================================================================
# BlackWall - correcao das rotas do portal (resize -> limits)
# ESCRITA: altera /usr/share/nginx/html/script.js no pod do portal.
# Faz backup antes e permite rollback com --rollback.
# Rodar na bw-k3s:  sudo bash patch_portal_rotas.sh
# =====================================================================
set -uo pipefail

NAMESPACE="${NAMESPACE:-blackwall}"
PORTAL_DEPLOY="${PORTAL_DEPLOY:-blackwall-portal}"
HTML_DIR="/usr/share/nginx/html"
TARGET="$HTML_DIR/script.js"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_HOST_DIR="${BACKUP_HOST_DIR:-/home/ubuntu/blackwall_portal_backups}"
MODE="apply"

for arg in "$@"; do
  case "$arg" in
    --rollback) MODE="rollback" ;;
    --check)    MODE="check" ;;
    -h|--help)  sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "Argumento desconhecido: $arg"; exit 2 ;;
  esac
done

c_reset="\033[0m"; c_ok="\033[1;32m"; c_warn="\033[1;33m"; c_err="\033[1;31m"; c_title="\033[1;36m"
ok()   { printf "${c_ok}OK${c_reset}    %s\n" "$*"; }
warn() { printf "${c_warn}AVISO${c_reset} %s\n" "$*"; }
err()  { printf "${c_err}ERRO${c_reset}  %s\n" "$*"; }
sec()  { printf "\n${c_title}==== %s ====${c_reset}\n" "$*"; }

command -v kubectl >/dev/null 2>&1 || { err "kubectl nao encontrado neste host."; exit 1; }

sec "0) Localizando o pod do portal"
POD="$(kubectl -n "$NAMESPACE" get pods -l app="$PORTAL_DEPLOY" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
if [ -z "${POD:-}" ]; then
  POD="$(kubectl -n "$NAMESPACE" get pods --no-headers 2>/dev/null | awk '/'"$PORTAL_DEPLOY"'/ && /Running/ {print $1; exit}')"
fi
[ -n "${POD:-}" ] || { err "Pod do portal nao encontrado no namespace $NAMESPACE."; exit 1; }
ok "Pod: $POD"

kubectl -n "$NAMESPACE" exec "$POD" -- test -f "$TARGET" 2>/dev/null \
  || { err "Arquivo $TARGET nao existe no pod."; exit 1; }
ok "Arquivo alvo presente: $TARGET"

sec "1) O arquivo e persistente?"
MOUNT_LINE="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "grep -E 'nginx/html' /proc/mounts 2>/dev/null | head -1" 2>/dev/null)"
if [ -n "${MOUNT_LINE:-}" ]; then
  ok "Diretorio vem de volume montado - a edicao sobrevive a restart do pod."
  echo "        $MOUNT_LINE"
else
  warn "Diretorio NAO e volume montado: a edicao se perde se o pod for recriado."
  warn "Nesse caso a correcao definitiva exige atualizar a imagem/fonte do portal."
fi

sec "2) Estado atual das rotas no script.js"
BEFORE_RESIZE="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "grep -c '/resize\`' $TARGET 2>/dev/null || true" | tr -d '[:space:]')"
BEFORE_LIMITS="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "grep -c '/limits\`' $TARGET 2>/dev/null || true" | tr -d '[:space:]')"
echo "  chamadas '/resize\`' : ${BEFORE_RESIZE:-0}"
echo "  chamadas '/limits\`' : ${BEFORE_LIMITS:-0}"

if [ "$MODE" = "check" ]; then
  sec "Modo --check: nada foi alterado"
  exit 0
fi

if [ "$MODE" = "rollback" ]; then
  sec "3) ROLLBACK"
  LATEST="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "ls -1t $HTML_DIR/script.js.bak-* 2>/dev/null | head -1" | tr -d '\r')"
  [ -n "${LATEST:-}" ] || { err "Nenhum backup script.js.bak-* encontrado no pod."; exit 1; }
  kubectl -n "$NAMESPACE" exec "$POD" -- cp "$LATEST" "$TARGET" || { err "Falha ao restaurar."; exit 1; }
  ok "Restaurado de: $LATEST"
  echo
  echo "Recarregue o navegador com Ctrl+Shift+R."
  exit 0
fi

sec "3) Backup"
mkdir -p "$BACKUP_HOST_DIR" 2>/dev/null || warn "Nao foi possivel criar $BACKUP_HOST_DIR"
kubectl -n "$NAMESPACE" exec "$POD" -- cp "$TARGET" "$TARGET.bak-$STAMP" \
  || { err "Falha ao criar backup dentro do pod. Abortando sem alterar nada."; exit 1; }
ok "Backup no pod: $TARGET.bak-$STAMP"

if kubectl -n "$NAMESPACE" cp "$POD:$TARGET" "$BACKUP_HOST_DIR/script.js.$STAMP" >/dev/null 2>&1; then
  ok "Backup no host: $BACKUP_HOST_DIR/script.js.$STAMP"
else
  if kubectl -n "$NAMESPACE" exec "$POD" -- cat "$TARGET" > "$BACKUP_HOST_DIR/script.js.$STAMP" 2>/dev/null; then
    ok "Backup no host (via cat): $BACKUP_HOST_DIR/script.js.$STAMP"
  else
    warn "Backup no host falhou; o backup dentro do pod existe e permite rollback."
  fi
fi

sec "4) Aplicando a correcao (PATCH /resize -> PATCH /limits)"
kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "sed -i 's#/resize\`#/limits\`#g' $TARGET" \
  || { err "Falha no sed. Restaure com: bash $0 --rollback"; exit 1; }

AFTER_RESIZE="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "grep -c '/resize\`' $TARGET 2>/dev/null || true" | tr -d '[:space:]')"
AFTER_LIMITS="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "grep -c '/limits\`' $TARGET 2>/dev/null || true" | tr -d '[:space:]')"
echo "  chamadas '/resize\`' : ${AFTER_RESIZE:-0}"
echo "  chamadas '/limits\`' : ${AFTER_LIMITS:-0}"

if [ "${AFTER_RESIZE:-0}" != "0" ]; then
  err "Ainda restam chamadas /resize. Rollback: bash $0 --rollback"
  exit 1
fi
if [ "${AFTER_LIMITS:-0}" = "0" ]; then
  err "Nenhuma chamada /limits encontrada apos a edicao. Rollback: bash $0 --rollback"
  exit 1
fi
ok "Edicao aplicada e conferida no arquivo."

sec "5) Conferindo o que o nginx entrega"
SERVED="$(kubectl -n "$NAMESPACE" exec "$POD" -- sh -c "wget -qO- http://127.0.0.1:8080/script.js 2>/dev/null | grep -c '/limits\`' || true" | tr -d '[:space:]')"
if [ "${SERVED:-0}" != "0" ]; then
  ok "O nginx ja serve a versao corrigida (${SERVED} ocorrencia(s) de /limits)."
else
  warn "Nao foi possivel confirmar via wget dentro do pod. Confira pelo navegador."
fi

sec "Resumo"
echo "  Backup no pod : $TARGET.bak-$STAMP"
echo "  Rollback      : sudo bash $0 --rollback"
echo "  Recarregue o portal com Ctrl+Shift+R (o nginx envia Cache-Control de 1h para .js)."
echo
echo "IMPORTANTE: esta correcao resolve apenas o resize."
echo "As acoes DESLIGAR / REINICIAR continuam sem rota na API (ver CORRECAO_PORTAL_ROTAS.md)."
