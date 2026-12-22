"""全局智能体引擎列表与异步事件循环运行桥。"""
from __future__ import annotations

import asyncio

from engines import AgentEngine

AGENTS: list[AgentEngine] = []
LOOP = asyncio.new_event_loop()


def agent_for(model: str, tools_mode: str = "full") -> AgentEngine:
    return next(a for a in AGENTS if a.handles(model, tools_mode))


def submit_coro(coro):
    return asyncio.run_coroutine_threadsafe(coro, LOOP)
