"""JSON-RPC client: typed helpers for calling back into Swift.

The RPCClient wraps RPCServer.call() with typed parameters so Python tool
stubs have a clean async API.

NotifyFn
--------
The agent loop needs a single callable to fan out stream.* notifications
without importing RPCClient directly. Use it like this::

    from echo_brain.rpc.client import make_notify_fn, NotifyFn
    notify: NotifyFn = make_notify_fn(get_server())
    await notify("stream.token", {"request_id": rid, "delta": "hi"})
    await notify("stream.done",  {"request_id": rid, "final_text": "hi"})

The returned callable routes through RPCServer.notify(), which applies the
bounded-queue / drop-oldest policy for stream.token and delivers stream.done
directly outside the queue.

Usage::

    from echo_brain.rpc.client import RPCClient
    from echo_brain.rpc.server import get_server

    client = RPCClient(get_server())
    result = await client.ping()
"""
from __future__ import annotations

import logging
from typing import Any, Awaitable, Callable

from echo_brain.rpc.server import RPCServer

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# NotifyFn type + factory
# ---------------------------------------------------------------------------

# NotifyFn: (method: str, params: dict) -> Awaitable[None]
# Sole notification surface for the agent loop to emit stream.* / ui.*.
NotifyFn = Callable[[str, dict[str, Any]], Awaitable[None]]


def make_notify_fn(server: RPCServer) -> NotifyFn:
    """Return a NotifyFn closure that routes notifications through *server*.

    The closure delegates to ``server.notify()``:
    - stream.token: bounded 256-frame queue with drop-oldest coalescing.
    - stream.done:  always delivered directly, never dropped.
    - All other methods: direct write, no queue.

    Args:
        server: The RPCServer instance connected to the Swift side.

    Returns:
        An async callable ``notify(method, params)`` compatible with
        ``echo_brain.agent.loop.NotifyFn``.
    """

    async def _notify(method: str, params: dict[str, Any]) -> None:
        await server.notify(method, params)

    return _notify


class RPCClient:
    """Typed async client for Swift-exposed methods.

    All call() delegates are thin wrappers; the actual framing + demux is
    handled by the RPCServer passed in at construction.
    """

    def __init__(self, server: RPCServer) -> None:
        self._server = server

    async def call(self, method: str, params: Any = None) -> Any:
        """Low-level call: send request, await result.  Re-raises on RPC error."""
        return await self._server.call(method, params)

    async def notify(self, method: str, params: Any = None) -> None:
        """Send a fire-and-forget notification to Swift."""
        await self._server.notify(method, params)

    # ------------------------------------------------------------------
    # Screen methods
    # ------------------------------------------------------------------

    async def screen_capture(
        self,
        *,
        display_id: int | None = None,
        region: dict[str, float] | None = None,
        format: str = "png",
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"format": format}
        if display_id is not None:
            params["display_id"] = display_id
        if region is not None:
            params["region"] = region
        return await self.call("screen.capture", params)

    async def screen_analyze(self, *, include_ax_tree: bool = False) -> dict[str, Any]:
        return await self.call("screen.analyze", {"include_ax_tree": include_ax_tree})

    async def screen_get_ax_tree(
        self,
        *,
        bundle_id: str | None = None,
        pid: int | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if bundle_id is not None:
            params["bundle_id"] = bundle_id
        if pid is not None:
            params["pid"] = pid
        return await self.call("screen.get_ax_tree", params)

    # ------------------------------------------------------------------
    # Input methods
    # ------------------------------------------------------------------

    async def input_execute_macro(
        self,
        steps: list[dict[str, Any]],
        requires_confirmation: bool = True,
    ) -> dict[str, Any]:
        return await self.call(
            "input.execute_macro",
            {"steps": steps, "requires_confirmation": requires_confirmation},
        )

    async def input_type_text(
        self, text: str, target: str | None = None
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"text": text}
        if target is not None:
            params["target"] = target
        return await self.call("input.type_text", params)

    async def input_click(
        self,
        point: dict[str, float],
        button: str = "left",
        modifiers: list[str] | None = None,
    ) -> dict[str, Any]:
        return await self.call(
            "input.click",
            {"point": point, "button": button, "modifiers": modifiers or []},
        )

    async def input_key_press(
        self, key: str, modifiers: list[str] | None = None
    ) -> dict[str, Any]:
        return await self.call(
            "input.key_press", {"key": key, "modifiers": modifiers or []}
        )

    # ------------------------------------------------------------------
    # File methods
    # ------------------------------------------------------------------

    async def files_read(self, path: str, encoding: str = "utf-8") -> dict[str, Any]:
        return await self.call("files.read", {"path": path, "encoding": encoding})

    async def files_write(
        self, path: str, content: str, mode: str = "overwrite"
    ) -> dict[str, Any]:
        return await self.call(
            "files.write", {"path": path, "content": content, "mode": mode}
        )

    async def files_edit(
        self, path: str, edits: list[dict[str, Any]]
    ) -> dict[str, Any]:
        return await self.call("files.edit", {"path": path, "edits": edits})

    async def files_list(
        self,
        path: str,
        pattern: str | None = None,
        recursive: bool = False,
        max_results: int | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"path": path, "recursive": recursive}
        if pattern is not None:
            params["pattern"] = pattern
        if max_results is not None:
            params["max_results"] = max_results
        return await self.call("files.list", params)

    async def files_search(
        self,
        query: str,
        paths: list[str],
        max_results: int | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"query": query, "paths": paths}
        if max_results is not None:
            params["max_results"] = max_results
        return await self.call("files.search", params)

    async def files_delete(
        self, path: str, requires_confirmation: bool = True
    ) -> dict[str, Any]:
        return await self.call(
            "files.delete",
            {"path": path, "requires_confirmation": requires_confirmation},
        )

    # ------------------------------------------------------------------
    # Execution methods
    # ------------------------------------------------------------------

    async def exec_terminal(
        self,
        command: str,
        *,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        timeout_ms: int = 30000,
        requires_confirmation: bool = True,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {
            "command": command,
            "timeout_ms": timeout_ms,
            "requires_confirmation": requires_confirmation,
        }
        if cwd is not None:
            params["cwd"] = cwd
        if env is not None:
            params["env"] = env
        return await self.call("exec.terminal", params)

    async def exec_js(
        self,
        code: str,
        *,
        timeout_ms: int = 10000,
        allow_network: bool = False,
    ) -> dict[str, Any]:
        return await self.call(
            "exec.js",
            {"code": code, "timeout_ms": timeout_ms, "allow_network": allow_network},
        )

    # ------------------------------------------------------------------
    # UI methods
    # ------------------------------------------------------------------

    async def ui_notification(
        self, title: str, body: str, urgency: str = "normal"
    ) -> dict[str, Any]:
        return await self.call(
            "ui.notification", {"title": title, "body": body, "urgency": urgency}
        )

    async def ui_confirm(
        self,
        title: str,
        body: str,
        danger: bool = False,
        choices: list[str] | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"title": title, "body": body, "danger": danger}
        if choices is not None:
            params["choices"] = choices
        return await self.call("ui.confirm", params)

    async def ui_show_in_chat(
        self,
        role: str,
        content: str,
        metadata: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"role": role, "content": content}
        if metadata is not None:
            params["metadata"] = metadata
        return await self.call("ui.show_in_chat", params)

    async def ui_open_app(
        self,
        bundle_id: str | None = None,
        name: str | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if bundle_id is not None:
            params["bundle_id"] = bundle_id
        if name is not None:
            params["name"] = name
        return await self.call("ui.open_app", params)

    async def ui_set_clipboard(self, text: str) -> dict[str, Any]:
        return await self.call("ui.set_clipboard", {"text": text})

    async def ui_get_clipboard(self) -> dict[str, Any]:
        return await self.call("ui.get_clipboard", {})

    # ------------------------------------------------------------------
    # Ping
    # ------------------------------------------------------------------

    async def ping(self) -> dict[str, Any]:
        """Trivial ping used for connectivity checks."""
        return await self.call("ping", {})

    # ------------------------------------------------------------------
    # Outgoing notifications (Python to Swift)
    # ------------------------------------------------------------------

    async def stream_token(self, request_id: str, delta: str) -> None:
        await self.notify("stream.token", {"request_id": request_id, "delta": delta})

    async def stream_done(self, request_id: str, final_text: str) -> None:
        await self.notify(
            "stream.done", {"request_id": request_id, "final_text": final_text}
        )

    async def stream_tool_call(
        self, request_id: str, tool: str, args: dict[str, Any]
    ) -> None:
        await self.notify(
            "stream.tool_call",
            {"request_id": request_id, "tool": tool, "args": args},
        )

    async def stream_tool_result(
        self, request_id: str, tool: str, result_summary: str
    ) -> None:
        await self.notify(
            "stream.tool_result",
            {"request_id": request_id, "tool": tool, "result_summary": result_summary},
        )

    async def stream_thinking(self, request_id: str, text: str) -> None:
        await self.notify(
            "stream.thinking", {"request_id": request_id, "text": text}
        )

    async def log_entry(
        self, level: str, message: str, context: dict[str, Any] | None = None
    ) -> None:
        await self.notify(
            "log", {"level": level, "message": message, "context": context or {}}
        )

    async def soul_changed(self, version: int, summary: str) -> None:
        await self.notify("soul.changed", {"version": version, "summary": summary})
