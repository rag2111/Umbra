"""Azure Functions (Python v2 model) host for the UMBRA Shadow Dispatcher: Event Hub trigger, batched."""

# No "from __future__ import annotations" here: the Functions worker reads the binding annotation at index time and
# only accepts a real typing.List[...] (a string or a PEP 585 list[...] fails with "invalid non-type annotation").
import logging
from typing import List

import azure.functions as func

from umbra_dispatcher.config import load_config
from umbra_dispatcher.dispatch import Dispatcher
from umbra_dispatcher.handler import process_events
from umbra_dispatcher.store import make_store
from umbra_dispatcher.telemetry import configure as configure_telemetry

app = func.FunctionApp()
log = logging.getLogger("umbra.dispatcher")

_state: dict = {}


def _runtime():
    if not _state:
        configure_telemetry()
        cfg = load_config()
        _state["config"] = cfg
        _state["dispatcher"] = Dispatcher(stream=cfg.stream)
        _state["store"] = make_store()
    return _state["config"], _state["dispatcher"], _state["store"]


@app.function_name(name="umbra_shadow_dispatcher")
# Retried batches are safe: candidate request ids are deterministic and every sink overwrites/upserts.
@app.retry(strategy="exponential_backoff", max_retry_count="3", minimum_interval="00:00:10", maximum_interval="00:02:00")
@app.event_hub_message_trigger(
    arg_name="events",
    event_hub_name="%UMBRA_EVENTHUB_NAME%",
    connection="EventHubConnection",
    consumer_group="%UMBRA_EVENTHUB_CONSUMER_GROUP%",
    cardinality=func.Cardinality.MANY,
)
async def umbra_shadow_dispatcher(events: List[func.EventHubEvent]) -> None:
    cfg, dispatcher, store = _runtime()
    bodies = [e.get_body() for e in events]
    try:
        results = await process_events(bodies, cfg, dispatcher, store, raise_errors=True)
    except Exception:
        log.exception("umbra: failed to persist results for a batch of %d event(s); the host will retry", len(events))
        raise
    written = sum(len(r) for r in results)
    log.info("umbra: processed %d event(s), wrote %d record(s)", len(events), written)
