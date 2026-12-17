"""Вторая выгрузка за день не должна затирать первую.

Имя файла передачи содержало только пару агентов и дату, поэтому каждая следующая
выгрузка за день перезаписывала предыдущую и в vault, и в БД.
"""

from pathlib import Path
from unittest.mock import AsyncMock, patch

import pytest

from services.memory_mcp.tools import _REQUEST_AUTH, register_tools
from services.shared.auth import AgentContext

AGENT = "coder-agent"


class RecorderMcp:
    """Заглушка FastMCP: запоминает зарегистрированные инструменты по имени."""

    def __init__(self) -> None:
        self.tools: dict[str, object] = {}

    def tool(self, *args: object, **kwargs: object):  # noqa: ANN201
        def decorator(fn):  # noqa: ANN001, ANN202
            self.tools[kwargs.get("name") or fn.__name__] = fn
            return fn

        return decorator


class DocumentsPool:
    """Заглушка пула: хранит строки documents по пути, как это делает БД."""

    def __init__(self) -> None:
        self.docs: dict[str, dict[str, object]] = {}

    async def fetchrow(self, query: str, *args: object) -> dict[str, object] | None:
        return self.docs.get(str(args[0]))

    async def fetchval(self, query: str, *args: object) -> int:
        doc_id = len(self.docs) + 1
        self.docs[str(args[0])] = {"id": doc_id, "sha256": args[3], "body": args[2]}
        return doc_id

    async def execute(self, query: str, *args: object) -> None:
        if "UPDATE documents" in query:
            self.docs[str(args[6])].update(body=args[1], sha256=args[2])


@pytest.fixture
def handoff(tmp_path: Path):  # noqa: ANN201
    """Вызов create_handoff с заглушкой БД; отдаёт функцию, пул и каталог vault."""
    pool = DocumentsPool()
    mcp = RecorderMcp()

    async def get_pool() -> DocumentsPool:
        return pool

    register_tools(mcp, str(tmp_path), get_pool, tool_set="all")
    ctx = AgentContext(agent=AGENT, write_scopes=["inbox"], read_scopes=["*"])

    async def call(title: str, body: str, to_agent: str = AGENT) -> str:
        with patch("services.memory_mcp.tools.authenticate", new=AsyncMock(return_value=ctx)):
            token = _REQUEST_AUTH.set("Bearer token")
            try:
                result = await mcp.tools["create_handoff"](
                    from_agent=AGENT, to_agent=to_agent, title=title, body=body,
                )
            finally:
                _REQUEST_AUTH.reset(token)
        return result.split(": ", 1)[1]

    return call, pool, tmp_path


@pytest.mark.asyncio
async def test_second_flush_of_the_day_keeps_the_first(handoff) -> None:  # noqa: ANN001
    call, pool, vault = handoff
    first = await call("auto-flush 08:00", "утро")
    second = await call("auto-flush 17:58", "вечер")
    third = await call("auto-flush 18:30", "ночь")

    assert len({first, second, third}) == 3
    assert second == first.replace(".md", "-2.md")
    assert "утро" in (vault / first).read_text(encoding="utf-8")
    assert [pool.docs[p]["body"] for p in (first, second, third)] == ["утро", "вечер", "ночь"]


@pytest.mark.asyncio
async def test_same_title_with_other_body_is_another_handoff(handoff) -> None:  # noqa: ANN001
    call, _, _ = handoff
    assert await call("Передача", "задача А") != await call("Передача", "задача Б")


@pytest.mark.asyncio
@pytest.mark.parametrize("body", ["одно и то же", "строка\r\nстрока"])
async def test_repeated_handoff_creates_no_duplicate(handoff, body: str) -> None:  # noqa: ANN001
    call, pool, _ = handoff
    first = await call("Передача", "другая")
    second = await call("Передача", body)

    assert await call("Передача", body) == second != first
    assert len(pool.docs) == 2


@pytest.mark.asyncio
async def test_other_recipient_has_its_own_name(handoff) -> None:  # noqa: ANN001
    call, _, _ = handoff
    await call("Передача", "текст")
    other = await call("Передача", "текст", to_agent="qa-agent")

    assert "-to-qa-agent-" in other and not other.endswith("-2.md")
