"""Real-time Server-Sent Events (SSE) hub for JoeBro Lean.

Replaces sluggish HTTP polling with instant (<20ms) server-push updates to macOS
and iOS clients for coding agent turns, streaming deltas, tool calls, approval
requests, pin/delete mutations, and connector status changes.
"""
import json
import queue
import threading
import time


class EventBus:
    def __init__(self, max_queue=256):
        self._lock = threading.Lock()
        self._subs = []          # list of (queue.Queue, filter_agent_id_or_None)
        self._seq = 0
        self._max_queue = max_queue

    def publish(self, event_type, payload=None, agent_id=None):
        """Non-blocking broadcast to all matching SSE subscribers."""
        with self._lock:
            self._seq += 1
            seq = self._seq
            subs = list(self._subs)
        frame = {
            "seq": seq,
            "type": str(event_type),
            "ts": time.time(),
            "agent_id": agent_id or "",
            "data": payload if payload is not None else {},
        }
        encoded = ("id: %d\nevent: %s\ndata: %s\n\n" % (
            seq, event_type, json.dumps(frame, ensure_ascii=False, separators=(",", ":")),
        )).encode("utf-8")
        for q, filt in subs:
            if filt and agent_id and filt != agent_id:
                continue
            try:
                q.put_nowait(encoded)
            except queue.Full:
                try:
                    q.get_nowait()
                except queue.Empty:
                    pass
                try:
                    q.put_nowait(encoded)
                except queue.Full:
                    pass
        return seq

    def subscribe(self, agent_id=None):
        q = queue.Queue(maxsize=self._max_queue)
        entry = (q, agent_id or None)
        with self._lock:
            self._subs.append(entry)
        return entry

    def unsubscribe(self, entry):
        with self._lock:
            try:
                self._subs.remove(entry)
            except ValueError:
                pass


BUS = EventBus()
