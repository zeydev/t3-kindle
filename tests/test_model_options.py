"""Offline model picker tests. All configuration, CLI and HTTP peers are stubs."""
import io
import json
import runpy
import tempfile
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import urlencode

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    # Import an isolated copy because the server creates its own token at import.
    script = Path(tmp) / "companion.py"
    script.write_bytes((root / "companion.py").read_bytes())
    handler = runpy.run_path(str(script))["H"]
    g = handler.do_POST.__globals__
    h = object.__new__(handler)
    h.send_json = lambda obj, *args: obj
    h.request = SimpleNamespace(settimeout=lambda _: None)
    settings = {
        "favorites": [{"provider": "custom", "model": "advanced"},
                      {"provider": "custom", "model": "deleted"}],
        "providerInstances": {"custom": {"driver": "testDriver", "icon": "acp-goose", "enabled": True}},
        "preferences": {"custom": {"favoriteModels": [], "modelOrder": ["base", "hidden"],
                                   "hiddenModels": ["hidden"]}},
    }
    g["load_settings_bits"] = lambda: settings
    g["cached_swr"] = lambda *args, **kw: [{"providerInstanceId": "custom", "model": "old"}]
    choices = [{"id": "auto", "label": "Auto", "isDefault": True},
               {"id": "ultra", "label": "Ultra", "description": "More usage", "internal": "redact"}]
    desc = [{"id": "effort", "type": "select", "label": "Reasoning",
             "currentValue": "auto", "options": choices},
            {"id": "fast", "type": "boolean", "label": "Fast", "currentValue": False},
            {"id": "unsafe", "type": "text", "label": "redact"}]
    providers = [
        {"instanceId": "custom", "driver": "testDriver", "enabled": True,
         "models": [{"slug": "base"}, {"slug": "hidden"},
                    {"slug": "advanced", "name": "New model", "capabilities": {"optionDescriptors": desc}},
                    {"slug": "unseen"}]},
        {"instanceId": "off", "driver": "testDriver", "enabled": False,
         "models": [{"slug": "disabled"}]},
    ]

    def snapshot(tag, payload, **kwargs):
        assert tag == "subscribeServerConfig" and payload == {"omitKeybindings": True}
        return [[{"config": {"providers": providers}, "private": "redact"}]]

    g["_t3_ws_rpc"] = snapshot
    models = h.api_models()["models"]
    assert [m["model"] for m in models] == ["advanced", "base", "unseen"]
    assert "redact" not in json.dumps(models)
    assert all(m["icon"] == "acp-goose" for m in models)
    advanced = models[0]
    assert advanced["label"] == "New model" and advanced["favorite"]
    assert advanced["efforts"] == ["auto", "ultra"] and advanced["effortOption"] == "effort"
    assert advanced["optionDescriptors"][0]["options"][1]["description"] == "More usage"
    assert advanced["optionDescriptors"][1]["currentValue"] is False
    assert models[1]["efforts"] == []
    args_seen = []
    selected = [{"id": "fast", "value": False}, {"id": "effort", "value": "ultra"}]

    def cli(args, **kw):
        args_seen.append(args)
        response = {"threadId": "test", "model": "advanced", "instanceId": "custom",
                    "options": selected if "--option" in args else []}
        return SimpleNamespace(returncode=0, stdout=json.dumps(response), stderr="")

    g["run_t3"] = cli

    def post(endpoint, model="advanced", **form):
        data = urlencode(dict(projectId="p", text="dummy", provider="custom", model=model, **form)).encode()
        h.path = "/api/" + endpoint
        h.rfile = io.BytesIO(data)
        h.headers = {"Authorization": "Bearer " + g["TOKEN"], "Content-Length": str(len(data))}
        return h.do_POST()

    for route in ["threads", "t/test/configure"]:
        result = post(route, options=json.dumps(selected))
        assert result["ok"], result
        assert args_seen[-1][-4:] == ["--option", "fast=false", "--option", "effort=ultra"]
        if route != "threads":
            assert result["options"] == selected
        before = len(args_seen)
        for invalid in ["{", "null", "{}", "[{}]", json.dumps(selected * 2),
                        '[{"id":"fast","value":0}]', '[{"id":"effort","value":"unknown"}]']:
            assert not post(route, options=invalid)["ok"]
        assert not post(route, model="base", options=json.dumps(selected))["ok"]
        assert len(args_seen) == before
        assert post(route, optionId="fast", optionValue="true")["ok"]
        assert args_seen[-1][-2:] == ["--option", "fast=true"]
    assert post("t/test/configure", options="[]")["options"] == []
    assert "--option" not in args_seen[-1]
    # Exercise the HTTP route with a populated old catalog and changed settings.
    h.path = "/api/models?fresh=1"
    h.send_json = lambda obj, code=200: (code, obj)
    g["_load_settings_bits"] = lambda: {
        **settings, "preferences": {"custom": {"favoriteModels": [], "hiddenModels": ["base"]}}}
    providers[0]["models"].append({"slug": "fresh"})
    code, new = h.do_GET()
    assert code == 200
    assert [m["model"] for m in new["models"]] == ["advanced", "hidden", "unseen", "fresh"]
    assert h.api_models() == (200, new)
    assert g["cache"]["settingsbits"][1]["preferences"]["custom"]["hiddenModels"] == ["base"]
    providers.clear()
    assert h._build_models_payload()["models"] == []

    def offline(*args, **kw):
        raise TimeoutError

    g["_t3_ws_rpc"] = offline
    code, error = h.do_GET()
    assert code == 503 and "unavailable" in error["note"] and "models" not in error
    assert h.api_models() == (200, new)
    fallback = h._build_models_payload()["models"]
    assert "old" in {m["model"] for m in fallback}
    assert all(m["optionDescriptors"] == [] for m in fallback)
    print("PASS live and offline catalogs, dynamic options, false, reset, both POST routes and validation")
