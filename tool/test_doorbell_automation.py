"""Run from the repo root in a Home Assistant Core development environment.

python -B -c 'import homeassistant, pytest; raise SystemExit(pytest.main())' -p no:cacheprovider --asyncio-mode=auto tool/test_doorbell_automation.py
"""

import asyncio
import json
from pathlib import Path
import re

import pytest
from pytest_homeassistant.common import async_capture_events, async_mock_service

from homeassistant.helpers.entity import entity_sources
from homeassistant.setup import async_setup_component


@pytest.fixture
def hass_config_dir(tmp_path):
    return str(tmp_path)


async def test_shared_ring(hass, hass_client, hass_ws_client):
    config = json.loads(
        (Path(__file__).parents[1] / "app/assets/doorbell_automation.json").read_text()
    )
    sensor = "binary_sensor.front_doorbell"
    config["triggers"].append(
        {"trigger": "state", "entity_id": sensor, "to": "on", "id": sensor}
    )
    pushes = []
    for phone in ("ios", "android"):
        service = f"mobile_app_doorbell_companion_{phone}"
        pushes.append(async_mock_service(hass, "notify", service))
        entity = f"sensor.subscription_{phone}"
        entity_sources(hass)[entity] = {"domain": "mobile_app"}
        hass.states.async_set(
            entity,
            "1",
            {
                "doorbell_companion_subscription": {
                    "service": f"notify.{service}",
                    "doorbells": {
                        sensor: {
                            "camera_entity_id": "camera.front",
                            "doorbell_name": "Front",
                        }
                    },
                }
            },
        )

    calls = async_capture_events(hass, "doorbell_companion_call")
    owners = async_capture_events(hass, "doorbell_companion_owner")
    assert await async_setup_component(hass, "automation", {"automation": [config]})

    assert await async_setup_component(hass, "api", {})
    assert await async_setup_component(hass, "websocket_api", {})
    rest = await hass_client()
    phones = [await hass_ws_client() for _ in range(2)]
    for ws in phones:
        await ws.send_json_auto_id(
            {"type": "subscribe_events", "event_type": "doorbell_companion_owner"}
        )
        assert (await ws.receive_json())["success"]

    async def until(predicate):
        async with asyncio.timeout(2):
            while not predicate():
                await asyncio.sleep(0)

    for count in (1, 2):
        hass.states.async_set(sensor, "off")
        hass.states.async_set(sensor, "on")
        await until(lambda: all(len(p) == count for p in pushes))
    first, second = [push.data["data"]["ring_id"] for push in pushes[0]]
    assert re.fullmatch(r"r[0-9]{26}", first)
    assert first != second
    assert [push.data["data"]["ring_id"] for push in pushes[1]] == [first, second]
    assert not calls and not owners

    def answer(ring, phone):
        hass.bus.async_fire(
            "doorbell_companion_answer",
            {
                "ring_id": ring,
                "call_id": phone,
                "camera_entity_id": "camera.front",
            },
        )

    answer(first, "one")
    answer(first, "two")
    await until(lambda: len(owners) == 1)
    assert len(calls) == len(owners) == 1
    winner = owners[0].data["call_id"]
    assert calls[0].data == {
        "action": "answered",
        "camera_entity_id": "camera.front",
        "call_id": winner,
        "ring_id": first,
    }
    for event in ("doorbell_companion_check", "doorbell_companion_answer"):
        previous = len(owners)
        hass.bus.async_fire(event, {"ring_id": first, "call_id": "late"})
        await until(lambda: len(owners) > previous)
    assert len(calls) == 1
    assert [owner.data for owner in owners] == [
        {"ring_id": first, "call_id": winner}
    ] * 3

    # Exercise the actual authenticated wire protocol used on both platforms.
    async def post(action, phone):
        response = await rest.post(
            "/api/events/doorbell_companion_call",
            json={
                "action": action,
                "ring_id": second,
                "call_id": phone,
                "camera_entity_id": "camera.front",
            },
        )
        assert response.status == 200

    await post("declined", "local")
    assert len(owners) == 3
    await phones[1].send_json_auto_id(
        {
            "type": "fire_event",
            "event_type": "doorbell_companion_answer",
            "event_data": {
                "ring_id": second,
                "call_id": "other",
                "camera_entity_id": "camera.front",
            },
        }
    )
    await until(lambda: len(owners) == 4)
    for ws in phones:
        async with asyncio.timeout(2):
            while True:
                message = await ws.receive_json()
                if (
                    message["type"] == "event"
                    and message["event"]["data"]["ring_id"] == second
                ):
                    assert message["event"]["data"] == owners[-1].data
                    break
    await post("ended", "other")
    await until(lambda: len(calls) == 4)
    assert [(e.data["action"], e.data["call_id"]) for e in calls[1:]] == [
        ("declined", "local"),
        ("answered", "other"),
        ("ended", "other"),
    ]
    assert owners[-1].data == {"ring_id": second, "call_id": "other"}
    await hass.services.async_call(
        "automation", "turn_off", {"entity_id": "all"}, blocking=True
    )
