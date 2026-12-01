from __future__ import annotations

from pathlib import Path

from harbor.agents.installed.codex import Codex
from harbor.environments.base import BaseEnvironment

from workbuddy_bench.agents._proxied_harness import link_mounted, proxy_connection


class CodexAgent(Codex):
    def __init__(self, logs_dir: Path, *args, **kwargs):
        connection = proxy_connection("codex", logs_dir, kwargs)
        self._mount_path = str(kwargs.pop("mount_path", None) or "/opt/codex")
        version = kwargs.pop("CODEX_VERSION", None)
        backend_model = kwargs.pop("CODEX_MODEL", None)
        if not backend_model:
            raise ValueError("codex needs CODEX_MODEL: the proxy relays /v1/responses without rewriting the model")
        extra_env = {**(kwargs.pop("extra_env", None) or {}),
                     "OPENAI_BASE_URL": connection["base_url"], "OPENAI_API_KEY": connection["token"]}
        super().__init__(logs_dir, *args, version=version, extra_env=extra_env, **kwargs)
        self.model_name = str(backend_model)

    async def install(self, environment: BaseEnvironment) -> None:
        await link_mounted(self, environment, self._mount_path, "codex")
