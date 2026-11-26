"""Explore commit order for one occupied-or-empty slot, including physical retries."""

from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class State:
    slot: str = "empty"
    pending: frozenset[str] = frozenset({"original", "retry", "close"})
    retry_conflict: bool = False
    gateway_advanced: bool = False
    settled: bool = False
    ended: bool = False


def successors(state, defect):
    for request in sorted(state.pending):
        pending = state.pending - {request}
        if state.slot == "empty":
            if request == "close":
                yield "close commits sentinel", replace(state, slot="closed", pending=pending)
            else:
                yield f"{request} commits data", replace(
                    state, slot="data", pending=pending,
                    gateway_advanced=state.gateway_advanced or request == "retry",
                )
        else:
            yield f"{request} receives 412", replace(
                state, pending=pending, retry_conflict=state.retry_conflict or request == "retry",
            )
    if state.retry_conflict:
        yield "retry inspects actual slot", replace(
            state, retry_conflict=False,
            gateway_advanced=state.gateway_advanced or state.slot == "data" or defect == "trust-conflict",
        )
    if state.slot == "data" and not state.settled:
        yield "loader settles data", replace(state, settled=True)
    if state.slot == "closed" and not state.ended:
        yield "loader observes sentinel and ends", replace(state, ended=True)
    if state.settled and state.slot == "data":
        yield "janitor replaces data in place", replace(state, slot="retired")
    if defect == "negative-read" and not state.ended and state.slot == "empty":
        yield "loader ends on a negative read", replace(state, ended=True)
    if defect == "delete-marker" and state.ended and state.slot == "closed":
        yield "janitor deletes sentinel", replace(state, slot="empty")
    if defect == "delete-data" and state.slot == "retired":
        yield "janitor deletes retired marker", replace(state, slot="empty")


def explore(defect=None):
    initial = State()
    seen = {initial}
    pending = deque([(initial, ())])
    while pending:
        state, trace = pending.popleft()
        for action, after in successors(state, defect):
            path = (*trace, action)
            if state.ended and state.slot != "data" and after.slot == "data":
                return len(seen), ("data appeared after the loader ended", path)
            if state.settled and state.slot != "data" and after.slot == "data":
                return len(seen), ("settled data reappeared", path)
            if not state.gateway_advanced and after.gateway_advanced and after.slot != "data":
                return len(seen), ("gateway advanced without its data", path)
            if after not in seen:
                seen.add(after)
                pending.append((after, path))
    return len(seen), None


def check_model():
    count, failure = explore()
    if failure:
        raise AssertionError(failure)
    print(f"PASS one-slot model ({count} reachable states)")
    for defect, expected in (
        ("negative-read", "data appeared after the loader ended"),
        ("delete-marker", "data appeared after the loader ended"),
        ("delete-data", "settled data reappeared"),
        ("trust-conflict", "gateway advanced without its data"),
    ):
        _, failure = explore(defect)
        if not failure or failure[0] != expected:
            raise AssertionError((defect, failure))
        print(f"PASS {defect} control ({' -> '.join(failure[1])})")


if __name__ == "__main__":
    check_model()
