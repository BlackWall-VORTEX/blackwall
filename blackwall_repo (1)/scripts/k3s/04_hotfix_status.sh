#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Hotfix v0.9.1 — corrige HTTP 500 em POST /environments/{id}/shutdown|start|restart
#
# Causa provável: _bw_set_env_status grava "updated_at" sem checar se a coluna existe,
# e essa escrita acontece FORA do try/except — qualquer erro vira 500 sem detalhe e sem audit.
#
# O que este script faz em main.py:
#   1) _bw_set_env_status passa a detectar a coluna updated_at (PRAGMA table_info) antes de usar.
#   2) _bw_execute_power_action move a escrita de status para dentro do try/except,
#      para o erro virar 500 com detalhe + registro de auditoria.
#
# Modo padrão: --dry-run (não escreve nada).

set -Eeuo pipefail

SRC_APP_DEFAULT="/opt/blackwall/api-v08/app"
SRC_APP_BUILD="/home/ubuntu/blackwall-api-build-0.8/app"
SRC_APP=""
BACKUP_BASE="/home/ubuntu/blackwall_api_backups"
PATCH_NAME="hotfix-status"
TS="$(date +%Y%m%d-%H%M%S)"

MODE="dry-run"
DO_REBUILD=0

WORKDIR="$(mktemp -d)"
TMPDIR_CLEANUP="$WORKDIR"

cleanup_tmpdir() { rm -rf "$TMPDIR_CLEANUP" >/dev/null 2>&1 || true; }
trap cleanup_tmpdir EXIT

die() { echo "[ERRO] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }

usage() {
  cat <<'USAGE'
Uso:
  04_hotfix_status.sh --dry-run              # padrão (não escreve)
  04_hotfix_status.sh --apply                # aplica patch em main.py
  04_hotfix_status.sh --apply --rebuild      # aplica + rebuild/rollout via 03_build_rollout_v09.sh
  04_hotfix_status.sh --rollback             # restaura o backup mais recente
USAGE
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) MODE="dry-run"; shift ;;
      --apply) MODE="apply"; shift ;;
      --rebuild) DO_REBUILD=1; shift ;;
      --rollback) MODE="rollback"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Argumento inválido: $1" ;;
    esac
  done
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Comando obrigatório ausente: $1"
}

resolve_src_app() {
  if [[ -f "${SRC_APP_DEFAULT}/main.py" && -f "${SRC_APP_DEFAULT}/runner.py" ]]; then
    SRC_APP="$SRC_APP_DEFAULT"
  elif [[ -f "${SRC_APP_BUILD}/main.py" && -f "${SRC_APP_BUILD}/runner.py" ]]; then
    SRC_APP="$SRC_APP_BUILD"
  else
    die "Nenhuma fonte app válida encontrada (testado: ${SRC_APP_DEFAULT} e ${SRC_APP_BUILD})"
  fi
}

rollback_latest() {
  local latest
  latest="$(ls -1dt "$BACKUP_BASE"/${PATCH_NAME}-* 2>/dev/null | head -n1 || true)"
  [[ -n "$latest" ]] || die "Nenhum backup encontrado em $BACKUP_BASE"
  [[ -f "$latest/main.py" ]] || die "Backup inválido: $latest/main.py ausente"
  resolve_src_app
  info "Restaurando $latest/main.py -> $SRC_APP/main.py"
  cp -f "$latest/main.py" "$SRC_APP/main.py" || die "Falha ao restaurar main.py"
  python3 -m py_compile "$SRC_APP/main.py" || die "main.py restaurado com erro de sintaxe"
  info "Rollback concluído e py_compile OK."
}

write_patcher() {
  cat > "$WORKDIR/patcher.py" <<'PY'
import re
import sys

SET_STATUS_NEW = '''def _bw_set_env_status(env_id: str, new_status: str):
    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute("PRAGMA table_info(environments)")
        cols = {row[1] for row in cursor.fetchall()}
        if "updated_at" in cols:
            cursor.execute(
                "UPDATE environments SET status = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?",
                (new_status, env_id),
            )
        else:
            cursor.execute(
                "UPDATE environments SET status = ? WHERE id = ?",
                (new_status, env_id),
            )
        conn.commit()
'''

EXEC_NEW = '''def _bw_execute_power_action(env_id: str, action: str, admin_user, fail_msg: str):
    previous_status, provider, pre_status, post_status = _bw_guard_power_operation(env_id, action)
    actor_id = _bw_get_actor_id(admin_user)

    try:
        _bw_set_env_status(env_id, pre_status)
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
        try:
            _bw_set_env_status(env_id, previous_status)
        except Exception:
            pass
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
'''


def replace_func(text, name, new_body):
    pattern = re.compile(
        r"^def " + re.escape(name) + r"\(.*?(?=^def |^@app\.|^# >>>|\Z)",
        re.S | re.M,
    )
    match = pattern.search(text)
    if not match:
        return None
    return text[: match.start()] + new_body.rstrip("\n") + "\n\n\n" + text[match.end():]


def main():
    src, dst = sys.argv[1], sys.argv[2]
    with open(src, "r", encoding="utf-8") as fh:
        text = fh.read()

    if "_bw_set_env_status" not in text or "_bw_execute_power_action" not in text:
        raise SystemExit("ERRO: funções de energia não encontradas em main.py (patch v0.9 não aplicado?)")

    if 'PRAGMA table_info(environments)' in text:
        raise SystemExit("SKIP: hotfix já aplicado em main.py")

    out = replace_func(text, "_bw_set_env_status", SET_STATUS_NEW)
    if out is None:
        raise SystemExit("ERRO: não foi possível localizar _bw_set_env_status")

    out2 = replace_func(out, "_bw_execute_power_action", EXEC_NEW)
    if out2 is None:
        raise SystemExit("ERRO: não foi possível localizar _bw_execute_power_action")

    with open(dst, "w", encoding="utf-8") as fh:
        fh.write(out2)
    print("PATCH_OK")


main()
PY
}

main() {
  need_cmd python3
  need_cmd diff
  need_cmd sha256sum

  parse_args "$@"

  if [[ "$MODE" == "rollback" ]]; then
    rollback_latest
    exit 0
  fi

  resolve_src_app
  info "Fonte app detectada: $SRC_APP"
  [[ -f "$SRC_APP/main.py" ]] || die "main.py ausente em $SRC_APP"

  write_patcher

  set +e
  PATCH_OUT="$(python3 "$WORKDIR/patcher.py" "$SRC_APP/main.py" "$WORKDIR/main.py.new" 2>&1)"
  PATCH_RC=$?
  set -e

  if [[ "$PATCH_OUT" == SKIP* ]]; then
    info "Hotfix já aplicado em main.py (idempotente). Nada a fazer."
    exit 0
  fi

  if (( PATCH_RC != 0 )); then
    echo "$PATCH_OUT" >&2
    die "Falha ao gerar main.py patchado. Nenhuma escrita foi feita."
  fi

  python3 -m py_compile "$WORKDIR/main.py.new" || die "main.py patchado com erro de sintaxe; abortando sem escrita."

  echo
  info "Diff proposto:"
  diff -u "$SRC_APP/main.py" "$WORKDIR/main.py.new" || true

  if [[ "$MODE" == "dry-run" ]]; then
    echo
    info "Dry-run concluído. Nenhuma alteração foi aplicada."
    exit 0
  fi

  local bkp="${BACKUP_BASE}/${PATCH_NAME}-${TS}"
  mkdir -p "$bkp" || die "Falha ao criar diretório de backup"
  cp -f "$SRC_APP/main.py" "$bkp/main.py" || die "Falha ao copiar main.py para backup"
  ( cd "$bkp" && sha256sum main.py > SHA256SUMS ) || die "Falha ao gerar SHA256SUMS"
  info "Backup criado em: $bkp"

  cp -f "$WORKDIR/main.py.new" "$SRC_APP/main.py" || die "Falha ao gravar main.py"
  python3 -m py_compile "$SRC_APP/main.py" || {
    cp -f "$bkp/main.py" "$SRC_APP/main.py"
    die "Sintaxe inválida após gravação; backup restaurado automaticamente."
  }

  info "Hotfix aplicado com sucesso em $SRC_APP/main.py"
  info "Backup: $bkp"

  if (( DO_REBUILD == 1 )); then
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    [[ -x "$here/03_build_rollout_v09.sh" || -f "$here/03_build_rollout_v09.sh" ]] || die "03_build_rollout_v09.sh não encontrado em $here"
    info "Executando rebuild + rollout..."
    bash "$here/03_build_rollout_v09.sh" --reuse-build-dir
  else
    info "Para publicar: bash 03_build_rollout_v09.sh --reuse-build-dir"
  fi
}

main "$@"
