"""Run from the repo root in a Home Assistant Core development environment.

python -B -c 'import homeassistant, pytest; raise SystemExit(pytest.main())' -p no:cacheprovider --asyncio-mode=auto tool/test_doorbell_automation.py
"""

import asyncio
from datetime import timedelta
import json
from pathlib import Path
import re

import pytest
from pytest_homeassistant.common import async_capture_events, async_mock_service

from homeassistant.core import Context, EventBus
from homeassistant.helpers.entity import entity_sources
from homeassistant.setup import async_setup_component
from homeassistant.util import dt as dt_util


@pytest.fixture
def hass_config_dir(tmp_path):
    return str(tmp_path)


async def test_shared_ring(
    hass, hass_admin_user, hass_client, hass_ws_client, monkeypatch
):
    config = json.loads(
        (Path(__file__).parents[1] / "app/assets/doorbell_automation.json").read_text()
    )
    sensor = "binary_sensor.front_doorbell"
    config["triggers"].append(
        {"trigger": "state", "entity_id": sensor, "to": "on", "id": sensor}
    )
    # The automation only accepts requests from the users of subscribed phones.
    user = Context(user_id=hass_admin_user.id)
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
                    "user_id": hass_admin_user.id,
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
            context=user,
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
        hass.bus.async_fire(event, {"ring_id": first, "call_id": "late"}, context=user)
        await until(lambda: len(owners) > previous)
    assert len(calls) == 1
    assert [owner.data for owner in owners] == [
        {"ring_id": first, "call_id": winner, "participants": [winner], "left": []}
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

    async def request(ring, action, actor):
        before = len(owners)
        await phones[0].send_json_auto_id(
            {
                "type": "fire_event",
                "event_type": f"doorbell_companion_{action}",
                "event_data": {
                    "ring_id": ring,
                    "call_id": actor,
                    "camera_entity_id": "camera.front",
                },
            }
        )
        await until(lambda: len(owners) > before)
        return owners[-1].data["participants"]

    assert await request(second, "join", "guest") == ["other", "guest"]
    assert await request(second, "join", "guest") == ["other", "guest"]
    assert await request(second, "leave", "stranger") == ["other", "guest"]
    assert await request(second, "leave", "other") == ["guest"]
    assert await request(second, "leave", "other") == ["guest"]
    assert len(calls) == 3
    assert await request(second, "leave", "guest") == []
    assert await request(second, "leave", "guest") == []
    assert await request(second, "join", "stale") == []
    assert await request(second, "answer", "late") == []
    assert len(calls) == 4
    assert [(e.data["action"], e.data["call_id"]) for e in calls[1:]] == [
        ("declined", "local"),
        ("answered", "other"),
        ("ended", "other"),
    ]
    assert calls[-1].data == {**calls[-2].data, "action": "ended"}

    # An active call remains joinable after the initial 65-second ringing window.
    later = dt_util.now() + timedelta(minutes=5)
    monkeypatch.setattr(dt_util, "now", lambda: later)

    # Two concurrent joins may overlap HA's wait re-registration. Retry unacknowledged IDs.
    for phone in ("a", "b"):
        hass.bus.async_fire(
            "doorbell_companion_join", {"ring_id": first, "call_id": phone}, context=user
        )
    await until(lambda: owners[-1].data["ring_id"] == first)
    for phone in ("a", "b"):
        members = await request(first, "join", phone)
    assert sorted(members) == sorted([winner, "a", "b"])
    assert await request(first, "leave", "a")
    assert await request(first, "join", "a") == [winner, "b"]
    assert await request(first, "leave", "b") == [winner]
    assert len(calls) == 4
    assert await request(first, "leave", winner) == []
    assert await request(first, "join", "after-hang-up") == []
    assert len(calls) == 5
    assert calls[-1].data == {**calls[0].data, "action": "ended"}
    await hass.services.async_call(
        "automation", "turn_off", {"entity_id": "all"}, blocking=True
    )


async def test_requests_need_a_recipient(hass, monkeypatch):
    """A ring only takes requests from the users its phones belong to (#30)."""
    config = json.loads(
        (Path(__file__).parents[1] / "app/assets/doorbell_automation.json").read_text()
    )
    sensor = "binary_sensor.front_doorbell"
    config["triggers"].append(
        {"trigger": "state", "entity_id": sensor, "to": "on", "id": sensor}
    )
    route = {sensor: {"camera_entity_id": "camera.front", "doorbell_name": "Front"}}
    for phone, doorbells in (("alice", route), ("bob", route), ("carol", {})):
        service = f"mobile_app_doorbell_companion_{phone}"
        async_mock_service(hass, "notify", service)
        entity = f"sensor.subscription_{phone}"
        entity_sources(hass)[entity] = {"domain": "mobile_app"}
        hass.states.async_set(
            entity,
            "1",
            {
                "doorbell_companion_subscription": {
                    "service": f"notify.{service}",
                    "user_id": phone,
                    "doorbells": doorbells,
                }
            },
        )
    calls = async_capture_events(hass, "doorbell_companion_call")
    owners = async_capture_events(hass, "doorbell_companion_owner")
    sends = async_capture_events(hass, "doorbell_companion_send_call")

    # The ring waits up to 65 seconds, so wait for events instead of async_block_till_done, and send
    # each request once the automation has registered its next wait.
    registered = {}
    sequence = iter(range(1, 1_000_000))
    listen = EventBus.async_listen

    def recording_listen(bus, event_type, *args, **kwargs):
        registered[event_type] = next(sequence)
        return listen(bus, event_type, *args, **kwargs)

    monkeypatch.setattr(EventBus, "async_listen", recording_listen)
    assert await async_setup_component(hass, "automation", {"automation": [config]})
    fired = 0

    async def until(predicate):
        async with asyncio.timeout(2):
            while not predicate():
                await asyncio.sleep(0)

    async def listening(action):
        await until(lambda: registered.get(f"doorbell_companion_{action}", 0) > fired)

    async def request(action, ring, phone, user, camera="camera.other"):
        nonlocal fired
        await listening(action)
        fired = next(sequence)
        hass.bus.async_fire(
            f"doorbell_companion_{action}",
            {"ring_id": ring, "call_id": phone, "camera_entity_id": camera},
            context=Context(user_id=user),
        )

    # Nothing to decline without a ring in progress.
    hass.bus.async_fire(
        "doorbell_companion_decline",
        {"ring_id": "r20261223000000000000100001", "call_id": "c"},
        context=Context(user_id="carol"),
    )
    await hass.async_block_till_done()
    assert not calls

    hass.states.async_set(sensor, "off")
    hass.states.async_set(sensor, "on")
    await until(lambda: len(sends) == 2)
    ring = sends[0].data["ring_id"]

    await request("decline", ring, "c", "carol")
    await request("answer", ring, "c", "carol")
    await request("answer", ring, "x", None)
    await listening("answer")
    assert not calls and not owners

    # A decline only silences that phone, and uses the ring's camera.
    await request("decline", ring, "a", "alice")
    await until(lambda: calls)
    assert [c.data for c in calls] == [
        {
            "action": "declined",
            "camera_entity_id": "camera.front",
            "ring_id": ring,
            "call_id": "a",
        }
    ]

    await request("answer", ring, "b", "bob")
    await until(lambda: len(calls) == 2 and owners)
    assert calls[-1].data["action"] == "answered"
    assert calls[-1].data["camera_entity_id"] == "camera.front"
    assert owners[-1].data["participants"] == ["b"]

    # Requests from outside the ring, or with another user's call ID, are ignored silently.
    before = len(owners)
    await request("check", ring, "c", "carol")
    await request("leave", ring, "b", "alice")
    await listening("check")
    assert len(owners) == before
    assert calls[-1].data["action"] == "answered"

    await request("join", ring, "a2", "alice")
    await until(lambda: owners[-1].data["participants"] == ["b", "a2"])
    await request("leave", ring, "b", "bob")
    await until(lambda: owners[-1].data["participants"] == ["a2"])
    await request("leave", ring, "a2", "alice")
    await until(lambda: owners[-1].data["participants"] == [] and calls[-1].data["action"] == "ended")
    assert calls[-1].data == {**calls[-2].data, "action": "ended"}
    await hass.services.async_call(
        "automation", "turn_off", {"entity_id": "all"}, blocking=True
    )
