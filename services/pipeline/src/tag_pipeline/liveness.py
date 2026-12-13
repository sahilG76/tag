"""When the worker's run loop last made progress, for the health check."""

import threading
import time
from collections.abc import Callable


class Liveness:
    """The time of the worker's last sign of progress.

    The run loop beats after every poll and the lock renewer beats while a job runs, so a stale
    beat means the loop is stuck or cannot reach the database.
    """

    def __init__(self, max_age_seconds: float, clock: Callable[[], float] = time.monotonic) -> None:
        """Start fresh, as if the loop had just beaten.

        Args:
            max_age_seconds: How old the last beat may be before the worker counts as stuck.
            clock: Monotonic clock in seconds.
        """
        self.max_age_seconds = max_age_seconds
        self._clock = clock
        self._lock = threading.Lock()
        self._last_beat = clock()

    def beat(self) -> None:
        """Record progress now."""
        with self._lock:
            self._last_beat = self._clock()

    def age_seconds(self) -> float:
        """Seconds since the last beat."""
        with self._lock:
            return self._clock() - self._last_beat

    def is_fresh(self) -> bool:
        """Whether the last beat is within `max_age_seconds`."""
        return self.age_seconds() <= self.max_age_seconds
