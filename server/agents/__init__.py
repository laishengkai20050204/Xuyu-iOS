"""智能体层（v2.1 异步整包模式）：后端只通过这里的小接口和具体智能体打交道。

一次回复的生命周期：
    后端建好 RunContext（本轮文本、附带文件列表、历史对话、工作区路径、智能体状态）
    -> await agent.run(ctx)
       期间通过 ctx.set_progress(label) 报告轻量进度，
       通过 ctx.add_artifact(...) / ctx.add_card(...) / ctx.add_step(...) 登记产物与步骤
    -> 返回 Outcome（完整最终回答、状态、统计信息）
停止：后端调用 await agent.stop(ctx)，run() 应尽快结束；超时后后端直接取消任务。
"""
from dataclasses import dataclass, field


@dataclass
class Outcome:
    status: str = "done"          # done / stopped / error
    content: str = ""
    error: str | None = None
    stats: dict = field(default_factory=dict)


class Agent:
    id = "base"
    can_reattach = False

    def handles(self, model: str) -> bool:
        raise NotImplementedError

    async def run(self, ctx) -> Outcome:
        raise NotImplementedError

    async def stop(self, ctx) -> None:
        pass


def build_agents(runtime):
    from .claude_sdk import ClaudeSDKAgent
    return [ClaudeSDKAgent(runtime)]
