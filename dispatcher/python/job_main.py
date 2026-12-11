"""Container App Job entrypoint (KEDA event-driven): drain Event Hub for a bounded time, process, exit.

Checkpoints are stored in blob storage (azure-eventhub-checkpointstoreblob-aio) so consecutive job
executions continue where the previous one stopped. Exit criteria: no events for UMBRA_JOB_IDLE_SECONDS
(default 30) or a total run time of UMBRA_JOB_MAX_SECONDS (default 600).
"""

from __future__ import annotations

import asyncio
import logging
import os
import sys
import time

from umbra_dispatcher.config import load_config
from umbra_dispatcher.dispatch import Dispatcher
from umbra_dispatcher.handler import process_events
from umbra_dispatcher.providers import azure_credential
from umbra_dispatcher.store import make_store
from umbra_dispatcher.telemetry import configure as configure_telemetry

log = logging.getLogger("umbra.dispatcher.job")


def _aio_credential():
    from azure.identity.aio import DefaultAzureCredential, ManagedIdentityCredential

    client_id = os.environ.get("AZURE_CLIENT_ID")
    return ManagedIdentityCredential(client_id=client_id) if client_id else DefaultAzureCredential()


def _consumer(checkpoint_store):
    from azure.eventhub.aio import EventHubConsumerClient

    hub = os.environ["UMBRA_EVENTHUB_NAME"]
    group = os.environ.get("UMBRA_EVENTHUB_CONSUMER_GROUP") or "$Default"
    conn_str = os.environ.get("EventHubConnection", "").strip()
    if conn_str:
        return EventHubConsumerClient.from_connection_string(
            conn_str, consumer_group=group, eventhub_name=hub, checkpoint_store=checkpoint_store
        )
    namespace = os.environ["EventHubConnection__fullyQualifiedNamespace"]
    return EventHubConsumerClient(
        fully_qualified_namespace=namespace,
        eventhub_name=hub,
        consumer_group=group,
        credential=_aio_credential(),
        checkpoint_store=checkpoint_store,
    )


def _checkpoint_store():
    from azure.eventhub.extensions.checkpointstoreblobaio import BlobCheckpointStore

    container = os.environ.get("UMBRA_CHECKPOINT_CONTAINER") or "umbra-checkpoints"
    conn_str = os.environ.get("UMBRA_CHECKPOINT_CONNECTION_STRING", "").strip()
    if conn_str:
        return BlobCheckpointStore.from_connection_string(conn_str, container)
    account_url = os.environ.get("UMBRA_CHECKPOINT_ACCOUNT_URL") or os.environ["UMBRA_RESULTS_ACCOUNT_URL"]
    return BlobCheckpointStore(account_url, container, credential=_aio_credential())


async def run() -> int:
    configure_telemetry()
    cfg = load_config()
    azure_credential()  # fail fast on identity misconfiguration
    store = make_store()
    dispatcher = Dispatcher(stream=cfg.stream)
    max_seconds = float(os.environ.get("UMBRA_JOB_MAX_SECONDS", "600"))
    idle_seconds = float(os.environ.get("UMBRA_JOB_IDLE_SECONDS", "30"))
    batch_size = int(os.environ.get("UMBRA_JOB_BATCH_SIZE", "32"))
    started = last_event = time.monotonic()
    processed = 0
    failed = False
    client = _consumer(_checkpoint_store())

    async def on_batch(partition_context, events):
        nonlocal last_event, processed, failed
        if not events or failed:
            return
        last_event = time.monotonic()
        try:
            await process_events([e.body_as_str(encoding="UTF-8") for e in events], cfg, dispatcher, store, raise_errors=True)
        except Exception:
            # Do not checkpoint: stop and exit non-zero so the next execution re-reads from the last checkpoint
            # (safe: deterministic ids + overwrite/upsert sinks).
            log.exception("umbra job: failed to persist a batch; stopping without checkpoint")
            failed = True
            await client.close()
            return
        processed += len(events)
        await partition_context.update_checkpoint(events[-1])

    async def watchdog():
        while True:
            await asyncio.sleep(2)
            now = time.monotonic()
            if failed:
                return
            if now - started >= max_seconds or now - last_event >= idle_seconds:
                await client.close()
                return

    receive = asyncio.create_task(
        client.receive_batch(on_event_batch=on_batch, max_batch_size=batch_size, max_wait_time=5, starting_position="-1")
    )
    try:
        await watchdog()
        await asyncio.wait_for(receive, timeout=60)
    except asyncio.TimeoutError:
        receive.cancel()
    finally:
        await dispatcher.aclose()
    log.warning("umbra job: processed %d event(s) in %.0fs", processed, time.monotonic() - started)
    return 1 if failed else 0


if __name__ == "__main__":
    logging.basicConfig(level=os.environ.get("UMBRA_LOG_LEVEL", "INFO"), format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    sys.exit(asyncio.run(run()))
