import asyncio
from collections.abc import Awaitable
from typing import Any
from weakref import WeakValueDictionary

from telegram.ext import BaseUpdateProcessor


class PerChatUpdateProcessor(BaseUpdateProcessor):
    """Runs different chats in parallel, and each chat's updates one at a time.

    Handlers read and write per-chat state (history, registration form) across
    awaits, so two updates from one chat must never overlap. asyncio.Lock wakes
    waiters in arrival order, which keeps a chat's messages in order too.
    """

    __slots__ = ("_locks",)

    def __init__(self, max_concurrent_updates: int):
        super().__init__(max_concurrent_updates)
        # Weak values: a lock disappears once no update of its chat uses it.
        self._locks: WeakValueDictionary[int, asyncio.Lock] = WeakValueDictionary()

    async def do_process_update(self, update: object, coroutine: Awaitable[Any]) -> None:
        chat = getattr(update, "effective_chat", None)
        if chat is None:
            await coroutine
            return
        lock = self._locks.get(chat.id)
        if lock is None:
            lock = self._locks[chat.id] = asyncio.Lock()
        async with lock:
            await coroutine

    async def initialize(self) -> None:
        """Nothing to set up."""

    async def shutdown(self) -> None:
        """Nothing to release."""
