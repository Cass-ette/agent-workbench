import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError, URLError


BACKEND_PATH = Path(__file__).resolve().parents[1] / "backend" / "workbench_backend.py"
SPEC = importlib.util.spec_from_file_location("claude_cchp_gateway_backend", BACKEND_PATH)
BACKEND = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BACKEND)


class GatewayProfileTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        root = Path(self.temporary.name)
        BACKEND.TEST_ROOT = root / "test"
        BACKEND.CONFIG_DIR = BACKEND.TEST_ROOT / "config"
        BACKEND.WORKSPACE = BACKEND.TEST_ROOT / "workspace"
        BACKEND.KEY_FILE = BACKEND.TEST_ROOT / "free-key"
        BACKEND.KEY_DIR = BACKEND.TEST_ROOT / "keys"
        BACKEND.PROFILE_INDEX = BACKEND.TEST_ROOT / "key-profiles.json"
        BACKEND.WORKSPACE_INDEX = BACKEND.TEST_ROOT / "workspaces.json"
        BACKEND.LAST_LAUNCH = BACKEND.TEST_ROOT / "last-launch.json"
        BACKEND.MANAGER_LAST_LAUNCH = BACKEND.TEST_ROOT / "manager-last-launch.json"
        BACKEND.SETTINGS = BACKEND.CONFIG_DIR / "settings.json"
        BACKEND.EMPTY_MCP = BACKEND.TEST_ROOT / "empty-mcp.json"
        BACKEND.CODEX_HOME_ROOT = BACKEND.TEST_ROOT / "codex"
        BACKEND.CLAUDE_BRANCH_ROOT = BACKEND.TEST_ROOT / "claude-branches"
        BACKEND.GATEWAY_CONFIG = BACKEND.TEST_ROOT / "gateway.json"
        self.addCleanup(self.temporary.cleanup)

    def test_profiles_store_and_update_their_gateway_independently(self):
        first_gateway = "https://first.example.test"
        second_gateway = "https://second.example.test"
        first_key = "test-key-profile-0000000000000001"
        second_key = "test-key-profile-0000000000000002"
        with patch.object(BACKEND, "fetch_models", return_value=["model-a"]) as fetch:
            first = BACKEND.save_profile_key("First", first_key, first_gateway)
            second = BACKEND.save_profile_key("Second", second_key, second_gateway)
        self.assertEqual(fetch.call_args_list[0].args, (first_key, first_gateway))
        self.assertEqual(fetch.call_args_list[1].args, (second_key, second_gateway))

        profiles = {profile["id"]: profile for profile in BACKEND.load_profiles()}
        self.assertEqual(profiles[first["id"]]["gateway"], first_gateway)
        self.assertEqual(profiles[second["id"]]["gateway"], second_gateway)

        with patch.object(BACKEND, "fetch_models", return_value=["model-a"]), \
                patch("sys.stdin", io.StringIO(json.dumps({"url": second_gateway}))):
            BACKEND.set_profile_gateway_from_stdin(first["id"])
        updated = {profile["id"]: profile for profile in BACKEND.load_profiles()}
        self.assertEqual(updated[first["id"]]["gateway"], second_gateway)
        self.assertEqual(updated[second["id"]]["gateway"], second_gateway)

    def test_legacy_string_profiles_use_the_saved_default_gateway(self):
        BACKEND.KEY_DIR.mkdir(parents=True)
        key_file = BACKEND.KEY_DIR / "p-legacy.key"
        key_file.write_text("test-key-legacy-000000000000000001\n")
        key_file.chmod(0o600)
        BACKEND.PROFILE_INDEX.write_text(json.dumps({"p-legacy": "Legacy profile"}))
        BACKEND.save_gateway("https://default.example.test")

        profiles = BACKEND.load_profiles()
        self.assertEqual(profiles[0]["gateway"], "https://default.example.test")
        self.assertEqual(profiles[0]["model_catalog_url"], "")

    def test_rename_keeps_identity_even_if_old_name_is_reused(self):
        saved = BACKEND.save_profile_key("First", "one-secret", "https://one.test", read_models=False)
        profile_id = saved["id"]
        key_path = BACKEND.KEY_DIR / (profile_id + ".key")
        before = key_path.stat().st_mtime_ns
        def rename(name):
            request = {"name": name, "url": saved["gateway"], "read_models": False}
            with patch("sys.stdin", io.StringIO(json.dumps(request))), patch("sys.stdout", io.StringIO()) as out:
                BACKEND.set_profile_gateway_from_stdin(profile_id)
                self.assertNotIn("one-secret", out.getvalue())
        with patch.object(BACKEND, "fetch_models", side_effect=AssertionError("no network on rename")):
            rename(" Renamed ")
            another = BACKEND.save_profile_key("First", "new-secret", "https://two.test", read_models=False)
            self.assertNotEqual(another["id"], profile_id)
            with self.assertRaisesRegex(RuntimeError, "同名"):
                rename("First")
        profiles = {p["id"]: p for p in BACKEND.load_profiles()}
        self.assertEqual(profiles[profile_id]["name"], "Renamed")
        self.assertEqual(BACKEND.read_profile_key(profiles[profile_id]), "one-secret")
        self.assertEqual(key_path.stat().st_mtime_ns, before)
        self.assertEqual(BACKEND.read_profile_key(profiles[another["id"]]), "new-secret")

    def test_replace_key_is_atomic_does_not_change_address_or_disclose_it(self):
        saved = BACKEND.save_profile_key("One", "old-secret", "https://one.test", read_models=False,
                                          model_catalog_url="https://catalog.test/models")
        profile = BACKEND.load_profiles()[0]
        index = BACKEND.PROFILE_INDEX.read_bytes()
        def replace(**values):
            request = dict(url=saved["gateway"], key="new-secret", model_catalog_url=saved["model_catalog_url"])
            request.update(values)
            with patch("sys.stdin", io.StringIO(json.dumps(request))), patch("sys.stdout", io.StringIO()) as out:
                BACKEND.replace_profile_key_from_stdin(saved["id"])
                self.assertNotIn("secret", out.getvalue())
        with patch.object(BACKEND, "fetch_models", side_effect=RuntimeError("401")) as fetch:
            for changed in (dict(key="bad key"), dict(url="https://another.test"), dict(model_catalog_url="")):
                with self.assertRaises(RuntimeError):
                    replace(**changed)
            fetch.assert_not_called()
            with self.assertRaisesRegex(RuntimeError, "401"):
                replace()
            fetch.assert_called_once_with("new-secret", saved["gateway"], model_catalog_url=saved["model_catalog_url"], effort_levels={})
        self.assertEqual(BACKEND.read_profile_key(profile), "old-secret")
        replace(read_models=False)
        self.assertEqual(BACKEND.read_profile_key(profile), "new-secret")
        self.assertEqual(profile["path"].stat().st_mode & 0o777, 0o600)
        self.assertEqual(BACKEND.PROFILE_INDEX.read_bytes(), index)
        self.assertNotIn(b"secret", index)

    def test_project_navigator_uses_private_roots_and_hides_archived_projects(self):
        history = BACKEND.history_module()
        sid = "01a1ec86-bf14-70f2-8144-874b179beb72"
        path = BACKEND.CODEX_HOME_ROOT / "p-history/sessions" / f"rollout-test-{sid}.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"type": "session_meta", "payload": {"id": sid, "cwd": "/work/project"}}))
        project = history.create_project("Design", None, BACKEND.TEST_ROOT)
        ref = history._session_ref("codex", path)
        history.assign_session_project(ref, project["id"], BACKEND.TEST_ROOT)
        def rows():
            with patch.object(BACKEND, "global_history_roots", side_effect=AssertionError("no global scan")), \
                    patch.object(BACKEND, "local_agy_rows", return_value=[]) as agy, patch("sys.stdout", io.StringIO()) as out:
                BACKEND.history_list(navigator_models={})
                self.assertFalse(agy.call_args.kwargs["include_system"])
                return json.loads(out.getvalue())["sessions"]
        (row,) = rows()
        self.assertEqual(row["project_path"], "Design")
        self.assertNotIn("preview", row)
        history.set_project_archived(project["id"], True, BACKEND.TEST_ROOT)
        self.assertEqual(rows(), [])
        self.assertTrue(path.exists())

    def test_only_one_unambiguous_native_history_file_can_bind_a_tab(self):
        first = Path("/tmp/01a1ec86-bf14-70f2-8144-874b179beb72.db")
        second = Path("/tmp/8123cb5e-1984-435a-9803-976796d3075c.db")
        files = {2: [first], 3: [first, second], 4: [Path("/tmp/not-a-session.db")]}
        with patch.object(BACKEND, "terminal_history_files", return_value=files):
            self.assertEqual(BACKEND.terminal_tab_refs([2, 3, 4], "agy"),
                             {"2": BACKEND.history_module()._session_ref("agy", first)})

    def test_new_claude_terminal_passes_explicit_session_id_without_resume(self):
        saved = BACKEND.save_profile_key("One", "local-secret", "https://one.test", read_models=False)
        sid = "01a1ec86-bf14-70f2-8144-874b179beb72"
        with patch.object(BACKEND, "CLAUDE", BACKEND_PATH), patch.object(BACKEND.os, "chdir"), \
                patch.object(BACKEND.os, "execve") as execute, patch("sys.stdout", io.StringIO()):
            BACKEND.launch_profile(saved["id"], "model", str(BACKEND.WORKSPACE), "new", session_id=sid)
        args = execute.call_args.args[1]
        self.assertEqual(args[-2:], ["--session-id", sid])
        self.assertNotIn("--resume", args)
        self.assertNotIn("local-secret", " ".join(args))

    def test_history_archive_api_defaults_to_active_but_keeps_archived_resolvable(self):
        session_id = "01a1ec86-bf14-70f2-8144-874b179beb72"
        path = BACKEND.CODEX_HOME_ROOT / "p-history/sessions" / f"rollout-test-{session_id}.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text("\n".join(map(json.dumps, [
            {"type": "session_meta", "payload": {"id": session_id, "cwd": "/work/project"}},
            {"type": "response_item", "payload": {"role": "user", "content": "archive me"}},
        ])))
        def listing(**kwargs):
            with patch("sys.stdout", io.StringIO()) as output:
                BACKEND.history_list(**kwargs)
            return json.loads(output.getvalue())["sessions"]
        row = listing()[0]
        payload = {"history_ref": row["history_ref"], "history_id": session_id, "client": "codex", "archived": True}
        with patch.object(BACKEND, "global_history_roots", return_value=([], [])), \
                patch("sys.stdin", io.StringIO(json.dumps(payload))), patch("sys.stdout", io.StringIO()):
            BACKEND.archive_history_from_stdin()
        self.assertEqual(listing(), [])
        self.assertTrue(listing(include_archived=True)[0]["archived"])
        self.assertTrue(path.is_file())
        payload["history_id"] = "8123cb5e-1984-435a-9803-976796d3075c"
        with patch.object(BACKEND, "global_history_roots", return_value=([], [])), \
                patch("sys.stdin", io.StringIO(json.dumps(payload))), self.assertRaises(ValueError):
            BACKEND.archive_history_from_stdin()

    def test_independent_catalog_is_saved_used_for_refresh_and_not_written_to_codex_route(self):
        gateway = "https://gateway.test/api/v1"
        catalog_url = "https://gateway.test/api/paas/v4/models"
        paths = []
        def respond(request, **kwargs):
            paths.append(request.full_url)
            self.assertEqual(request.full_url, catalog_url + "?limit=1000")
            return io.BytesIO(b'{"data":[{"id":"glm-test"}]}')
        with patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.side_effect = respond
            saved = BACKEND.save_profile_key("Separate", "dummy", gateway, model_catalog_url=catalog_url)
            with patch("sys.stdout", io.StringIO()) as out:
                BACKEND.profile_models(saved["id"])
            self.assertEqual(json.loads(out.getvalue())["models"], ["glm-test"])
        profile = BACKEND.load_profiles()[0]
        self.assertEqual(profile["model_catalog_url"], catalog_url)
        home = BACKEND.codex_config(profile["id"], "glm-test", profile["gateway"])
        config = (home/"config.toml").read_text()
        self.assertIn('base_url = "' + gateway + '"', config)
        self.assertNotIn(catalog_url, config)
        self.assertEqual(len(paths), 2)

    def test_editing_connections_keeps_key_id_unknown_metadata_and_can_reset_catalog(self):
        catalog_url = "https://gateway.test/catalog/models"
        saved = BACKEND.save_profile_key("Editable", "dummy", "https://gateway.test/api/v1", read_models=False, model_catalog_url=catalog_url)
        key_path = BACKEND.KEY_DIR/(saved["id"] + ".key")
        before = (key_path.read_bytes(), key_path.stat().st_mtime_ns)
        index = json.loads(BACKEND.PROFILE_INDEX.read_text())
        index[saved["id"]]["future_setting"] = "preserve"
        BACKEND.PROFILE_INDEX.write_text(json.dumps(index))
        for request, expected in (({"url":"https://gateway.test/other", "read_models":False}, catalog_url),
                                  ({"url":"https://gateway.test/other", "read_models":False, "model_catalog_url":""}, "")):
            with patch.object(BACKEND, "fetch_models", side_effect=AssertionError("explicit skip must not query")), \
                    patch("sys.stdin", io.StringIO(json.dumps(request))), patch("sys.stdout", io.StringIO()):
                BACKEND.set_profile_gateway_from_stdin(saved["id"])
            self.assertEqual(BACKEND.load_profiles()[0]["model_catalog_url"], expected)
            self.assertEqual(json.loads(BACKEND.PROFILE_INDEX.read_text())[saved["id"]]["future_setting"], "preserve")
        self.assertEqual((key_path.read_bytes(), key_path.stat().st_mtime_ns), before)

    def test_catalog_validation_and_failures_do_not_probe_other_routes_or_save_changes(self):
        for url in ("https://key@gateway.test/models", "https://gateway.test/models?key=x", "http://gateway.test/models", "file:///tmp/models"):
            with self.subTest(url=url), patch.object(BACKEND, "fetch_models") as fetch, self.assertRaises(RuntimeError):
                BACKEND.save_profile_key("Unsafe", "dummy", "https://gateway.test", read_models=False, model_catalog_url=url)
            fetch.assert_not_called()
        endpoint = "https://gateway.test/catalog/models"
        self.assertEqual(BACKEND.gateway_model_urls("https://gateway.test/api/v1", endpoint), [endpoint])
        self.assertEqual(BACKEND.normalize_model_catalog_url("https://gateway.test/v1"), "https://gateway.test/v1")
        with patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.side_effect = lambda req, **kw: (_ for _ in ()).throw(HTTPError(req.full_url, 404, "missing", {}, None))
            catalog = BACKEND.model_catalog("dummy", "https://gateway.test/api/v1", model_catalog_url=endpoint)
            self.assertEqual(catalog["models"], [])
            self.assertEqual(build.return_value.open.call_count, 1)
        saved = BACKEND.save_profile_key("Keep", "dummy", "https://gateway.test", read_models=False)
        before = BACKEND.PROFILE_INDEX.read_bytes()
        with patch.object(BACKEND, "fetch_models", side_effect=RuntimeError("HTTP 401")), \
                patch("sys.stdin", io.StringIO(json.dumps({"url":"https://other.test", "model_catalog_url":endpoint}))):
            with self.assertRaisesRegex(RuntimeError, "401"):
                BACKEND.set_profile_gateway_from_stdin(saved["id"])
        self.assertEqual(BACKEND.PROFILE_INDEX.read_bytes(), before)

    def test_default_catalog_survives_legacy_gateway_updates(self):
        BACKEND.save_gateway("https://gateway.test/api/v1", "https://gateway.test/api/paas/v4/models")
        BACKEND.save_gateway("https://gateway.test/next")
        self.assertEqual(BACKEND.default_model_catalog_url(), "https://gateway.test/api/paas/v4/models")
        BACKEND.save_gateway("https://gateway.test/next", "")
        self.assertEqual(BACKEND.default_model_catalog_url(), "")

    def test_pricing_model_cache_tracks_catalog_changes_and_keeps_legacy_shared_cache(self):
        saved = BACKEND.save_profile_key("Catalog cache", "dummy", "https://gateway.test/api/v1", read_models=False)
        profile_id = saved["id"]
        path = BACKEND.TEST_ROOT / "pricing" / (profile_id + "-models.json")
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"gateway": saved["gateway"], "models": ["shared-model"], "fetched_at": BACKEND.time.time()}))
        with patch.object(BACKEND, "pricing_service") as service, patch.object(BACKEND, "fetch_models") as fetch, patch("sys.stdout", io.StringIO()):
            service.return_value.profiles = []
            service.return_value.snapshot.side_effect = lambda _id, models: {"models": models}
            BACKEND.profile_pricing(profile_id)
            fetch.assert_not_called()
            self.assertEqual(service.return_value.snapshot.call_args.args, (profile_id, ["shared-model"]))

            endpoint = "https://gateway.test/separate/models"
            index = json.loads(BACKEND.PROFILE_INDEX.read_text())
            index[profile_id]["model_catalog_url"] = endpoint
            BACKEND.PROFILE_INDEX.write_text(json.dumps(index))
            fetch.return_value = ["separate-model"]
            BACKEND.profile_pricing(profile_id)
            fetch.assert_called_once_with("dummy", saved["gateway"], endpoint)
            self.assertEqual(json.loads(path.read_text())["model_catalog_url"], endpoint)

            fetch.reset_mock()
            BACKEND.profile_pricing(profile_id)
            fetch.assert_not_called()
            self.assertEqual(service.return_value.snapshot.call_args.args, (profile_id, ["separate-model"]))

    def test_remove_profile_deletes_key_but_preserves_legacy_files_and_history(self):
        with patch.object(BACKEND, "fetch_models", return_value=["model-a"]):
            removed = BACKEND.save_profile_key("Remove me", "test-key-remove-000000000000000001")
            kept = BACKEND.save_profile_key("Keep me", "test-key-keep-0000000000000000001")

        billing_dir = BACKEND.TEST_ROOT / "billing"
        billing_dir.mkdir()
        billing = billing_dir / (removed["id"] + ".json")
        backup = billing_dir / (removed["id"] + ".json.bak")
        billing.write_text('{"token":"billing-secret"}')
        backup.write_text('{"token":"old-billing-secret"}')
        history = BACKEND.CONFIG_DIR / "projects/demo/session.jsonl"
        history.parent.mkdir(parents=True)
        history.write_text('{"title":"kept history"}\n')

        output = io.StringIO()
        with patch("sys.stdout", output):
            BACKEND.remove_profile_key(removed["id"])

        result = json.loads(output.getvalue())
        profiles = {item["id"]: item for item in BACKEND.load_profiles()}
        self.assertTrue(result["removed"])
        self.assertEqual(result["name"], "Remove me")
        self.assertNotIn(removed["id"], profiles)
        self.assertIn(kept["id"], profiles)
        self.assertFalse((BACKEND.KEY_DIR / (removed["id"] + ".key")).exists())
        self.assertTrue(billing.exists())
        self.assertTrue(backup.exists())
        self.assertTrue(history.is_file())

    def test_default_key_cannot_be_removed(self):
        BACKEND.KEY_FILE.parent.mkdir(parents=True)
        BACKEND.KEY_FILE.write_text("default-test-key-000000000000000001\n")

        with self.assertRaisesRegex(RuntimeError, "默认免费配置"):
            BACKEND.remove_profile_key("free")

        self.assertTrue(BACKEND.KEY_FILE.is_file())

    def test_refuses_to_follow_a_profile_key_symlink(self):
        with patch.object(BACKEND, "fetch_models", return_value=["model-a"]):
            profile = BACKEND.save_profile_key("Linked", "test-key-linked-000000000000000001")
        key_path = BACKEND.KEY_DIR / (profile["id"] + ".key")
        key_path.unlink()
        target = BACKEND.TEST_ROOT / "outside.key"
        target.write_text("must stay")
        key_path.symlink_to(target)

        with self.assertRaisesRegex(RuntimeError, "符号链接"):
            BACKEND.remove_profile_key(profile["id"])

        self.assertEqual(target.read_text(), "must stay")
        self.assertIn(profile["id"], {item["id"] for item in BACKEND.load_profiles()})

    def test_gateway_url_rejects_credentials_and_remote_http(self):
        for url in ("http://example.test", "https://user:secret@example.test"):
            with self.subTest(url=url), self.assertRaises(RuntimeError):
                BACKEND.normalize_gateway(url)
        self.assertEqual(BACKEND.normalize_gateway("http://127.0.0.1:8123/v1"), "http://127.0.0.1:8123")

    def test_model_list_supports_bearer_only_api(self):
        def respond(request, **kwargs):
            if request.get_header("X-api-key") == "test-key":
                raise HTTPError(request.full_url, 401, "Bearer required", {}, None)
            self.assertEqual(request.full_url, "https://api.example.test/v1/models")
            self.assertEqual(request.get_header("Authorization"), "Bearer test-key")
            return io.BytesIO(b'{"data":[{"id":"model-a"}]}')

        with patch.object(BACKEND, "build_opener") as build:
            opener = build.return_value
            opener.open.side_effect = respond
            self.assertEqual(BACKEND.fetch_models("test-key", "https://api.example.test"), ["model-a"])
            self.assertEqual(opener.open.call_count, 2)

    def test_catalog_and_launch_share_system_proxy_even_with_no_proxy(self):
        proxy = "http://127.0.0.1:18080"
        gateway = BACKEND.normalize_gateway("https://gateway.test/v1")
        with patch.dict(BACKEND.os.environ, {"NO_PROXY": "localhost,.private.test"}, clear=True), \
                patch.object(BACKEND.urlrequest, "getproxies_macosx_sysconf", create=True, return_value={"https": proxy}), \
                patch.object(BACKEND.urlrequest, "proxy_bypass_macosx_sysconf", create=True, return_value=False), \
                patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.return_value = io.BytesIO(b'{"data":[]}')
            BACKEND.fetch_models("dummy", gateway)
            self.assertEqual(build.call_args.args[0].proxies, {"https": proxy})
            self.assertEqual(build.return_value.open.call_args.args[0].full_url, "https://gateway.test/v1/models?limit=1000")
            _, claude = BACKEND.build_launch("dummy", "model", gateway=gateway)
            codex = BACKEND.codex_environment(BACKEND.TEST_ROOT, "dummy", gateway)
            for env in (claude, codex):
                self.assertEqual(env["HTTPS_PROXY"], proxy)
                self.assertIn(".private.test", env["NO_PROXY"])
            self.assertNotIn("HTTPS_PROXY", BACKEND.os.environ)

    def test_proxy_selection_respects_actual_catalog_host_and_bypass(self):
        proxy = "http://127.0.0.1:18080"
        env = {"https_proxy": proxy, "NO_PROXY": ".private.test", "no_proxy": "skip.test"}
        with patch.dict(BACKEND.os.environ, env, clear=True), patch.object(BACKEND, "build_opener") as build:
            for host in ("localhost", "127.0.0.2", "[::1]", "api.private.test", "skip.test"):
                BACKEND.catalog_opener("https://" + host + "/models")
                self.assertEqual(build.call_args.args[0].proxies, {})
            build.return_value.open.return_value = io.BytesIO(b'{"data":[]}')
            BACKEND.fetch_models("dummy", "http://localhost:8081", "https://catalog.test/models")
            self.assertEqual(build.call_args.args[0].proxies, {"https": proxy})
        with patch.object(BACKEND.urlrequest, "getproxies_macosx_sysconf", create=True, return_value={"https": proxy}), \
                patch.object(BACKEND.urlrequest, "proxy_bypass_macosx_sysconf", create=True, return_value=True):
            self.assertIsNone(BACKEND.gateway_proxy("https://bypass.test", {}))
            self.assertEqual(BACKEND.gateway_proxy("https://gateway.test", {"ALL_PROXY": "http://explicit.test"}),
                             "http://explicit.test")

    def test_catalog_timeout_reports_proxy_hint_without_raw_exception(self):
        with patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.side_effect = URLError(TimeoutError("private-value"))
            with self.assertRaisesRegex(RuntimeError, "超时.*代理") as error:
                BACKEND.fetch_models("dummy", "https://gateway.test")
            self.assertNotIn("private-value", str(error.exception))

    def test_catalog_extracts_only_supported_native_levels_without_an_extra_request(self):
        payload = {"data": [
            {"id": "deepseek-v4-pro", "effort": {"supported_levels": ["low", "high", "max"]}},
            {"id": "manual", "reasoning_effort": "high"},
            {"id": "objects", "supportedReasoningEfforts": [{"reasoningEffort": "high"}, {"effort": "low"}, "high", "bad\ntext"]},
            {"id": "empty", "supported_reasoning_efforts": []},
        ]}
        with patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.return_value = io.BytesIO(json.dumps(payload).encode())
            catalog = BACKEND.model_catalog("dummy", "https://gateway.test")
            self.assertEqual(build.return_value.open.call_count, 1)
        self.assertEqual(catalog["effort_levels"], {"deepseek-v4-pro": ["low", "high", "max"],
                                                   "objects": ["low", "high"], "empty": []})

    def test_generic_api_prefixes_are_preserved_for_client_endpoints(self):
        for path in ("", "/v1", "/proxy/v1", "/api/paas/v4", "/tenant/anthropic", "/v2%2Ftenant/v1"):
            with self.subTest(path=path):
                base = "https://gateway.test" + path
                normalized = BACKEND.normalize_gateway(base + "/")
                expected = "https://gateway.test" if path == "/v1" else base
                self.assertEqual(normalized, expected)
                api = base if path else base + "/v1"
                self.assertEqual(BACKEND.gateway_api_base(normalized), api)
                _, env = BACKEND.build_launch("dummy", "manual-model", gateway=normalized)
                self.assertEqual(env["ANTHROPIC_BASE_URL"], api[:-3] if api.endswith("/v1") else api)
                home = BACKEND.codex_config("test", "manual-model", normalized)
                self.assertIn('base_url = ' + json.dumps(api), (home / "config.toml").read_text())
        for url in ("https://gateway.test:0/api", "https://gateway.test:99999/api", "https://gateway.test/api?q=x", "https://gateway.test/api#x"):
            with self.subTest(url=url), self.assertRaises((RuntimeError, ValueError)):
                BACKEND.normalize_gateway(url)

    def test_catalog_uses_custom_path_and_only_falls_back_when_unsupported(self):
        requests = []
        def respond(request, **kwargs):
            requests.append(request.full_url)
            if "/v1/models" not in request.full_url:
                raise HTTPError(request.full_url, 404, "not supported", {}, None)
            return io.BytesIO(b'{"models":[{"name":"manual-model"}]}')
        with patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.side_effect = respond
            self.assertEqual(BACKEND.fetch_models("dummy", "https://gateway.test/custom"), ["manual-model"])
        self.assertEqual(requests, ["https://gateway.test/custom/models?limit=1000", "https://gateway.test/custom/v1/models?limit=1000"])

    def test_missing_catalog_allows_save_but_auth_redirect_and_network_failures_stay_visible(self):
        with patch.object(BACKEND, "build_opener") as build:
            build.return_value.open.side_effect = lambda req, **kw: (_ for _ in ()).throw(HTTPError(req.full_url, 404, "missing", {}, None))
            saved = BACKEND.save_profile_key("Manual gateway", "local-key", "https://gateway.test/custom")
        self.assertEqual(saved["models"], [])
        self.assertIn("尚未验证", saved["catalog_notice"])
        self.assertEqual(BACKEND.read_profile_key(next(p for p in BACKEND.load_profiles() if p["id"] == saved["id"])), "local-key")
        for status in (401, 403, 302, 500):
            with self.subTest(status=status), patch.object(BACKEND, "build_opener") as build:
                build.return_value.open.side_effect = lambda req, **kw: (_ for _ in ()).throw(HTTPError(req.full_url, status, "private-key", {}, None))
                with self.assertRaises(RuntimeError) as error:
                    BACKEND.model_catalog("private-key", "https://gateway.test/custom")
                self.assertNotIn("private-key", str(error.exception))
        with patch.object(BACKEND, "fetch_models", side_effect=OSError("offline")):
            with self.assertRaises(OSError):
                BACKEND.model_catalog("dummy", "https://gateway.test")

    def test_explicit_skip_sends_no_metadata_request_and_manual_launch_does_not_require_catalog(self):
        with patch.object(BACKEND, "fetch_models", side_effect=AssertionError("must not read metadata")):
            saved = BACKEND.save_profile_key("Offline", "dummy", "https://gateway.test/proxy/v1", read_models=False)
            self.assertIn("已跳过", saved["catalog_notice"])
            executable = BACKEND.TEST_ROOT / "fake-codex"
            executable.write_text("")
            BACKEND.WORKSPACE.mkdir(exist_ok=True)
            with patch.object(BACKEND, "CODEX", executable), patch.object(BACKEND.os, "chdir"), patch.object(BACKEND.os, "execve") as launch:
                BACKEND.launch_codex_profile(saved["id"], "unlisted-model", str(BACKEND.WORKSPACE), "new")
            self.assertTrue(launch.called)
            self.assertIn('base_url = "https://gateway.test/proxy/v1"', next(BACKEND.CODEX_HOME_ROOT.glob("**/config.toml")).read_text())

    def test_usage_snapshot_aggregates_client_records_without_duplicate_assistant_rows(self):
        claude_file = BACKEND.CONFIG_DIR / "projects" / "demo" / "session.jsonl"
        claude_file.parent.mkdir(parents=True)
        usage = {
            "input_tokens": 100,
            "cache_creation_input_tokens": 20,
            "cache_read_input_tokens": 30,
            "output_tokens": 7,
        }
        assistant = {"type": "assistant", "sessionId": "s1",
                     "message": {"id": "m1", "usage": usage}}
        claude_file.write_text(json.dumps(assistant) + "\n" + json.dumps(assistant) + "\n")
        codex_file = BACKEND.CODEX_HOME_ROOT / "p1" / "sessions" / "rollout.jsonl"
        codex_file.parent.mkdir(parents=True)
        codex_file.write_text(json.dumps({
            "type": "token_usage_record",
            "payload": {"turn_id": "t1", "usage": {
                "input_tokens": 50, "cached_input_tokens": 40,
                "output_tokens": 8, "reasoning_output_tokens": 2,
            }},
        }) + "\n")

        output = io.StringIO()
        with patch("sys.stdout", output):
            BACKEND.usage_snapshot()
        result = json.loads(output.getvalue())
        # The summary normalizes Claude's input_tokens by adding its cache buckets,
        # matching Codex's already-inclusive input count.
        self.assertEqual(result["input_tokens"], 200)
        self.assertEqual(result["output_tokens"], 15)
        self.assertEqual(result["cached_input_tokens"], 70)
        self.assertEqual(result["cache_creation_input_tokens"], 20)
        self.assertEqual(result["reasoning_output_tokens"], 2)
        self.assertEqual(result["requests"], 2)
        self.assertEqual(result["by_source"], {"claude": 1, "codex": 1})
        self.assertIsNone(result["estimated_cost"])


if __name__ == "__main__":
    unittest.main()
