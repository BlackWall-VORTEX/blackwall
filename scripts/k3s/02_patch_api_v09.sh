#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Patch seguro para adicionar rotas de energia (shutdown/start/restart) na API BlackWall.
# Padrão: --dry-run (não escreve). Use --apply para gravar.

set -Eeuo pipefail

API_ROOT="/opt/blackwall/api-v08"
APP_DIR_DEFAULT="${API_ROOT}/app"
APP_DIR_BUILD="/home/ubuntu/blackwall-api-build-0.8/app"
APP_DIR=""
MAIN_PY=""
RUNNER_PY=""
DB_PY=""
BACKUP_BASE=""
PATCH_NAME="api-v09-power"
MODE="dry-run"
DO_ROLLBACK=0

usage() {
  cat <<'EOF'
Uso:
  bash 02_patch_api_v09.sh                # dry-run (padrão, sem escrever)
  bash 02_patch_api_v09.sh --apply        # aplica patch (com backup + compile)
  bash 02_patch_api_v09.sh --rollback     # restaura backup mais recente e recompila

Regras:
- Dry-run não altera arquivos.
- --apply exige âncoras únicas; se não achar, aborta sem escrever.
- --rollback restaura main.py/runner.py/database.py do backup mais recente.
EOF
}

log() {
  echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*"
}

fail() {
  echo "ERRO: $*" >&2
  exit 1
}

latest_backup_dir() {
  ls -1dt "${BACKUP_BASE}/${PATCH_NAME}-"* 2>/dev/null | head -n1 || true
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --apply)
        MODE="apply"
        shift
        ;;
      --dry-run)
        MODE="dry-run"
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

resolve_app_dir() {
  if [[ -f "${APP_DIR_DEFAULT}/main.py" && -f "${APP_DIR_DEFAULT}/runner.py" && -f "${APP_DIR_DEFAULT}/database.py" ]]; then
    APP_DIR="$APP_DIR_DEFAULT"
  elif [[ -f "${APP_DIR_BUILD}/main.py" && -f "${APP_DIR_BUILD}/runner.py" && -f "${APP_DIR_BUILD}/database.py" ]]; then
    APP_DIR="$APP_DIR_BUILD"
  else
    fail "Nenhum diretório de app válido encontrado (testado: ${APP_DIR_DEFAULT} e ${APP_DIR_BUILD})"
  fi

  MAIN_PY="${APP_DIR}/main.py"
  RUNNER_PY="${APP_DIR}/runner.py"
  DB_PY="${APP_DIR}/database.py"
  BACKUP_BASE="${APP_DIR}/backups"
}

validate_inputs() {
  resolve_app_dir
  [[ -d "$APP_DIR" ]] || fail "Diretório app ausente: $APP_DIR"
  [[ -f "$MAIN_PY" ]] || fail "Arquivo ausente: $MAIN_PY"
  [[ -f "$RUNNER_PY" ]] || fail "Arquivo ausente: $RUNNER_PY"
  [[ -f "$DB_PY" ]] || fail "Arquivo ausente: $DB_PY"
}

do_rollback() {
  local bkp
  bkp="$(latest_backup_dir)"
  [[ -n "$bkp" ]] || fail "Nenhum backup ${PATCH_NAME}-* encontrado em ${BACKUP_BASE}."

  log "Rollback usando backup: $bkp"
  [[ -f "$bkp/main.py" ]] || fail "Backup inválido (main.py ausente): $bkp"
  [[ -f "$bkp/runner.py" ]] || fail "Backup inválido (runner.py ausente): $bkp"
  [[ -f "$bkp/database.py" ]] || fail "Backup inválido (database.py ausente): $bkp"

  cp -f "$bkp/main.py" "$MAIN_PY"
  cp -f "$bkp/runner.py" "$RUNNER_PY"
  cp -f "$bkp/database.py" "$DB_PY"

  python3 -m py_compile "$MAIN_PY" "$RUNNER_PY"
  log "Rollback concluído e py_compile OK."
}

create_backup() {
  local ts bkp
  ts="$(date +%Y%m%d-%H%M%S)"
  bkp="${BACKUP_BASE}/${PATCH_NAME}-${ts}"

  mkdir -p "$BACKUP_BASE"
  mkdir -p "$bkp"

  cp -f "$MAIN_PY" "$bkp/main.py" || fail "Falha ao copiar main.py para backup."
  cp -f "$RUNNER_PY" "$bkp/runner.py" || fail "Falha ao copiar runner.py para backup."
  cp -f "$DB_PY" "$bkp/database.py" || fail "Falha ao copiar database.py para backup."

  (
    cd "$bkp"
    sha256sum main.py runner.py database.py > SHA256SUMS
  ) || fail "Falha ao gerar SHA256SUMS no backup."

  [[ -f "$bkp/SHA256SUMS" ]] || fail "Backup sem SHA256SUMS."
  log "Backup criado em: $bkp" >&2
  echo "$bkp"
}

apply_patch_in_tmp() {
  local tmpdir="$1"
  local tmp_main="$tmpdir/main.py"
  local tmp_runner="$tmpdir/runner.py"

  cp -f "$MAIN_PY" "$tmp_main"
  cp -f "$RUNNER_PY" "$tmp_runner"

  python3 - "$tmp_main" "$tmp_runner" <<'PY'
import pathlib
import re
import sys

main_path = pathlib.Path(sys.argv[1])
runner_path = pathlib.Path(sys.argv[2])

MAIN_MARKER_BEGIN = "# >>> BLACKWALL_POWER_ROUTES_V09_BEGIN"
MAIN_MARKER_END = "# >>> BLACKWALL_POWER_ROUTES_V09_END"
RUNNER_MARKER_BEGIN = "# >>> BLACKWALL_POWER_RUNNER_V09_BEGIN"
RUNNER_MARKER_END = "# >>> BLACKWALL_POWER_RUNNER_V09_END"

MAIN_ANCHOR = '@app.patch("/environments/{env_id}/limits")'
RUNNER_ANCHOR = 'def run_bw_runner_aws('

main_block = '''
# >>> BLACKWALL_POWER_ROUTES_V09_BEGIN

def _bw_row_get(row, key, idx):
    if row is None:
        return None
    try:
        if hasattr(row, "keys") and key in row.keys():
            return row[key]
    except Exception:
        pass
    try:
        return row[idx]
    except Exception:
        return None


def _bw_call_runner_power(action: str, env_id: str):
    try:
        return run_bw_runner(action, env_id, 0)
    except TypeError:
        return run_bw_runner(action, env_id)


def _bw_get_actor_id(user_obj):
    if isinstance(user_obj, dict):
        return user_obj.get("id") or user_obj.get("username")
    return getattr(user_obj, "id", None)


def _bw_guard_power_operation(env_id: str, action: str):
    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute(
            "SELECT id, status, provider FROM environments WHERE id = ?",
            (env_id,),
        )
        row = cursor.fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="Ambiente não encontrado")

    env_status = _bw_row_get(row, "status", 1) or ""
    provider = (_bw_row_get(row, "provider", 2) or "").strip().lower()

    if env_status in {"provisioning", "destroying", "stopping", "starting", "restarting"}:
        raise HTTPException(
            status_code=409,
            detail=f"Ambiente em estado transitório: {env_status}",
        )

    if provider and provider != "proxmox":
        raise HTTPException(
            status_code=501,
            detail="Operação suportada apenas para ambientes Proxmox",
        )

    if action == "shutdown":
        pre_status, post_status = "stopping", "stopped"
    elif action == "start":
        pre_status, post_status = "starting", "ready"
    else:
        pre_status, post_status = "restarting", "ready"

    return env_status, provider or "proxmox", pre_status, post_status


def _bw_set_env_status(env_id: str, new_status: str):
    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute(
            "UPDATE environments SET status = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?",
            (new_status, env_id),
        )
        conn.commit()


def _bw_execute_power_action(env_id: str, action: str, admin_user, fail_msg: str):
    previous_status, provider, pre_status, post_status = _bw_guard_power_operation(env_id, action)
    actor_id = _bw_get_actor_id(admin_user)

    _bw_set_env_status(env_id, pre_status)

    try:
        result = _bw_call_runner_power(action, env_id)
        if isinstance(result, dict) and result.get("ok") is False:
            raise RuntimeError(result.get("message") or result.get("error") or f"runner falhou em {action}")
        _bw_set_env_status(env_id, post_status)

        log_audit(
            actor_id,
            f"{action}_environment",
            "environment",
            env_id,
            {
                "from_status": previous_status,
                "to_status": post_status,
                "provider": provider,
                "runner_result": result,
            },
        )
        return {"ok": True, "id": env_id, "status": post_status, "provider": provider, "result": result}
    except HTTPException:
        raise
    except Exception as exc:
        _bw_set_env_status(env_id, previous_status)
        try:
            log_audit(
                actor_id,
                f"{action}_environment_failed",
                "environment",
                env_id,
                {
                    "from_status": pre_status,
                    "to_status": previous_status,
                    "provider": provider,
                    "error": str(exc),
                },
            )
        except Exception:
            pass
        raise HTTPException(status_code=500, detail=f"{fail_msg}: {exc}")


@app.post("/environments/{env_id}/shutdown")
def shutdown_environment(
    env_id: str,
    admin_user = Depends(require_admin),
):
    return _bw_execute_power_action(env_id, "shutdown", admin_user, "Falha ao desligar ambiente")


@app.post("/environments/{env_id}/start")
def start_environment(
    env_id: str,
    admin_user = Depends(require_admin),
):
    return _bw_execute_power_action(env_id, "start", admin_user, "Falha ao iniciar ambiente")


@app.post("/environments/{env_id}/restart")
def restart_environment(
    env_id: str,
    admin_user = Depends(require_admin),
):
    return _bw_execute_power_action(env_id, "restart", admin_user, "Falha ao reiniciar ambiente")

# >>> BLACKWALL_POWER_ROUTES_V09_END
'''

runner_block = '''
# >>> BLACKWALL_POWER_RUNNER_V09_BEGIN

def _bw_run_power_action(action: str, env_id: str):
    try:
        return run_bw_runner(action, env_id, 0)
    except TypeError:
        return run_bw_runner(action, env_id)


def run_bw_runner_shutdown(env_id: str):
    return _bw_run_power_action("shutdown", env_id)


def run_bw_runner_start(env_id: str):
    return _bw_run_power_action("start", env_id)


def run_bw_runner_restart(env_id: str):
    return _bw_run_power_action("restart", env_id)

# >>> BLACKWALL_POWER_RUNNER_V09_END
'''


def ensure_anchor_once(text: str, anchor: str, name: str):
    count = text.count(anchor)
    if count != 1:
        raise SystemExit(f"Âncora '{anchor}' em {name}: esperado 1, encontrado {count}")


def find_next_decorator_or_def(lines, start_idx):
    for i in range(start_idx + 1, len(lines)):
        if re.match(r'^\s*@app\.', lines[i]) or re.match(r'^def\s+', lines[i]):
            return i
    return len(lines)


def insert_main(main_text: str) -> str:
    if MAIN_MARKER_BEGIN in main_text or MAIN_MARKER_END in main_text:
        raise SystemExit("Marcador de patch de energia já existe em main.py; abortando para evitar duplicidade.")

    ensure_anchor_once(main_text, MAIN_ANCHOR, "main.py")

    lines = main_text.splitlines()
    anchor_idx = next(i for i, ln in enumerate(lines) if MAIN_ANCHOR in ln)
    # Inserir ANTES do decorador @app.patch("/environments/{env_id}/limits")
    # para nunca separar o decorador da função update_environment_limits.
    insert_at = anchor_idx

    block_lines = [ln for ln in main_block.strip("\n").splitlines()]
    new_lines = lines[:insert_at] + [""] + block_lines + [""] + lines[insert_at:]
    patched = "\n".join(new_lines) + "\n"

    if patched.count(MAIN_MARKER_BEGIN) != 1 or patched.count(MAIN_MARKER_END) != 1:
        raise SystemExit("Falha ao inserir marcador único em main.py")

    return patched


def insert_runner(runner_text: str) -> str:
    if RUNNER_MARKER_BEGIN in runner_text or RUNNER_MARKER_END in runner_text:
        raise SystemExit("Marcador de patch de energia já existe em runner.py; abortando para evitar duplicidade.")

    ensure_anchor_once(runner_text, RUNNER_ANCHOR, "runner.py")

    lines = runner_text.splitlines()
    anchor_idx = next(i for i, ln in enumerate(lines) if RUNNER_ANCHOR in ln)
    insert_at = find_next_decorator_or_def(lines, anchor_idx)

    block_lines = [ln for ln in runner_block.strip("\n").splitlines()]
    new_lines = lines[:insert_at] + [""] + block_lines + [""] + lines[insert_at:]
    patched = "\n".join(new_lines) + "\n"

    if patched.count(RUNNER_MARKER_BEGIN) != 1 or patched.count(RUNNER_MARKER_END) != 1:
        raise SystemExit("Falha ao inserir marcador único em runner.py")

    return patched

main_src = main_path.read_text(encoding="utf-8", errors="replace")
runner_src = runner_path.read_text(encoding="utf-8", errors="replace")

main_path.write_text(insert_main(main_src), encoding="utf-8")
runner_path.write_text(insert_runner(runner_src), encoding="utf-8")
PY
}

TMPDIR_CLEANUP=""
cleanup_tmpdir() {
  if [[ -n "${TMPDIR_CLEANUP:-}" && -d "${TMPDIR_CLEANUP}" ]]; then
    rm -rf "${TMPDIR_CLEANUP}"
  fi
}

main() {
  parse_args "$@"
  validate_inputs
  log "Diretório app alvo: $APP_DIR"

  if (( DO_ROLLBACK == 1 )); then
    do_rollback
    exit 0
  fi

  TMPDIR_CLEANUP="$(mktemp -d)"
  trap cleanup_tmpdir EXIT

  apply_patch_in_tmp "$TMPDIR_CLEANUP"

  log "Diff planejado para main.py:"
  diff -u "$MAIN_PY" "$TMPDIR_CLEANUP/main.py" || true

  log "Diff planejado para runner.py:"
  diff -u "$RUNNER_PY" "$TMPDIR_CLEANUP/runner.py" || true

  if [[ "$MODE" != "apply" ]]; then
    log "Modo dry-run concluído. Nenhuma alteração foi escrita."
    exit 0
  fi

  local backup_dir
  backup_dir="$(create_backup)"

  log "Aplicando patch em main.py e runner.py"
  cp -f "$TMPDIR_CLEANUP/main.py" "$MAIN_PY"
  cp -f "$TMPDIR_CLEANUP/runner.py" "$RUNNER_PY"

  log "Executando py_compile"
  if ! python3 -m py_compile "$MAIN_PY" "$RUNNER_PY"; then
    log "py_compile falhou. Restaurando backup automaticamente: $backup_dir"
    cp -f "$backup_dir/main.py" "$MAIN_PY"
    cp -f "$backup_dir/runner.py" "$RUNNER_PY"
    python3 -m py_compile "$MAIN_PY" "$RUNNER_PY" || true
    fail "Patch revertido após falha de compilação."
  fi

  log "Patch aplicado com sucesso e py_compile OK."
}

main "$@"
