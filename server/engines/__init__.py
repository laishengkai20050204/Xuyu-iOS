"""极简内部智能体接口（submit / query / stop）。

后端与具体智能体引擎之间完全单向解耦：
- 零回调、零 RunContext、零 SQLite/HTTP 依赖；
- 输入只传纯数据 AgentInput（user_id、tools_mode、独立 cwd、文本、本地文件路径、
  工作区目录、历史上下文、交互式 Artifact 增量状态变更与快照）；
- 输出只靠引擎维护内存快照 AgentSnapshot（有序 trace + artifacts + cards + content + stats）；
- 后端只需调用：
    1. task_id = await engine.submit(inp)
    2. snap = engine.query(task_id)
    3. await engine.stop(task_id)
"""
from __future__ import annotations

from dataclasses import dataclass, field


@dataclass
class InputFile:
    name: str
    path: str
    mime: str
    size: int
    meta: dict = field(default_factory=dict)


@dataclass
class ArtifactRef:
    path: str
    title: str = ""
    kind: str | None = None
    mode: str = ""                 # static / synced / prompt（空则按类型默认：html->synced，其余->static）
    scope: str = "session"         # session（随对话存在）| account（常驻账号工作台，删对话不丢）
    artifact_id: str = ""          # 选填：填已有账号工件 ID 时原地升级文件并保留全部 state
    description: str = ""
    icon: str = ""
    submit_label: str = ""
    initial_state: dict = field(default_factory=dict)


@dataclass
class AgentInput:
    session_key: str
    title: str
    text: str
    model: str
    user_id: str = "admin"
    tools_mode: str = "full"       # full（完整宿主机能力）| safe（受限模式：仅联网/工作区/产物/表单/独立记忆）
    execution_mode: str = "cloud"  # cloud（云端服务器执行）| local（用户本地 Windows 电脑执行）
    local_cwd: str = ""            # 可选的本地电脑默认工作目录
    cwd: str = ""
    files: list[InputFile] = field(default_factory=list)
    workspace_dir: str = ""
    inbox_dir: str = ""
    outbox_dir: str = ""
    scratch_dir: str = ""
    account_artifacts_dir: str = ""
    user_skills_dir: str = ""
    disabled_skills: list[str] = field(default_factory=list)
    system_prompt: str = ""
    effort: str = ""
    client_device: str = ""        # phone / pad / desktop（由客户端上报，指导回复与工件适配对应屏幕）
    memory_path: str = ""
    memory_context: str = ""
    memory_enabled: bool = True
    memory_auto_save: bool = True
    memory_read_only: bool = False
    asst_ord: int = 0
    history: list[dict] = field(default_factory=list)
    prior_state: dict = field(default_factory=dict)
    artifact_updates: list[dict] = field(default_factory=list)
    artifacts_state: dict[str, dict] = field(default_factory=dict)
    account_artifacts_catalog: list[dict] = field(default_factory=list)
    custom_mcp_servers: dict[str, dict] = field(default_factory=dict)
    voice_mode: bool = False


@dataclass
class AgentSnapshot:
    task_id: str
    status: str = "queued"          # queued / running / done / stopped / error
    rev: int = 1
    progress: str = ""
    trace: list[dict] = field(default_factory=list)
    content: str = ""
    stream_text: str = ""
    artifacts: list[ArtifactRef] = field(default_factory=list)
    cards: list[dict] = field(default_factory=list)
    stats: dict = field(default_factory=dict)
    error: str | None = None
    state_update: dict | None = None
    started_at: float | None = None
    finished_at: float | None = None

    @property
    def is_terminal(self) -> bool:
        return self.status in ("done", "stopped", "error")

    def clone(self) -> AgentSnapshot:
        return AgentSnapshot(
            task_id=self.task_id,
            status=self.status,
            rev=self.rev,
            progress=self.progress,
            trace=[dict(item) for item in self.trace],
            content=self.content,
            stream_text=self.stream_text,
            artifacts=list(self.artifacts),
            cards=[dict(c) for c in self.cards],
            stats=dict(self.stats),
            error=self.error,
            state_update=dict(self.state_update) if self.state_update is not None else None,
            started_at=self.started_at,
            finished_at=self.finished_at,
        )


class AgentEngine:
    id: str = "base"

    def handles(self, model: str, tools_mode: str = "full") -> bool:
        raise NotImplementedError

    def model_choices(self, tools_mode: str = "full") -> list[dict]:
        return []

    async def submit(self, inp: AgentInput) -> str:
        raise NotImplementedError

    def query(self, task_id: str) -> AgentSnapshot | None:
        raise NotImplementedError

    async def stop(self, task_id: str) -> None:
        pass

    async def steer(self, task_id: str, text: str, files: list[InputFile] | None = None) -> bool:
        """在不打断当前运行的前提下，将补充消息注入正在执行的轮次（默认不支持）。"""
        return False

    def release(self, task_id: str) -> None:
        pass


def is_openai_model(model: str) -> bool:
    """判断模型 ID 是否属于 OpenAI（GPT / o 系列），用于自动分流到 Codex SDK。"""
    s = (model or "").strip().lower()
    for pfx in ("codex-agent/", "openai-agent/", "claude-agent/"):
        if s.startswith(pfx):
            s = s[len(pfx):]
            break
    if not s:
        return False
    return (
        s.startswith("gpt-")
        or s.startswith("chatgpt-")
        or s.startswith(("o1-", "o3-", "o4-"))
        or s in ("o1", "o3", "o4")
    )


def build_agents(inspector=None) -> list[AgentEngine]:
    from .claude_sdk import ClaudeSDKAgent
    from .codex_sdk import CodexSDKEngine
    return [
        CodexSDKEngine(inspector=inspector),
        ClaudeSDKAgent(inspector=inspector),
    ]
