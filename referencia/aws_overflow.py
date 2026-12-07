#!/usr/bin/env python3
"""CLI de overflow AWS do Projeto Blackwall.

Opera o stack Terraform em /opt/blackwall/aws com validação de sessão AWS Academy
antes de qualquer ação.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Tuple

EXIT_OK = 0
EXIT_CRED_INVALIDA = 2
EXIT_TERRAFORM_FALHA = 3
EXIT_ESTADO_INCONSISTENTE = 4

DEFAULT_TERRAFORM_DIR = os.environ.get("AWS_OVERFLOW_TERRAFORM_DIR", "/opt/blackwall/aws")
DEFAULT_STATE_DIR = os.environ.get("AWS_OVERFLOW_STATE_DIR", "/opt/blackwall/aws/state")

EXPECTED_OUTPUTS = [
    "node_ips",
    "private_ips",
    "instance_ids",
    "security_group_id",
    "vpc_id",
    "subnet_id",
    "ssh_user",
    "provider",
    "region",
]


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def run_cmd(
    cmd: List[str],
    *,
    cwd: str | None = None,
    timeout: int = 120,
    check: bool = False,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=cwd,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=check,
    )


def validate_aws_session() -> None:
    """Valida se a sessão AWS Academy está ativa."""
    try:
        proc = run_cmd(["aws", "sts", "get-caller-identity"], timeout=15)
    except FileNotFoundError:
        print("Erro: CLI da AWS (aws) não encontrada no PATH.", file=sys.stderr)
        raise SystemExit(EXIT_CRED_INVALIDA)
    except subprocess.TimeoutExpired:
        print(
            "Erro: timeout ao validar sessão AWS. Verifique conectividade e credenciais do AWS Academy.",
            file=sys.stderr,
        )
        raise SystemExit(EXIT_CRED_INVALIDA)

    if proc.returncode != 0:
        print(
            "Erro: credenciais AWS inválidas ou expiradas. No AWS Academy, clique em Start Lab, "
            "atualize ~/.aws/credentials e tente novamente.",
            file=sys.stderr,
        )
        stderr = (proc.stderr or "").strip()
        if stderr:
            print(f"Detalhe técnico (sem segredos): {stderr}", file=sys.stderr)
        raise SystemExit(EXIT_CRED_INVALIDA)


def ensure_dirs(terraform_dir: str, state_dir: str) -> None:
    if not Path(terraform_dir).is_dir():
        print(f"Erro: diretório Terraform não encontrado: {terraform_dir}", file=sys.stderr)
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)
    Path(state_dir).mkdir(parents=True, exist_ok=True)


def state_file_for(state_dir: str, env_id: str) -> Path:
    return Path(state_dir) / f"{env_id}.json"


def load_state(path: Path) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as f:
        return json.load(f)


def write_state(path: Path, state: Dict[str, Any]) -> None:
    with path.open("w", encoding="utf-8") as f:
        json.dump(state, f, indent=2, ensure_ascii=False)
        f.write("\n")


def terraform_var_flags(env_id: str, nodes: int | None, region: str | None) -> List[str]:
    flags = [f"-var=env_id={env_id}"]
    if nodes is not None:
        flags.append(f"-var=node_count={nodes}")
    if region:
        flags.append(f"-var=aws_region={region}")
    return flags


def run_terraform(terraform_dir: str, args: List[str], timeout: int = 900) -> subprocess.CompletedProcess[str]:
    try:
        proc = run_cmd(["terraform", *args], cwd=terraform_dir, timeout=timeout)
    except FileNotFoundError:
        print("Erro: terraform não encontrado no PATH.", file=sys.stderr)
        raise SystemExit(EXIT_TERRAFORM_FALHA)
    except subprocess.TimeoutExpired:
        print("Erro: timeout executando Terraform.", file=sys.stderr)
        raise SystemExit(EXIT_TERRAFORM_FALHA)

    if proc.returncode != 0:
        print("Erro: falha na execução do Terraform.", file=sys.stderr)
        if proc.stdout:
            print(proc.stdout.strip(), file=sys.stderr)
        if proc.stderr:
            print(proc.stderr.strip(), file=sys.stderr)
        raise SystemExit(EXIT_TERRAFORM_FALHA)
    return proc


def extract_output_value(outputs: Dict[str, Any], name: str) -> Any:
    if name not in outputs or "value" not in outputs[name]:
        raise KeyError(name)
    return outputs[name]["value"]


def is_public_ipv4(ip: str) -> bool:
    try:
        parsed = ipaddress.ip_address(ip)
    except ValueError:
        return False
    return parsed.version == 4 and parsed.is_global


def parse_terraform_outputs(raw_json: str, expected_nodes: int) -> Dict[str, Any]:
    try:
        outputs = json.loads(raw_json)
    except json.JSONDecodeError as exc:
        print(f"Erro: JSON inválido em terraform output -json: {exc}", file=sys.stderr)
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)

    missing = [k for k in EXPECTED_OUTPUTS if k not in outputs]
    if missing:
        print(f"Erro: outputs ausentes no Terraform: {', '.join(missing)}", file=sys.stderr)
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)

    try:
        node_ips = extract_output_value(outputs, "node_ips")
        private_ips = extract_output_value(outputs, "private_ips")
        instance_ids = extract_output_value(outputs, "instance_ids")
        security_group_id = extract_output_value(outputs, "security_group_id")
        vpc_id = extract_output_value(outputs, "vpc_id")
        subnet_id = extract_output_value(outputs, "subnet_id")
        ssh_user = extract_output_value(outputs, "ssh_user")
        provider = extract_output_value(outputs, "provider")
        region = extract_output_value(outputs, "region")
    except KeyError as exc:
        print(f"Erro: output sem campo value: {exc}", file=sys.stderr)
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)

    if not isinstance(node_ips, list) or not isinstance(instance_ids, list):
        print("Erro: node_ips/instance_ids com formato inválido.", file=sys.stderr)
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)

    if len(node_ips) != expected_nodes or len(instance_ids) != expected_nodes:
        print(
            f"Erro: quantidade inconsistente. Esperado {expected_nodes} nós; "
            f"recebido node_ips={len(node_ips)}, instance_ids={len(instance_ids)}.",
            file=sys.stderr,
        )
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)

    invalid_public = [ip for ip in node_ips if not is_public_ipv4(str(ip))]
    if invalid_public:
        print(
            f"Erro: IP(s) público(s) inválido(s) em node_ips: {', '.join(map(str, invalid_public))}",
            file=sys.stderr,
        )
        raise SystemExit(EXIT_ESTADO_INCONSISTENTE)

    return {
        "provider": provider,
        "region": region,
        "node_ips": node_ips,
        "private_ips": private_ips,
        "instance_ids": instance_ids,
        "security_group_id": security_group_id,
        "vpc_id": vpc_id,
        "subnet_id": subnet_id,
        "ssh_user": ssh_user,
    }


def terraform_output_json(terraform_dir: str) -> str:
    proc = run_terraform(terraform_dir, ["output", "-json"], timeout=120)
    return proc.stdout


def terraform_no_changes(stdout_text: str) -> bool:
    normalized = stdout_text.lower()
    return "no changes" in normalized or "infrastructure is up-to-date" in normalized


def terraform_state_is_empty(terraform_dir: str) -> bool:
    try:
        proc = run_cmd(["terraform", "state", "list"], cwd=terraform_dir, timeout=60)
    except FileNotFoundError:
        print("Erro: terraform não encontrado no PATH.", file=sys.stderr)
        raise SystemExit(EXIT_TERRAFORM_FALHA)
    except subprocess.TimeoutExpired:
        print("Erro: timeout ao verificar terraform state list.", file=sys.stderr)
        raise SystemExit(EXIT_TERRAFORM_FALHA)

    stdout = (proc.stdout or "").strip()
    stderr = (proc.stderr or "").lower()

    if proc.returncode == 0:
        return stdout == ""

    if "no state file was found" in stderr:
        return True

    print("Erro: não foi possível confirmar estado vazio do Terraform.", file=sys.stderr)
    if proc.stderr:
        print(proc.stderr.strip(), file=sys.stderr)
    raise SystemExit(EXIT_TERRAFORM_FALHA)


def cmd_apply(args: argparse.Namespace) -> int:
    validate_aws_session()
    ensure_dirs(args.terraform_dir, args.state_dir)

    state_path = state_file_for(args.state_dir, args.env_id)
    previous_state = load_state(state_path) if state_path.exists() else None

    init_proc = run_terraform(args.terraform_dir, ["init", "-input=false"], timeout=300)
    if init_proc.stdout:
        print(init_proc.stdout.strip())

    tf_args = ["apply", "-input=false", "-auto-approve", *terraform_var_flags(args.env_id, args.nodes, args.region)]
    apply_proc = run_terraform(args.terraform_dir, tf_args, timeout=1800)

    if apply_proc.stdout:
        print(apply_proc.stdout.strip())

    expected_nodes = args.nodes if args.nodes is not None else 3
    parsed = parse_terraform_outputs(terraform_output_json(args.terraform_dir), expected_nodes)

    now = utc_now_iso()
    created_at = now
    if previous_state and isinstance(previous_state.get("created_at"), str):
        created_at = previous_state["created_at"]

    new_state = {
        "provider": parsed["provider"],
        "region": parsed["region"],
        "env_id": args.env_id,
        "node_ips": parsed["node_ips"],
        "private_ips": parsed["private_ips"],
        "instance_ids": parsed["instance_ids"],
        "security_group_id": parsed["security_group_id"],
        "vpc_id": parsed["vpc_id"],
        "subnet_id": parsed["subnet_id"],
        "ssh_user": parsed["ssh_user"],
        "created_at": created_at,
        "last_apply_at": now,
        "terraform_dir": os.path.abspath(args.terraform_dir),
    }

    write_state(state_path, new_state)

    if previous_state is not None and terraform_no_changes(apply_proc.stdout or ""):
        print(f"Sem mudanças para env_id={args.env_id}. Estado atualizado em {state_path}.")
    else:
        print(f"Apply concluído para env_id={args.env_id}. Estado salvo em {state_path}.")

    return EXIT_OK


def cmd_destroy(args: argparse.Namespace) -> int:
    validate_aws_session()
    ensure_dirs(args.terraform_dir, args.state_dir)

    tf_args = ["destroy", "-input=false", "-auto-approve", *terraform_var_flags(args.env_id, None, None)]
    destroy_proc = run_terraform(args.terraform_dir, tf_args, timeout=1800)
    if destroy_proc.stdout:
        print(destroy_proc.stdout.strip())

    if not terraform_state_is_empty(args.terraform_dir):
        print("Erro: Terraform state não ficou vazio após destroy.", file=sys.stderr)
        return EXIT_ESTADO_INCONSISTENTE

    state_path = state_file_for(args.state_dir, args.env_id)
    if state_path.exists():
        state_path.unlink()

    print(f"Destroy concluído para env_id={args.env_id}. Estado local removido.")
    return EXIT_OK


def parse_created_at_minutes(created_at: str) -> int | None:
    try:
        parsed = datetime.fromisoformat(created_at)
    except ValueError:
        return None
    now = datetime.now(timezone.utc)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    delta = now - parsed.astimezone(timezone.utc)
    return max(0, int(delta.total_seconds() // 60))


def status_line(state: Dict[str, Any]) -> str:
    env_id = state.get("env_id", "<desconhecido>")
    provider = state.get("provider", "-")
    region = state.get("region", "-")
    node_ips = state.get("node_ips", [])
    instance_ids = state.get("instance_ids", [])
    idade = parse_created_at_minutes(str(state.get("created_at", "")))
    idade_txt = f"{idade} min" if idade is not None else "desconhecida"
    return (
        f"env_id={env_id} | provider={provider} | region={region} | "
        f"ips={node_ips} | instance_ids={instance_ids} | idade={idade_txt}"
    )


def cmd_status(args: argparse.Namespace) -> int:
    state_dir = Path(args.state_dir)
    if not state_dir.exists():
        print("Nenhum estado encontrado.")
        return EXIT_OK

    if args.env_id:
        path = state_file_for(args.state_dir, args.env_id)
        if not path.exists():
            print(f"Nenhum estado encontrado para env_id={args.env_id}.")
            return EXIT_OK
        state = load_state(path)
        print(status_line(state))
        return EXIT_OK

    files = sorted(state_dir.glob("*.json"))
    if not files:
        print("Nenhum estado encontrado.")
        return EXIT_OK

    for file_path in files:
        try:
            state = load_state(file_path)
            print(status_line(state))
        except Exception as exc:  # noqa: BLE001
            print(f"Aviso: falha ao ler {file_path.name}: {exc}", file=sys.stderr)
    return EXIT_OK


def cmd_outputs(args: argparse.Namespace) -> int:
    path = state_file_for(args.state_dir, args.env_id)
    if not path.exists():
        print(f"Erro: estado não encontrado para env_id={args.env_id}.", file=sys.stderr)
        return EXIT_ESTADO_INCONSISTENTE

    state = load_state(path)
    print(json.dumps(state, indent=2, ensure_ascii=False))
    return EXIT_OK


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="aws_overflow.py",
        description="CLI para operar o overflow AWS (Terraform) do Projeto Blackwall.",
    )
    parser.add_argument(
        "--terraform-dir",
        default=DEFAULT_TERRAFORM_DIR,
        help=f"Diretório do stack Terraform (padrão: {DEFAULT_TERRAFORM_DIR})",
    )
    parser.add_argument(
        "--state-dir",
        default=DEFAULT_STATE_DIR,
        help=f"Diretório dos estados JSON por ambiente (padrão: {DEFAULT_STATE_DIR})",
    )

    subparsers = parser.add_subparsers(dest="command", required=True)

    p_apply = subparsers.add_parser("apply", help="Aplica o stack Terraform para um ambiente.")
    p_apply.add_argument("--env-id", required=True, help="Identificador do ambiente.")
    p_apply.add_argument("--nodes", type=int, default=None, help="Quantidade de nós (opcional).")
    p_apply.add_argument("--region", default=None, help="Região AWS (opcional).")
    p_apply.set_defaults(func=cmd_apply)

    p_destroy = subparsers.add_parser("destroy", help="Destrói o stack Terraform de um ambiente.")
    p_destroy.add_argument("--env-id", required=True, help="Identificador do ambiente.")
    p_destroy.set_defaults(func=cmd_destroy)

    p_status = subparsers.add_parser("status", help="Lista estado(s) local(is) de ambiente.")
    p_status.add_argument("--env-id", default=None, help="Filtra por ambiente.")
    p_status.set_defaults(func=cmd_status)

    p_outputs = subparsers.add_parser("outputs", help="Imprime o JSON salvo de um ambiente.")
    p_outputs.add_argument("--env-id", required=True, help="Identificador do ambiente.")
    p_outputs.set_defaults(func=cmd_outputs)

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()

    if getattr(args, "nodes", None) is not None and args.nodes <= 0:
        print("Erro: --nodes deve ser maior que zero.", file=sys.stderr)
        return EXIT_ESTADO_INCONSISTENTE

    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main())
