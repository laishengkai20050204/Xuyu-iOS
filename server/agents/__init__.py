"""智能体层：后端只通过这里的小接口和具体的智能体打交道。

换成别的框架（比如 DeepSeek Harness）时，只需要在这个目录里加一个 Agent 子类，
在 build_agents() 里登记，后端其余部分不用动。

一次回复的生命周期：
    后端建好 RunContext（这次要回复的话、之前的对话、这个对话在该智能体下的状态）
    -> await agent.run(ctx)，期间用 ctx.emit / ctx.delta 推送过程
    -> 返回 Outcome（最终回答、状态）
停止：后端调用 await agent.stop(ctx)，run() 应尽快结束；超时后后端会直接取消 run()。

事件类型（存库后原样推给 App）：
    meta          {"text"}                     会话信息、耗时、费用等
    note          {"text"}                     排队、停止、警告等提示
    step          {"id","name","detail","input","sub"}   一次工具调用
    result        {"id","text","error"}        工具调用的结果（预览）
    text          {"text"}                     一段完整的文字（中途说明）
    text_delta    {"block","text"}             正在逐字输出的文字，block 相同的拼在一起
    thinking      {"text"}                     思考内容（片段，按顺序拼接）
    thinking_delta {"block","text"}            正在逐字输出的思考
    content       {"text"}                     最终回答（复制、历史都用它）
    end           {"status","error"}           结束
"""
from dataclasses import dataclass


@dataclass
class Outcome:
    status: str = "done"          # done / stopped / error
    content: str = ""
    error: str | None = None


class Agent:
    id = "base"
    can_reattach = False          # 后端重启后能不能接上原来的任务

    def handles(self, model: str) -> bool:
        raise NotImplementedError

    async def run(self, ctx) -> Outcome:
        raise NotImplementedError

    async def stop(self, ctx) -> None:
        pass


def build_agents(runtime):
    from .bridge import BridgeAgent
    agents = []
    try:
        from .claude_sdk import ClaudeSDKAgent
        agents.append(ClaudeSDKAgent(runtime))
    except ImportError as e:          # 没装 SDK 时退回中转
        runtime.log(f"Claude Agent SDK 不可用，claude-code 走中转：{e}")
    agents.append(BridgeAgent(runtime))   # 兜底：其余模型都交给 agent-bridge
    return agents
