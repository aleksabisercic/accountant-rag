"""Chats run in parallel; one chat stays in order; shared resources stay guarded."""

import asyncio
import gc
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from src import telegram_handler
from src.agent import AgentResponse
from src.update_processor import PerChatUpdateProcessor

_TIMEOUT = 5  # turns a deadlock into a failure instead of a hung run


def _update(chat_id):
    return SimpleNamespace(effective_chat=SimpleNamespace(id=chat_id))


async def _settle():
    """Let every ready task run until it blocks."""
    for _ in range(20):
        await asyncio.sleep(0)


# --- PerChatUpdateProcessor ---


async def test_slow_chat_does_not_block_another_chat():
    processor = PerChatUpdateProcessor(10)
    release = asyncio.Event()

    slow = asyncio.create_task(processor.process_update(_update(1), release.wait()))
    await _settle()

    await asyncio.wait_for(processor.process_update(_update(2), asyncio.sleep(0)), _TIMEOUT)
    assert not slow.done()

    release.set()
    await asyncio.wait_for(slow, _TIMEOUT)


async def test_same_chat_runs_one_at_a_time_in_order():
    processor = PerChatUpdateProcessor(10)
    log = []

    async def handler(n):
        log.append(f"start {n}")
        await asyncio.sleep(0)
        log.append(f"end {n}")

    tasks = [
        asyncio.create_task(processor.process_update(_update(1), handler(n)))
        for n in range(3)
    ]
    await asyncio.wait_for(asyncio.gather(*tasks), _TIMEOUT)

    assert log == ["start 0", "end 0", "start 1", "end 1", "start 2", "end 2"]


async def test_backlog_in_one_chat_does_not_block_another_chat():
    processor = PerChatUpdateProcessor(telegram_handler._MAX_CONCURRENT_UPDATES)
    release = asyncio.Event()
    backlog = [
        asyncio.create_task(processor.process_update(_update(1), release.wait()))
        for _ in range(1000)
    ]
    await _settle()

    await asyncio.wait_for(processor.process_update(_update(2), asyncio.sleep(0)), _TIMEOUT)

    release.set()
    await asyncio.wait_for(asyncio.gather(*backlog), _TIMEOUT)


async def test_failed_update_releases_its_chat():
    processor = PerChatUpdateProcessor(10)

    async def boom():
        raise RuntimeError("boom")

    with pytest.raises(RuntimeError):
        await processor.process_update(_update(1), boom())

    await asyncio.wait_for(processor.process_update(_update(1), asyncio.sleep(0)), _TIMEOUT)


async def test_idle_chats_keep_no_locks():
    processor = PerChatUpdateProcessor(10)
    for chat_id in range(5):
        await processor.process_update(_update(chat_id), asyncio.sleep(0))
    gc.collect()
    assert len(processor._locks) == 0


async def test_update_without_chat_is_processed():
    processor = PerChatUpdateProcessor(10)
    handled = AsyncMock()
    await processor.process_update(SimpleNamespace(effective_chat=None), handled())
    handled.assert_awaited_once()


def test_build_app_uses_per_chat_processor():
    with (
        patch("src.telegram_handler.TELEGRAM_BOT_TOKEN", "1:dummy"),
        patch("src.telegram_handler.acl.load"),
        patch("src.telegram_handler.invites.load"),
    ):
        app = telegram_handler.build_app()
    assert isinstance(app.update_processor, PerChatUpdateProcessor)
    assert app.concurrent_updates > 1


# --- Shared limits ---


async def test_agent_runs_are_capped_across_chats():
    running = peak = 0
    release = asyncio.Event()

    async def fake_agent_run(messages, on_progress=None):
        nonlocal running, peak
        running += 1
        peak = max(peak, running)
        await release.wait()
        running -= 1
        return AgentResponse(text="Odgovor. [CONF:NA]")

    def question(chat_id):
        update = MagicMock()
        update.effective_chat.id = chat_id
        update.effective_chat.send_action = AsyncMock()
        update.message = AsyncMock()
        update.message.text = "Koliki je PDV?"
        return update

    with (
        patch("src.telegram_handler._agent_slots", asyncio.Semaphore(2)),
        patch("src.telegram_handler._chat_history", {n: [] for n in range(4)}),
        patch("src.telegram_handler._is_allowed", return_value=True),
        patch("src.telegram_handler._is_rate_limited", return_value=False),
        patch("src.telegram_handler.log_query", new_callable=AsyncMock),
        patch("src.telegram_handler._send_long", new_callable=AsyncMock) as send,
        patch("src.telegram_handler.agent_run", side_effect=fake_agent_run),
    ):
        tasks = [
            asyncio.create_task(telegram_handler.message_handler(question(n), MagicMock()))
            for n in range(4)
        ]
        await _settle()
        assert running == 2
        release.set()
        await asyncio.wait_for(asyncio.gather(*tasks), _TIMEOUT)

    assert peak == 2
    assert send.await_count == 4


async def test_parallel_uploads_of_same_file_keep_one_version(tmp_path):
    """Unguarded, each upload's stale-version sweep deletes the other's points."""
    index = {"old"}

    async def upsert(texts, vectors, metadatas):
        index.add(metadatas[0]["upload_version"])
        await asyncio.sleep(0.05)  # long enough for an unguarded upload to overlap
        return len(texts)

    async def sweep(filename, keep_version):
        index.intersection_update({keep_version})

    def upload(chat_id):
        update = MagicMock()
        update.effective_chat.id = chat_id
        update.message = AsyncMock()
        update.message.document = SimpleNamespace(
            file_name="zakon.pdf", file_size=1024, file_id="f"
        )
        return update

    context = MagicMock()
    context.bot.get_file = AsyncMock(return_value=AsyncMock())
    pdf = MagicMock()
    pdf.__enter__.return_value.page_count = 1
    chunks = [{"text": "t", "metadata": {"filename": "zakon.pdf"}}]

    with (
        patch("src.telegram_handler._upload_lock", asyncio.Lock()),
        patch("src.telegram_handler.PDF_DIR", tmp_path),
        patch("src.telegram_handler._is_admin", return_value=True),
        patch("src.telegram_handler.pymupdf.open", return_value=pdf),
        patch("src.telegram_handler.process_single_pdf_with_doc", return_value=("doc", chunks)),
        patch("src.telegram_handler.embed_documents", AsyncMock(return_value=[[0.0]])),
        patch("src.telegram_handler.upsert_chunks", side_effect=upsert),
        patch("src.telegram_handler.delete_stale_versions", side_effect=sweep),
    ):
        await asyncio.wait_for(
            asyncio.gather(
                telegram_handler.document_handler(upload(1), context),
                telegram_handler.document_handler(upload(2), context),
            ),
            _TIMEOUT,
        )

    assert len(index) == 1
    assert "old" not in index
