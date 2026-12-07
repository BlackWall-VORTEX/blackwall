#!/usr/bin/env bash
# 08_fix_resize_body.sh — corrige "Input should be a valid dictionary" no ALTERAR HARDWARE (bw-k3s)
#
# Causa provável: o portal envia o corpo do resize como texto JSON (string) e não como objeto,
# então o FastAPI recebe um "texto" no lugar do {"vcpu":..,"memory_gb":..,"storage_gb":..}.
# Correção na API (sem mexer no portal): LimitsRequest aceita corpo em texto e decodifica.
# Também registra no log o tipo do corpo recebido quando der 422 em /limits ou /resize.
#
# Somente leitura extra: mostra como a API repassa o resize ao runner (valor novo x soma)
# e o trecho do portal que monta o corpo do resize.
#
# Uso:
#   bash 08_fix_resize_body.sh                  # dry-run (padrão, não grava)
#   bash 08_fix_resize_body.sh --apply --rebuild
#   bash 08_fix_resize_body.sh --rollback --rebuild
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_ROOT="${BACKUP_ROOT:-/home/ubuntu/blackwall_api_backups}"
NS="${NS:-blackwall}"
APP_DIR="${APP_DIR:-}"
MODE="dry-run"; REBUILD=0; SHOW=1

info(){ echo "[INFO] $*"; }
die(){ echo "[ERRO] $*" >&2; exit 1; }
usage(){ sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) MODE="dry-run" ;;
    --apply) MODE="apply" ;;
    --rollback) MODE="rollback" ;;
    --rebuild) REBUILD=1 ;;
    --no-show) SHOW=0 ;;
    --app-dir) shift; APP_DIR="${1:-}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "Opção desconhecida: $1 (use --help)" ;;
  esac
  shift
done

if [[ -z "$APP_DIR" ]]; then
  for d in /home/ubuntu/blackwall-api-build-0.8/app /home/ubuntu/blackwall-api/app; do
    [[ -f "$d/main.py" ]] && { APP_DIR="$d"; break; }
  done
fi
[[ -n "$APP_DIR" && -f "$APP_DIR/main.py" ]] || die "Fonte da API não encontrada (use --app-dir)"
MAIN="$APP_DIR/main.py"
info "Fonte app: $APP_DIR"

run_rebuild(){
  [[ $REBUILD -eq 1 ]] || return 0
  [[ -f "$SCRIPT_DIR/03_build_rollout_v09.sh" ]] || die "03_build_rollout_v09.sh não está em $SCRIPT_DIR"
  info "Executando rebuild + rollout..."
  bash "$SCRIPT_DIR/03_build_rollout_v09.sh" --reuse-build-dir
}

show_context(){
  [[ $SHOW -eq 1 ]] || return 0
  echo; echo "===== [leitura] Como a API repassa o resize (valor novo x soma) ====="
  python3 - "$MAIN" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read().splitlines()
for i, l in enumerate(src):
    if re.match(r"\s*def task_resize_environment\(", l):
        j = i + 1
        while j < len(src) and (src[j].startswith(" ") or not src[j].strip()):
            j += 1
        for k in range(i, min(j, i + 40)):
            print(f"{k+1:5}: {src[k]}")
        break
else:
    print("task_resize_environment não encontrada")
PY
  echo; echo "===== [leitura] Portal: montagem do corpo do resize ====="
  local pod
  pod="$(kubectl -n "$NS" get pods -o name 2>/dev/null | grep -m1 portal | sed 's#pod/##')"
  if [[ -n "$pod" ]]; then
    kubectl -n "$NS" exec "$pod" -- sh -c "grep -n -B4 -A12 'endpointAttempts\|\"/limits\"' /usr/share/nginx/html/script.js | head -n 80" 2>/dev/null \
      || echo "não foi possível ler script.js no pod $pod"
  else
    echo "pod do portal não encontrado no namespace $NS"
  fi
}

if [[ "$MODE" == "rollback" ]]; then
  last="$(ls -1d "$BACKUP_ROOT"/fix-resize-body-* 2>/dev/null | sort | tail -n1)"
  [[ -n "$last" ]] || die "Nenhum backup fix-resize-body-* em $BACKUP_ROOT"
  (cd "$last" && sha256sum -c SHA256SUMS) || die "Checksum do backup não confere: $last"
  cp -p "$last/main.py" "$MAIN" || die "Falha ao restaurar"
  info "Restaurado de $last"
  run_rebuild
  exit 0
fi

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
cp -p "$MAIN" "$TMPD/main.py"

cat > "$TMPD/patch.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
log = []

# 1) LimitsRequest: aceita corpo em texto JSON (até 2 níveis de string)
anchor = ("    def _alias_limits(cls, data):\n"
          "        if isinstance(data, dict):\n")
decode = ("    def _alias_limits(cls, data):\n"
          "        # BW_LIMITS_STR_BODY_V09: portal pode mandar o corpo como texto JSON\n"
          "        for _ in range(2):\n"
          "            if isinstance(data, (bytes, bytearray)):\n"
          "                data = data.decode(\"utf-8\", \"replace\")\n"
          "            if isinstance(data, str):\n"
          "                try:\n"
          "                    data = json.loads(data)\n"
          "                except Exception:\n"
          "                    break\n"
          "        if isinstance(data, dict) and isinstance(data.get(\"limits\"), dict):\n"
          "            data = dict(data[\"limits\"])\n"
          "        if isinstance(data, dict):\n")
if "BW_LIMITS_STR_BODY_V09" in s:
    log.append("SKIP LimitsRequest já decodifica corpo em texto")
elif anchor in s:
    s = s.replace(anchor, decode, 1)
    log.append("OK   LimitsRequest aceita corpo em texto JSON e {\"limits\": {...}}")
else:
    sys.exit("ERRO: _alias_limits do LimitsRequest não está no formato esperado")

if "\nimport json\n" not in s and not s.startswith("import json\n"):
    sys.exit("ERRO: main.py não importa json (esperado no topo)")

# 2) log do tipo de corpo no 422 de /limits e /resize
old = '        logger.warning(f"422 em {path}: {msgs}")\n'
new = ('        _b = getattr(exc, "body", None)\n'
       '        logger.warning(f"422 em {path}: {msgs} | tipo_corpo={type(_b).__name__} amostra={str(_b)[:120]!r}")  # BW_422_BODYTYPE_V09\n')
if "BW_422_BODYTYPE_V09" in s:
    log.append("SKIP log do tipo de corpo já presente")
elif old in s:
    s = s.replace(old, new, 1)
    log.append("OK   log do 422 inclui tipo do corpo recebido")
else:
    sys.exit("ERRO: handler 422 do 07 não encontrado (rode o 07 antes)")

open(p, "w", encoding="utf-8").write(s)
print("\n".join(log))
PY

python3 "$TMPD/patch.py" "$TMPD/main.py" || die "Patch abortado. Nada foi gravado."
python3 -m py_compile "$TMPD/main.py" || die "Sintaxe inválida no resultado. Nada foi gravado."

echo; info "Diff proposto:"
diff -u "$MAIN" "$TMPD/main.py"
show_context

if cmp -s "$MAIN" "$TMPD/main.py"; then
  info "Nada a alterar (já aplicado)."
  [[ "$MODE" == "apply" ]] && run_rebuild
  exit 0
fi
if [[ "$MODE" != "apply" ]]; then
  echo; info "Dry-run concluído. Nada foi gravado. Para aplicar: bash $0 --apply --rebuild"
  exit 0
fi

BK="$BACKUP_ROOT/fix-resize-body-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BK" || die "Não foi possível criar $BK"
cp -p "$MAIN" "$BK/" && (cd "$BK" && sha256sum main.py > SHA256SUMS && sha256sum -c SHA256SUMS >/dev/null) \
  || die "Backup falhou. Nada foi gravado."
info "Backup: $BK"
cp "$TMPD/main.py" "$MAIN"
if ! python3 -m py_compile "$MAIN"; then
  cp -p "$BK/main.py" "$MAIN"; die "Sintaxe quebrou após gravar; backup restaurado."
fi
info "Correção aplicada em $MAIN"
run_rebuild
