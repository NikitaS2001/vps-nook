"""Tagged deployments must validate the backend before host mutation."""
from pathlib import Path
import subprocess

import pytest
import yaml

pytestmark = pytest.mark.quick


@pytest.mark.parametrize("tags", ["hardening,orchestration", "packages,compose", "hardening", "compose"])
def test_awg_boot_guard_is_listed_before_tagged_role_tasks(source_root, tmp_path, tags):
    site = source_root / "site.yml"
    plays = yaml.safe_load(site.read_text())
    guard = next(task for task in plays[0]["pre_tasks"] if "ansible.builtin.script" in task)
    inventory = tmp_path / "inventory.ini"
    inventory.write_text("[vps]\ntag-fixture ansible_connection=local\n")
    result = subprocess.run(["ansible-playbook", str(site), "-i", str(inventory),
                             "--list-tasks", "--tags", tags], cwd=source_root,
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, "Ansible tagged task listing failed"
    assert guard["name"] in result.stdout
    if "vps_hardening :" in result.stdout:
        assert result.stdout.index(guard["name"]) < result.stdout.index("vps_hardening :")


@pytest.mark.parametrize(
    ("backend_flag", "guard_exit", "runs_guard", "runs_next"),
    [
        (True, 0, True, True),
        (True, 37, True, False),
        ("true", 0, True, True),
        (False, 0, False, True),
        ("y", 0, False, False),
    ],
)
def test_awg_guard_runs_from_spaced_checkout(
    source_root: Path, tmp_path: Path, backend_flag: bool | str,
    guard_exit: int, runs_guard: bool, runs_next: bool,
) -> None:
    pre_tasks = yaml.safe_load((source_root / "site.yml").read_text())[0]["pre_tasks"]
    checkout = tmp_path / "controller checkout"
    helper = checkout / "roles/vps_orchestration/files/awg_module.py"
    helper.parent.mkdir(parents=True)
    guard_marker = tmp_path / "guard-ran"
    next_marker = tmp_path / "next-phase-ran"
    helper.write_text(
        "#!/usr/bin/env python3\n"
        "import pathlib\n"
        "import sys\n"
        "assert sys.argv[1:] == ['pre-hardening']\n"
        f"pathlib.Path({str(guard_marker)!r}).write_text('guard ran\\n')\n"
        f"sys.exit({guard_exit})\n"
    )
    helper.chmod(0o700)
    playbook = checkout / "site.yml"
    playbook.write_text(yaml.safe_dump([{
        "name": "Spaced checkout guard sandbox",
        "hosts": "localhost",
        "connection": "local",
        "gather_facts": False,
        "become": False,
        "vars": {"wg_amnezia_enabled": backend_flag},
        "pre_tasks": pre_tasks,
        "tasks": [{
            "name": "Sandbox | Record next phase",
            "ansible.builtin.copy": {
                "content": "next phase ran\n",
                "dest": str(next_marker),
                "mode": "0600",
            },
            "tags": ["always"],
        }],
    }], explicit_start=True, sort_keys=False))
    result = subprocess.run(
        ["ansible-playbook", str(playbook), "-i", "localhost,", "--tags", "compose"],
        cwd=checkout, capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == (0 if runs_next else 2), result.stdout + result.stderr
    assert guard_marker.exists() is runs_guard
    assert next_marker.exists() is runs_next


@pytest.mark.parametrize("amnezia", [True, False], ids=["awg-refusal", "stock-wg"])
def test_netfilter_package_and_modules_require_awg_dependency_authentication(
    source_root: Path, tmp_path: Path, amnezia: bool,
) -> None:
    source_tasks = source_root / "roles/vps_orchestration/tasks"
    # Replace host effects while keeping real conditions, tags, and dynamic includes.
    for name in ("netfilter_modules.yml", "amneziawg_prepare.yml"):
        tasks = yaml.safe_load((source_tasks / name).read_text())
        for task in tasks:
            if "ansible.builtin.include_tasks" in task:
                continue
            action = next(key for key in task if key.startswith(("ansible.builtin.", "community.general.")))
            arguments = task.pop(action)
            for key in ("changed_when", "register", "loop"):
                task.pop(key, None)
            if action == "ansible.builtin.command" and arguments["argv"][-1] == "dependencies":
                task["ansible.builtin.fail"] = {"msg": "fixture refuses unauthenticated dependencies"}
            elif action in ("ansible.builtin.apt", "community.general.modprobe"):
                marker = "host-kmod" if action == "ansible.builtin.apt" else "module-loaded"
                task["ansible.builtin.copy"] = {
                    "dest": str(tmp_path / marker), "content": "host action\n", "mode": "0600",
                }
            else:
                task["ansible.builtin.debug"] = {"msg": "host effect adapted"}
        (tmp_path / name).write_text(yaml.safe_dump(tasks, explicit_start=True))

    play = tmp_path / "play.yml"
    play.write_text(yaml.safe_dump([{
        "hosts": "localhost",
        "connection": "local",
        "gather_facts": False,
        "vars": {"wg_amnezia_enabled": amnezia},
        "tasks": [{"ansible.builtin.import_tasks": "netfilter_modules.yml"}],
    }], explicit_start=True))
    result = subprocess.run(
        ["ansible-playbook", str(play), "-i", "localhost,", "--tags", "docker"],
        cwd=tmp_path, capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == (2 if amnezia else 0), result.stdout + result.stderr
    if amnezia:
        assert "fixture refuses unauthenticated dependencies" in result.stdout
    assert (tmp_path / "host-kmod").exists() is not amnezia
    assert (tmp_path / "module-loaded").exists() is not amnezia
