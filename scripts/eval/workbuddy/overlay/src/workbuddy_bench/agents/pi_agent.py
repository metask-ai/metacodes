from __future__ import annotations

import base64
import json
import shlex
from pathlib import Path

from harbor.agents.installed.base import with_prompt_template
from harbor.agents.installed.pi import Pi
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext

from workbuddy_bench.agents._proxied_harness import link_mounted, proxy_connection

PROVIDER = "workbuddy"
CONFIG_DIR = "/tmp/workbuddy-pi-agent"


class PiAgent(Pi):
    def __init__(self, logs_dir: Path, *args, **kwargs):
        self._connection = proxy_connection("pi", logs_dir, kwargs)
        self._mount_path = str(kwargs.pop("mount_path", None) or "/opt/pi")
        self._thinking = kwargs.pop("PI_THINKING", None)
        version = kwargs.pop("PI_VERSION", None)
        super().__init__(logs_dir, *args, version=version, **kwargs)

    async def install(self, environment: BaseEnvironment) -> None:
        await link_mounted(self, environment, self._mount_path, "pi")

    def models_document(self) -> dict:
        model = {"id": self._connection["route"], "reasoning": self._thinking not in (None, "off"),
                 "compat": {"maxTokensField": "max_tokens"}}
        return {"providers": {PROVIDER: {"baseUrl": self._connection["base_url"], "apiKey": self._connection["token"],
                                         "api": "openai-completions", "models": [model]}}}

    @with_prompt_template
    async def run(self, instruction: str, environment: BaseEnvironment, context: AgentContext) -> None:
        models = base64.b64encode(json.dumps(self.models_document()).encode()).decode()
        await self.exec_as_agent(
            environment,
            command=(f"mkdir -p {CONFIG_DIR} && chmod 700 {CONFIG_DIR} && "
                     f"echo {models} | base64 -d > {CONFIG_DIR}/models.json && chmod 600 {CONFIG_DIR}/models.json"),
        )
        thinking = f"--thinking {shlex.quote(str(self._thinking))} " if self._thinking else ""
        await self.exec_as_agent(
            environment,
            command=(
                f"PI_CODING_AGENT_DIR={CONFIG_DIR} pi --print --mode json --no-session "
                f"--provider {PROVIDER} --model {shlex.quote(self._connection['route'])} {thinking}"
                f"{shlex.quote(instruction)} "
                f"2>&1 </dev/null | grep -v '\"type\":\"message_update\"' | tee /logs/agent/{self._OUTPUT_FILENAME}"
            ),
        )
