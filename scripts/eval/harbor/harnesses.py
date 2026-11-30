from __future__ import annotations

from pathlib import Path
from typing import Any, Dict, Mapping, Optional, Tuple

from harbor.agents.installed.claude_code import ClaudeCode
from harbor.agents.installed.codex import Codex
from harbor.agents.installed.pi import Pi
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext

from scripts.eval.harbor import command as cmd
from scripts.eval.harbor.bench.prices import compute_cost
from scripts.eval.harbor.metacodes_agent import ensure_ca_bundle, trust_relay
from scripts.eval.harbor.profiling import TRUST_BUNDLE


class RelayRouted:
    harness: str
    efforts: Dict[str, str] = {}

    def __init__(
        self,
        logs_dir: Path,
        *args: Any,
        metrics_proxy: Optional[str] = None,
        metrics_ca: Optional[str] = None,
        model_price: Optional[Any] = None,
        reasoning_effort: Optional[str] = None,
        **kwargs: Any,
    ):
        if not metrics_proxy or not metrics_ca:
            raise ValueError(f"{self.harness} runs only through the Bench relay: pass --ak metrics_proxy and metrics_ca")
        self._metrics_ca = Path(metrics_ca)
        self._model_price = cmd.model_prices_config("model", model_price)
        kwargs.pop("base_url", None)
        kwargs["extra_env"] = {**(kwargs.get("extra_env") or {}), "NODE_EXTRA_CA_CERTS": TRUST_BUNDLE}
        base_url = cmd.relay_base_url(metrics_proxy, Path(logs_dir).parent.name, self.harness)
        effort = self.efforts.get(reasoning_effort, reasoning_effort) if reasoning_effort else None
        super().__init__(logs_dir, *args, base_url=base_url, reasoning_effort=effort, skip_model_parsing=True, **kwargs)

    def _env_sources(self) -> Tuple[Mapping[str, str], ...]:
        return (self._resolved_env_vars, self._extra_env)

    async def install(self, environment: BaseEnvironment) -> None:
        await ensure_ca_bundle(self, environment)
        await trust_relay(self, environment, self._metrics_ca)
        await super().install(environment)

    def populate_context_post_run(self, context: AgentContext) -> None:
        super().populate_context_post_run(context)
        rate = self._model_price["model"] if self._model_price else None
        context.cost_usd = compute_cost(rate, context.n_input_tokens, context.n_output_tokens, context.n_cache_tokens)


class ClaudeCodeHarness(RelayRouted, ClaudeCode):
    harness = "claude-code"
    efforts = {"none": "low", "minimal": "low"}

    def _resolve_auth_env(self) -> dict[str, str]:
        env = super()._resolve_auth_env()
        env["ANTHROPIC_AUTH_TOKEN"] = env.get("ANTHROPIC_AUTH_TOKEN") or env.get("ANTHROPIC_API_KEY") or ""
        env["ANTHROPIC_API_KEY"] = ""
        return env


class CodexHarness(RelayRouted, Codex):
    harness = "codex"


class PiHarness(RelayRouted, Pi):
    harness = "pi"
    efforts = {"none": "off"}

    def __init__(self, logs_dir: Path, *args: Any, **kwargs: Any):
        super().__init__(logs_dir, *args, model_api="openai-completions", **kwargs)
