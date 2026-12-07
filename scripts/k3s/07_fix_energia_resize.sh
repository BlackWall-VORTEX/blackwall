#!/usr/bin/env bash
# 07_fix_energia_resize.sh — corrige DESLIGAR/LIGAR/REINICIAR e ALTERAR HARDWARE na API (bw-k3s)
#
# Causas encontradas no diagnóstico 05:
#  1) runner.py: run_bw_runner só aceita apply/destroy/resize/status/progress/info/credentials
#     -> shutdown/start/restart caem em ValueError("Ação não permitida.")
#  2) _bw_call_runner_power manda vlan_tag=0 -> próximo erro seria "VLAN inválida."
#  3) Rotas de energia e /limits usam require_admin; a matriz do cliente libera o DONO também.
#     Corrige usando o padrão que já existe na API: get_current_user + _load_env (dono OU admin).
#  4) LimitsRequest exige vcpu+memory_gb+storage_gb; corpo parcial vira 422 com detail em lista
#     -> portal mostra [object Object]. Campos passam a ser opcionais (completa com valor atual)
#     e o 422 de /limits e /resize passa a ter detail em texto.
#
# Uso:
#   bash 07_fix_energia_resize.sh               # dry-run (padrão, não grava)
#   bash 07_fix_energia_resize.sh --apply       # grava (com backup)
#   bash 07_fix_energia_resize.sh --apply --rebuild   # grava + build/rollout (03 --reuse-build-dir)
#   bash 07_fix_energia_resize.sh --rollback    # restaura o último backup deste script
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_ROOT="${BACKUP_ROOT:-/home/ubuntu/blackwall_api_backups}"
APP_DIR="${APP_DIR:-}"
MODE="dry-run"; REBUILD=0

info(){ echo "[INFO] $*"; }
warn(){ echo "[AVISO] $*" >&2; }
die(){ echo "[ERRO] $*" >&2; exit 1; }

usage(){ sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) MODE="dry-run" ;;
    --apply) MODE="apply" ;;
    --rollback) MODE="rollback" ;;
    --rebuild) REBUILD=1 ;;
    --app-dir) shift; APP_DIR="${1:-}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "Opção desconhecida: $1 (use --help)" ;;
  esac
  shift
done

if [[ -z "$APP_DIR" ]]; then
  for d in /home/ubuntu/blackwall-api-build-0.8/app /home/ubuntu/blackwall-api/app; do
    [[ -f "$d/main.py" && -f "$d/runner.py" ]] && { APP_DIR="$d"; break; }
  done
fi
[[ -n "$APP_DIR" && -f "$APP_DIR/main.py" && -f "$APP_DIR/runner.py" ]] || die "Fonte da API não encontrada (use --app-dir)"
MAIN="$APP_DIR/main.py"; RUNNER="$APP_DIR/runner.py"
info "Fonte app: $APP_DIR"

run_rebuild(){
  [[ $REBUILD -eq 1 ]] || return 0
  [[ -f "$SCRIPT_DIR/03_build_rollout_v09.sh" ]] || die "03_build_rollout_v09.sh não está em $SCRIPT_DIR"
  info "Executando rebuild + rollout..."
  bash "$SCRIPT_DIR/03_build_rollout_v09.sh" --reuse-build-dir
}

if [[ "$MODE" == "rollback" ]]; then
  last="$(ls -1d "$BACKUP_ROOT"/fix-energia-resize-* 2>/dev/null | sort | tail -n1)"
  [[ -n "$last" ]] || die "Nenhum backup fix-energia-resize-* em $BACKUP_ROOT"
  (cd "$last" && sha256sum -c SHA256SUMS) || die "Checksum do backup não confere: $last"
  cp -p "$last/main.py" "$MAIN" && cp -p "$last/runner.py" "$RUNNER" || die "Falha ao restaurar"
  info "Restaurado de $last"
  run_rebuild
  exit 0
fi

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
cp -p "$MAIN" "$TMPD/main.py"; cp -p "$RUNNER" "$TMPD/runner.py"

cat > "$TMPD/patch.py" <<'PY'
import re, sys
main_p, runner_p = sys.argv[1], sys.argv[2]
main = open(main_p, encoding="utf-8").read()
runner = open(runner_p, encoding="utf-8").read()
log = []

# 1) runner.py: libera shutdown/start/restart no run_bw_runner
m = re.search(r"def run_bw_runner\(.*?\n(\s*)if action not in \{([^}]*)\}", runner, re.S)
if not m:
    sys.exit("ERRO: whitelist de ações do run_bw_runner não encontrada em runner.py")
items = m.group(2)
if '"shutdown"' in items and '"start"' in items and '"restart"' in items:
    log.append("SKIP runner.py whitelist já contém shutdown/start/restart")
else:
    new_items = items.rstrip() + ', "shutdown", "start", "restart"'
    runner = runner[:m.start(2)] + new_items + runner[m.end(2):]
    log.append("OK   runner.py whitelist += shutdown, start, restart")

# 2) main.py: _bw_call_runner_power com vlan_tag real
NEW_CALL = '''def _bw_call_runner_power(action: str, env_id: str):
    # BW_FIX_VLAN_V09: usa a VLAN real do ambiente (run_bw_runner exige 1..4094)
    with get_db() as conn:
        cur = conn.cursor()
        cur.execute("SELECT vlan_tag FROM environments WHERE id = ?", (env_id,))
        row = cur.fetchone()
    vlan = _bw_row_get(row, "vlan_tag", 0)
    if not vlan:
        raise RuntimeError("vlan_tag do ambiente não encontrado no banco")
    return run_bw_runner(action, env_id, int(vlan))
'''
if "BW_FIX_VLAN_V09" in main:
    log.append("SKIP _bw_call_runner_power já usa vlan real")
else:
    m = re.search(r"def _bw_call_runner_power\(action: str, env_id: str\):\n(?:    .*\n|\s*\n)*?(?=\n\ndef |\ndef )", main)
    if not m:
        sys.exit("ERRO: _bw_call_runner_power não encontrada no formato esperado")
    main = main[:m.start()] + NEW_CALL + main[m.end():]
    log.append("OK   _bw_call_runner_power -> vlan_tag do banco")

# 3) rotas de energia: dono OU admin (get_current_user + _load_env)
for action in ("shutdown", "start", "restart"):
    pat = re.compile(
        r'(@app\.post\("/environments/\{env_id\}/' + action + r'"\)\ndef \w+\(\n\s*env_id: str,\n\s*)'
        r'admin_user\s*=\s*Depends\(require_admin\),(\n\):\n)(\s*)(return _bw_execute_power_action)')
    if pat.search(main):
        main = pat.sub(lambda mm: mm.group(1) + "admin_user: dict = Depends(get_current_user)," + mm.group(2)
                       + mm.group(3) + "_load_env(env_id, admin_user)  # BW_OWNER_OR_ADMIN_V09\n"
                       + mm.group(3) + mm.group(4), main, count=1)
        log.append(f"OK   POST /{action}: require_admin -> dono OU admin")
    elif re.search(r'/' + action + r'"\)\ndef \w+\(\n\s*env_id: str,\n\s*admin_user: dict = Depends\(get_current_user\)', main):
        log.append(f"SKIP POST /{action} já é dono OU admin")
    else:
        sys.exit(f"ERRO: rota POST /{action} não está no formato esperado")

# 4) /limits: dono OU admin (_load_env já valida o dono)
lim_old = "def update_environment_limits(env_id: str, req: LimitsRequest, bg: BackgroundTasks, user: dict = Depends(require_admin)):"
lim_new = "def update_environment_limits(env_id: str, req: LimitsRequest, bg: BackgroundTasks, user: dict = Depends(get_current_user)):"
if lim_old in main:
    main = main.replace(lim_old, lim_new, 1); log.append("OK   PATCH /limits: require_admin -> dono OU admin")
elif lim_new in main:
    log.append("SKIP PATCH /limits já é dono OU admin")
else:
    sys.exit("ERRO: assinatura de update_environment_limits não reconhecida")

# 5) LimitsRequest com campos opcionais + completa com valores atuais
fields_old = ("    vcpu: int = Field(ge=3, le=96)\n"
              "    memory_gb: int = Field(ge=3, le=192)\n"
              "    storage_gb: int = Field(ge=8, le=2000)\n")
fields_new = ("    vcpu: Optional[int] = Field(default=None, ge=3, le=96)\n"
              "    memory_gb: Optional[int] = Field(default=None, ge=3, le=192)\n"
              "    storage_gb: Optional[int] = Field(default=None, ge=8, le=2000)\n")
if fields_old in main:
    main = main.replace(fields_old, fields_new, 1)
    alias_old = '            if "disk_gb" in data and "storage_gb" not in data:\n                data["storage_gb"] = data["disk_gb"]\n'
    alias_new = alias_old + ('            for _src, _dst in (("cpu", "vcpu"), ("vcpus", "vcpu"), ("ram", "memory_gb"), ("ram_gb", "memory_gb"), ("disk", "storage_gb")):\n'
                             '                if _src in data and _dst not in data:\n'
                             '                    data[_dst] = data[_src]\n')
    if alias_old in main:
        main = main.replace(alias_old, alias_new, 1)
    log.append("OK   LimitsRequest: campos opcionais + aliases cpu/vcpus/ram/disk")
elif fields_new in main:
    log.append("SKIP LimitsRequest já opcional")
else:
    sys.exit("ERRO: campos do LimitsRequest não estão no formato esperado")

fill_anchor = lim_new + "\n    env = _load_env(env_id, user)\n"
fill = ("    # BW_LIMITS_FILL_V09: campo não enviado mantém o valor atual\n"
        "    if req.vcpu is None: req.vcpu = int(env.get(\"vcpu\") or 0)\n"
        "    if req.memory_gb is None: req.memory_gb = int(env.get(\"memory_gb\") or 0)\n"
        "    if req.storage_gb is None: req.storage_gb = int(env.get(\"disk_gb\") or 0)\n")
if "BW_LIMITS_FILL_V09" in main:
    log.append("SKIP /limits já completa campos ausentes")
elif fill_anchor in main:
    main = main.replace(fill_anchor, fill_anchor + fill, 1); log.append("OK   /limits completa campos ausentes")
else:
    sys.exit("ERRO: início da rota /limits não reconhecido")

# 6) 422 legível em /limits e /resize (outras rotas mantêm o padrão do FastAPI)
H = '''

# >>> BW_LIMITS_422_V09
from fastapi.exceptions import RequestValidationError as _BwRVE
from fastapi.responses import JSONResponse as _BwJSON
from fastapi.exception_handlers import request_validation_exception_handler as _bw_default_422


@app.exception_handler(_BwRVE)
async def _bw_limits_validation_handler(request, exc):
    path = request.url.path
    if path.endswith("/limits") or path.endswith("/resize"):
        msgs = []
        for e in exc.errors():
            loc = ".".join(str(x) for x in e.get("loc", []) if x != "body")
            msgs.append(f"{loc}: {e.get('msg')}" if loc else str(e.get("msg")))
        logger.warning(f"422 em {path}: {msgs}")
        return _BwJSON(status_code=422, content={"detail": "Dados inválidos para alterar hardware: " + "; ".join(msgs)})
    return await _bw_default_422(request, exc)
# <<< BW_LIMITS_422_V09
'''
if "BW_LIMITS_422_V09" in main:
    log.append("SKIP handler 422 já presente")
else:
    main = main.rstrip("\n") + "\n" + H
    log.append("OK   handler 422 legível para /limits e /resize")

open(main_p, "w", encoding="utf-8").write(main)
open(runner_p, "w", encoding="utf-8").write(runner)
print("\n".join(log))
PY

python3 "$TMPD/patch.py" "$TMPD/main.py" "$TMPD/runner.py" || die "Patch abortado. Nada foi gravado."
python3 -m py_compile "$TMPD/main.py" "$TMPD/runner.py" || die "Sintaxe inválida no resultado. Nada foi gravado."

echo; info "Diff proposto:"
diff -u "$MAIN" "$TMPD/main.py"; diff -u "$RUNNER" "$TMPD/runner.py"
if cmp -s "$MAIN" "$TMPD/main.py" && cmp -s "$RUNNER" "$TMPD/runner.py"; then
  info "Nada a alterar (já aplicado)."
  [[ "$MODE" == "apply" ]] && run_rebuild
  exit 0
fi

if [[ "$MODE" != "apply" ]]; then
  echo; info "Dry-run concluído. Nada foi gravado. Para aplicar: bash $0 --apply --rebuild"
  exit 0
fi

BK="$BACKUP_ROOT/fix-energia-resize-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BK" || die "Não foi possível criar $BK"
cp -p "$MAIN" "$RUNNER" "$BK/" && (cd "$BK" && sha256sum main.py runner.py > SHA256SUMS && sha256sum -c SHA256SUMS >/dev/null) \
  || die "Backup falhou. Nada foi gravado."
info "Backup: $BK"

cp "$TMPD/main.py" "$MAIN" && cp "$TMPD/runner.py" "$RUNNER"
if ! python3 -m py_compile "$MAIN" "$RUNNER"; then
  cp -p "$BK/main.py" "$MAIN"; cp -p "$BK/runner.py" "$RUNNER"
  die "Sintaxe quebrou após gravar; backup restaurado."
fi
info "Correção aplicada em $APP_DIR"
run_rebuild
