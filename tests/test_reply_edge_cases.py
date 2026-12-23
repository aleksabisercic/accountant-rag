"""Replies and updates that used to break a chat or leak internals."""

from unittest.mock import AsyncMock, MagicMock, patch

import pytest
from telegram import Update
from telegram.constants import ParseMode
from telegram.error import BadRequest

import bot
from src import telegram_handler
from src.agent import AgentResponse

_CHAT_ID = 1


def _question():
    update = MagicMock()
    update.effective_chat.id = _CHAT_ID
    update.effective_chat.send_action = AsyncMock()
    update.message = AsyncMock()
    update.message.text = "Koliki je PDV?"
    return update


async def _ask(result: AgentResponse) -> tuple[str, str]:
    """Run one question; return (reply sent to the user, assistant turn in history)."""
    history = {_CHAT_ID: []}
    with (
        patch("src.telegram_handler._chat_history", history),
        patch("src.telegram_handler._is_allowed", return_value=True),
        patch("src.telegram_handler._is_rate_limited", return_value=False),
        patch("src.telegram_handler.log_query", new_callable=AsyncMock),
        patch("src.telegram_handler._send_long", new_callable=AsyncMock) as send,
        patch("src.telegram_handler.agent_run", new_callable=AsyncMock, return_value=result),
    ):
        await telegram_handler.message_handler(_question(), MagicMock())
    return send.await_args.args[1], history[_CHAT_ID][-1]["content"]


async def test_marker_only_reply_leaves_no_empty_turn_in_history():
    _, stored = await _ask(AgentResponse(text="[CONF:NA]"))
    assert stored == telegram_handler._EMPTY_ANSWER


@pytest.mark.parametrize("text", [
    "Stopa je 20%.\n\n[Korišćeni alati: web_search]\n\n[CONF:HIGH]",
    "Stopa je 20%. [CONF:HIGH]\n\n[Korišćeni alati: web_search]",
])
async def test_tool_annotation_copied_by_model_never_reaches_user(text):
    reply, stored = await _ask(AgentResponse(text=text, tools_used=["web_search"]))
    assert reply == "Stopa je 20%." + telegram_handler._DISCLAIMERS["HIGH"]
    assert stored == "Stopa je 20%.\n\n[Korišćeni alati: web_search]"


async def test_rejected_html_falls_back_to_plain_text():
    sent = []

    async def reply_text(text, parse_mode=None):
        if parse_mode == ParseMode.HTML:
            raise BadRequest("Can't parse entities")
        sent.append(text)

    update = MagicMock()
    update.message.reply_text = reply_text
    await telegram_handler._send_long(update, "***Važno***: iznos < 5 & > 3")
    assert sent == ["Važno: iznos < 5 & > 3"]


def test_polling_requests_only_update_types_the_handlers_support():
    app = MagicMock()
    with (
        patch("bot.build_app", return_value=app),
        patch("bot.init_db", new_callable=AsyncMock),
        patch("bot.run_health_server", new_callable=AsyncMock),
        patch("bot.keep_alive_loop", new_callable=AsyncMock),
        patch("bot.signal.signal"),
        patch("bot.asyncio.set_event_loop"),
    ):
        bot.main()
    assert app.run_polling.call_args.kwargs["allowed_updates"] == [
        Update.MESSAGE, Update.CALLBACK_QUERY,
    ]
