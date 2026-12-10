"""Harbor installed-agent adapter for AgentCore (`metacodes-runner`) and metacodes CLI.

Load it with ``harbor run --agent-import-path
bench.harbor.metacodes_agent:MetacodesAgent`` from the repository root
(``PYTHONPATH=.``); README.md in this directory has the full command.

One trial:

1. ``install`` uploads a Linux bundle (``bin/metacodes-runner``, TinyKG,
   ripgrep, both Lean kernels) to ``/opt/metacodes`` and checks that
   ``metacodes-runner --version --json`` runs there, so a glibc the task
   image lacks fails at install, not as a silent zero-reward trial.
2. ``run`` uploads the instruction and runs metacodes-runner headless with its own
   ``--state-dir``; see ``command.run_command`` for the script. With the
   ``teamwork`` feature it runs the task through ``metacodes-runner teamwork run``
   instead (``command.teamwork_run_command``), with a dollar cap by the task's
   difficulty, and a run that never dispatched work fails the trial.
3. ``populate_context_post_run`` turns the NDJSON output and the session
   transcript into an ATIF trajectory and fills Harbor's token and cost
   counters.

Credentials are not handled here: pass the provider key with Harbor's
``--ae NAME=value`` (e.g. ``--ae DEEPSEEK_API_KEY=$DEEPSEEK_API_KEY``), which
Harbor forwards to the agent's commands and redacts from its logs. The Bench
workbench passes only a run-scoped placeholder this way and routes the agent
through its credential relay (``metrics_proxy``), which holds the real key.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import shlex
import tempfile
import uuid
from pathlib import Path
from typing import Any, Optional

from harbor.agents.capabilities import AgentCapabilities
from harbor.agents.installed.base import BaseInstalledAgent, with_prompt_template
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext
from harbor.models.trajectories import (
    Agent,
    FinalMetrics,
    Observation,
    ObservationResult,
    Step,
    ToolCall,
    Trajectory,
)
from harbor.trial.queue import TrialQueue

from bench.harbor import command as cmd
from bench.harbor import live_concurrency
from bench.harbor.profiling import GATEWAY_CA, TRUST_BUNDLE, routed_config

# Set instead of `--ak bundle=...` when every trial of a job uses one bundle.
BUNDLE_ENV = "METACODES_HARBOR_BUNDLE"
EXECUTABLE_ENV = "METACODES_HARBOR_EXECUTABLE"

live_concurrency.install(TrialQueue)


class TeamworkNotEngaged(RuntimeError):
    """A teamwork trial whose run never dispatched work: it measures the
    environment, not teamwork, so the trial is invalid."""


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


async def ensure_ca_bundle(agent: BaseInstalledAgent, environment: BaseEnvironment) -> None:
    """Install the system CA bundle when the image has none.

    Without one every provider request fails with TlsInitializationFailed;
    agents installed with curl get the same package as a dependency.
    """
    check = await environment.exec(command=cmd.ca_bundle_check(), user="root")
    if check.return_code == 0:
        return
    manager = await agent._get_system_package_manager(environment)
    install = cmd.CA_PACKAGE_INSTALL.get(manager or "")
    if install is None:
        raise RuntimeError(
            "the task image has no CA bundle metacodes can read and no "
            "supported package manager to install one"
        )
    await agent.exec_as_root(environment, command=f"{install} && ({cmd.ca_bundle_check()})")


async def trust_relay(agent: BaseInstalledAgent, environment: BaseEnvironment, ca: Path) -> None:
    destination = "/tmp/metacodes-bench-relay-ca.pem"
    await environment.upload_file(ca, destination)
    await agent.exec_as_root(environment, command=cmd.trust_relay_ca(destination, TRUST_BUNDLE, present=(GATEWAY_CA,)))


class MetacodesAgent(BaseInstalledAgent):
    """Run a metacodes Linux release bundle as a Harbor installed agent."""

    # mcp_servers: tasks such as GAIA2 (CLI mode) expose their tools through MCP
    # servers, which the run config below forwards; Harbor refuses such tasks
    # unless the agent declares it.
    capabilities = AgentCapabilities(atif=True, native_config=True, mcp_servers=True)

    def __init__(
        self,
        logs_dir: Path,
        *args: Any,
        bundle: Optional[str] = None,
        executable: Optional[str] = None,
        reasoning_effort: Optional[str] = None,
        max_tokens: Optional[Any] = None,
        disallowed_tools: Optional[str] = None,
        metrics_proxy: Optional[str] = None,
        metrics_ca: Optional[str] = None,
        account_gateway: Optional[str] = None,
        features: Optional[str] = None,
        model_price: Optional[Any] = None,
        **kwargs: Any,
    ):
        bundle_path = bundle or os.environ.get(BUNDLE_ENV)
        if not bundle_path:
            raise ValueError(
                "metacodes needs a Linux release bundle: pass --ak bundle=<dir> "
                f"or set {BUNDLE_ENV}"
            )
        self._bundle = Path(bundle_path).expanduser().resolve()
        self._executable = cmd.checked_executable(
            executable or os.environ.get(EXECUTABLE_ENV) or cmd.DEFAULT_EXECUTABLE
        )
        self._binary = cmd.remote_binary(self._executable)
        manifest = cmd.check_bundle(self._bundle, self._executable)
        self._bundle_version = cmd.bundle_version(manifest) or ""
        self._binary_sha256 = _sha256(self._bundle / "bin" / self._executable)
        self._reasoning_effort = reasoning_effort
        self._max_tokens = int(max_tokens) if max_tokens is not None else None
        self._metrics_proxy = metrics_proxy
        self._metrics_ca = Path(metrics_ca) if metrics_ca else None
        self._account_gateway = account_gateway
        self._disallowed_tools = (
            cmd.DEFAULT_DISALLOWED_TOOLS
            if disallowed_tools is None
            else str(disallowed_tools)
        )
        super().__init__(logs_dir, *args, **kwargs)
        # Validate the model and flags now: a bad value fails the job before
        # any container starts.
        self._provider, self._model = cmd.split_model(self.model_name)
        self._model_prices = cmd.model_prices_config(self._model, model_price)
        chosen = cmd.checked_features(name for name in (features or "").split(",") if name)
        self._teamwork = cmd.TEAMWORK in chosen
        if self._teamwork:
            self._flags = cmd.teamwork_flags(provider=self._provider, model=self._model,
                                             reasoning_effort=self._reasoning_effort)
        else:
            self._flags = cmd.metacodes_flags(
                provider=self._provider,
                model=self._model,
                disallowed_tools=self._disallowed_tools,
                reasoning_effort=self._reasoning_effort,
                max_tokens=self._max_tokens,
                features=chosen,
            )

    @staticmethod
    def name() -> str:
        return "metacodes"

    def get_version_command(self) -> Optional[str]:
        return f"{shlex.quote(self._binary)} --version --json"

    def parse_version(self, stdout: str) -> str:
        for line in reversed(stdout.strip().splitlines()):
            try:
                document = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(document, dict) and isinstance(document.get("version"), str):
                return document["version"]
        return stdout.strip()

    async def install(self, environment: BaseEnvironment) -> None:
        remote = shlex.quote(cmd.REMOTE_BUNDLE)
        await self.exec_as_root(environment, command=f"rm -rf {remote} && mkdir -p {remote}")
        await environment.upload_dir(self._bundle, cmd.REMOTE_BUNDLE)
        present_optional = tuple(
            rel for rel in cmd.OPTIONAL_BUNDLE_EXECUTABLES if (self._bundle / rel).is_file()
        )
        executables = " ".join(
            shlex.quote(f"{cmd.REMOTE_BUNDLE}/{rel}")
            for rel in cmd.bundle_executables(self._executable) + present_optional
        )
        binary = shlex.quote(self._binary)
        await self.exec_as_root(
            environment,
            command=(
                f"chmod -R a+rX {remote} && chmod 0755 {executables} && "
                f'test "$(sha256sum {binary} | cut -d" " -f1)" = {self._binary_sha256}'
            ),
        )
        # Fails here, with metacodes' own loader message, when the task image's
        # glibc is older than the bundle needs.
        result = await self.exec_as_agent(environment, command=self.get_version_command())
        self._version = self.parse_version(result.stdout or "") or self._bundle_version
        await ensure_ca_bundle(self, environment)
        if self._metrics_ca:
            # Trust the job-local relay CA in this disposable task image.
            # Its private key stays on the execution host. Native TLS and
            # endpoint-policy checks remain enabled.
            await trust_relay(self, environment, self._metrics_ca)
        if self._teamwork:
            await self._ensure_teamwork_tools(environment)

    async def _ensure_teamwork_tools(self, environment: BaseEnvironment) -> None:
        """Install git and bubblewrap when the image lacks them."""
        check = await environment.exec(command=cmd.TEAMWORK_TOOLS_CHECK, user="root")
        if check.return_code == 0:
            return
        manager = await self._get_system_package_manager(environment)
        install = cmd.TEAMWORK_PACKAGE_INSTALL.get(manager or "")
        if install is None:
            raise RuntimeError("teamwork needs git and bubblewrap, and the task image has no supported package manager")
        await self.exec_as_root(environment, command=f"{install} && {cmd.TEAMWORK_TOOLS_CHECK}")

    @with_prompt_template
    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        trial = uuid.uuid4().hex
        remote_instruction = f"/tmp/metacodes-instruction-{trial}.md"
        remote_config: Optional[str] = None
        trial_name = self.logs_dir.parent.name
        flags = list(self._flags)
        if self._account_gateway and self._provider == "metask" and not self._metrics_proxy:
            flags += ["--base-url", self._account_gateway]
        if self._metrics_proxy and self._provider in (None, "metask", "anthropic"):
            endpoint = self._metrics_proxy.rstrip("/") + "/" + trial_name
            # Named profiles append their own protocol suffix. Only the
            # historical model-only path takes an absolute request URL.
            if self._provider is None:
                endpoint += "/v1/messages"
            flags += ["--base-url", endpoint]
        with tempfile.TemporaryDirectory(prefix="metacodes-harbor-") as scratch:
            local_instruction = Path(scratch) / "instruction.md"
            local_instruction.write_text(instruction, encoding="utf-8")
            await environment.upload_file(local_instruction, remote_instruction)
            config = self.config_source
            servers = cmd.mcp_servers_config(self.mcp_servers)
            if config is not None or servers or self._model_prices:
                local_config = Path(scratch) / "config.json"
                document = {} if config is None else (
                    config if isinstance(config, dict) else json.loads(Path(config).read_text(encoding="utf-8")))
                if self._metrics_proxy and config is not None:
                    document = routed_config(document, self._provider, self._metrics_proxy, trial_name)
                if servers:
                    # The task's own MCP servers (GAIA2 CLI's ARE sidecar).
                    document = {**document, "mcpServers": {**(document.get("mcpServers") or {}), **servers}}
                if self._model_prices:
                    document = {**document, "model_prices": {**(document.get("model_prices") or {}), **self._model_prices}}
                local_config.write_text(json.dumps(document), encoding="utf-8")
                remote_config = f"/tmp/metacodes-config-{trial}.json"
                await environment.upload_file(local_config, remote_config)
        readable = [remote_instruction] + ([remote_config] if remote_config else [])
        await self.exec_as_root(
            environment,
            command=f"chmod 0444 {' '.join(shlex.quote(p) for p in readable)}",
        )
        if self._teamwork:
            script = cmd.teamwork_run_command(
                state_dir=f"/tmp/metacodes-state-{trial}",
                instruction_path=remote_instruction,
                run_id=trial,
                budget_usd=cmd.teamwork_budget(cmd.task_difficulty(self.logs_dir.parent)),
                flags=flags,
                config_path=remote_config,
                mcp_servers=list(servers),
                binary=self._binary,
            )
        else:
            script = cmd.run_command(
                state_dir=f"/tmp/metacodes-state-{trial}",
                instruction_path=remote_instruction,
                flags=flags,
                config_path=remote_config,
                binary=self._binary,
            )
        try:
            await self.exec_as_agent(environment, command=f"bash -c {shlex.quote(script)}")
        finally:
            if self._teamwork:
                with contextlib.suppress(Exception):
                    await environment.exec(
                        command=cmd.teamwork_keep_run_command(state_dir=f"/tmp/metacodes-state-{trial}", run_id=trial),
                        user="root", timeout_sec=120)
        if self._teamwork:
            status = await environment.exec(
                command=f"cat {shlex.quote(cmd.REMOTE_LOGS + '/' + cmd.TEAMWORK_STATUS_FILENAME)}", user="root")
            problem = cmd.teamwork_problem(cmd.parse_teamwork_status(status.stdout or ""))
            if problem:
                raise TeamworkNotEngaged(problem)

    def populate_context_post_run(self, context: AgentContext) -> None:
        trace = cmd.teamwork_trace(self.logs_dir) if self._teamwork else cmd.load_trace(self.logs_dir)
        trajectory = self._trajectory(trace)
        (self.logs_dir / "trajectory.json").write_text(
            json.dumps(trajectory.to_json_dict(), indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        metrics = trajectory.final_metrics
        context.n_input_tokens = metrics.total_prompt_tokens or 0
        context.n_output_tokens = metrics.total_completion_tokens or 0
        context.n_cache_tokens = metrics.total_cached_tokens or 0
        context.cost_usd = metrics.total_cost_usd

    def _trajectory(self, trace: dict) -> Trajectory:
        steps = []
        for row in trace["steps"]:
            calls = [ToolCall(**call) for call in row["tool_calls"]] or None
            results = [ObservationResult(**item) for item in row["observations"]]
            steps.append(
                Step(
                    step_id=row["step_id"],
                    source=row["source"],
                    model_name=self.model_name if row["source"] == "agent" else None,
                    message=row["message"],
                    reasoning_content=row["reasoning_content"],
                    tool_calls=calls,
                    observation=Observation(results=results) if results else None,
                    extra=row["extra"] or None,
                )
            )
        fields = cmd.final_metrics_fields(trace["result"])
        return Trajectory(
            session_id=self.logs_dir.parent.name or None,
            agent=Agent(
                name=self.name(),
                version=self._version or self._bundle_version or "unknown",
                model_name=self.model_name,
            ),
            steps=steps,
            final_metrics=FinalMetrics(total_steps=len(steps), **fields),
        )
