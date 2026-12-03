from __future__ import annotations

import shlex
from pathlib import Path
from typing import Any, Dict

from harbor.environments.base import BaseEnvironment

from workbuddy_bench.agents._agent_user import ensure_agent_user

UNUSED_KWARGS = ("model_params", "settings_preset", "models_preset", "context_window",
                 "context_compact_pct", "instance_id")


def proxy_connection(name: str, logs_dir: Path, kwargs: Dict[str, Any]) -> Dict[str, str]:
    connection = kwargs.pop("connection", None) or {}
    for unused in UNUSED_KWARGS:
        kwargs.pop(unused, None)
    proxy_url = str(connection.get("proxy_url") or "")
    route = str(connection.get("model_route") or "")
    if connection.get("mode") != "local_proxy" or not proxy_url or not route:
        raise ValueError(f"{name} runs only through the WorkBuddy local proxy")
    logs = Path(logs_dir)
    trial = logs.parent.name if logs.name == "agent" else ""
    return {"base_url": proxy_url.rstrip("/") + "/v1", "route": route,
            "token": f"{trial}::{route}" if trial else route}


async def link_mounted(agent, environment: BaseEnvironment, mount_path: str, command: str) -> None:
    launcher = shlex.quote(f"{mount_path.rstrip('/')}/bin/{command}")
    await agent.exec_as_root(
        environment,
        command=f"test -x {launcher} && ln -sf {launcher} /usr/local/bin/{command} && {command} --version",
    )
    await ensure_agent_user(agent, environment)
