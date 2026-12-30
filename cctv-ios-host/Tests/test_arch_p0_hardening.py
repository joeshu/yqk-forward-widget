import importlib.util
import ipaddress
import socket
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Sources"
PLUGINS = ROOT / "Plugins"
SCRIPTS = ROOT / "Scripts"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class ArchP0HardeningTests(unittest.TestCase):
    def test_arch1_python_token_and_builtins_isolated(self):
        pyhost = read(SOURCES / "PyHost.m")
        self.assertNotIn('setenv("CCTVHOST_CONTROL_TOKEN"', pyhost)
        self.assertNotIn('PyDict_SetItemString(builtins, "_pyhost_write"', pyhost)
        self.assertNotIn('PyDict_SetItemString(builtins, "_cctvhost_js_call"', pyhost)
        self.assertNotIn('PyDict_SetItemString(builtins, "_cctvhost_node_call"', pyhost)
        self.assertNotIn('PyDict_SetItemString(builtins, "_cctvhost_ffmpeg_call"', pyhost)
        self.assertIn("configure_host_capabilities", pyhost)

        hsr_path = SCRIPTS / "host_service_runtime.py"
        spec = importlib.util.spec_from_file_location("hsr_arch_test", hsr_path)
        hsr = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(hsr)
        sentinel = lambda *a: "ok"
        hsr.configure_host_capabilities({
            "control_token": "scoped-secret-token",
            "_cctvhost_js_call": sentinel,
        })
        self.assertEqual(hsr._host_control_token, "scoped-secret-token")
        self.assertIs(hsr.get_host_bridge("_cctvhost_js_call"), sentinel)

    def test_arch2_node_vm_and_new_function_hardened(self):
        node_host = read(PLUGINS / "node-plugin-host.cjs")
        self.assertIn("createHardenedSandbox", node_host)
        self.assertIn("codeGeneration:{strings:false,wasm:false}", node_host)
        self.assertNotIn("new Function('input','binaries'", node_host)
        self.assertNotIn("vm.runInNewContext(", node_host)

        adapter = read(ROOT / "JSPlugins" / "drpy" / "adapter.mjs")
        self.assertIn("安全策略拒绝明文 HTTP 远端规则", adapter)
        self.assertIn("JSON.parse(code)", adapter)

        js_rt = read(SOURCES / "JSPluginRuntime.m")
        self.assertIn("安全策略拒绝明文 HTTP 远端规则", js_rt)

    def test_arch3_pinned_ip_anti_rebinding_blocks_non_public_and_gaierror(self):
        hmu_path = PLUGINS / "host_media_url.py"
        spec = importlib.util.spec_from_file_location("hmu_arch_test", hmu_path)
        hmu = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(hmu)

        self.assertFalse(hmu.is_global_public_ip(ipaddress.ip_address("100.64.0.1")))
        self.assertFalse(hmu.is_global_public_ip(ipaddress.ip_address("::ffff:127.0.0.1")))
        self.assertTrue(hmu.is_global_public_ip(ipaddress.ip_address("1.1.1.1")))

        with self.assertRaises(ValueError):
            hmu.resolve_public_ips("localhost", 443)
        with self.assertRaises(ValueError):
            hmu.resolve_public_ips(
                "rebind.example", 443,
                resolver=lambda *a: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", 443))]
            )
        with self.assertRaises(ValueError):
            def fail_dns(*a):
                raise socket.gaierror("offline")
            hmu.resolve_public_ips("offline.example", 443, resolver=fail_dns)

        ips = hmu.resolve_public_ips(
            "cdn.example", 443,
            resolver=lambda *a: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("1.1.1.1", 443))]
        )
        self.assertEqual(ips, ["1.1.1.1"])

        # iOS VPN Fake-IP (198.18.0.0/15) is allowed when resolved from a domain,
        # while a raw 198.18.x.x IP literal remains blocked.
        fake_ips = hmu.resolve_public_ips(
            "proxy.example", 443,
            resolver=lambda *a: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("198.18.0.42", 443))]
        )
        self.assertEqual(fake_ips, ["198.18.0.42"])
        with self.assertRaises(ValueError):
            hmu.resolve_public_ips("198.18.0.42", 443)

        # 5G DNS64/NAT64 public IPv4 wrappers are allowed; private inner IPv4 stays blocked.
        self.assertTrue(hmu.is_global_public_ip(ipaddress.ip_address("64:ff9b::1.1.1.1")))
        self.assertTrue(hmu.is_global_public_ip(ipaddress.ip_address("64:ff9b:1::1.1.1.1")))
        self.assertFalse(hmu.is_global_public_ip(ipaddress.ip_address("64:ff9b::127.0.0.1")))
        self.assertFalse(hmu.is_global_public_ip(ipaddress.ip_address("64:ff9b:1::192.168.1.1")))

        relay = read(PLUGINS / "host_media_relay.py")
        self.assertIn("PinnedHTTPConnection", relay)
        self.assertIn("PinnedHTTPSConnection", relay)
        self.assertNotIn("_check_hostname", relay)
        self.assertNotIn("_check_hostname", read(PLUGINS / "host_media_url.py"))

        # Verify PinnedHTTPSHandler.https_open works when _check_hostname is absent (Python 3.13+)
        import urllib.request as _ur
        handler = hmu.PinnedHTTPSHandler()
        if hasattr(handler, "_check_hostname"):
            delattr(handler, "_check_hostname")
        captured = {}
        def fake_do_open(http_class, req, **kwargs):
            captured["cls"] = http_class
            captured["kwargs"] = kwargs
            return "ok"
        handler.do_open = fake_do_open
        self.assertEqual(handler.https_open(_ur.Request("https://1.1.1.1/test.m3u8")), "ok")
        self.assertIs(captured["cls"], hmu.PinnedHTTPSConnection)
        self.assertNotIn("check_hostname", captured["kwargs"])

    def test_arch4_and_5_root_decomposed_and_audio_session_unified(self):
        self.assertTrue((SOURCES / "RootHostUtilities.h").is_file())
        self.assertTrue((SOURCES / "RootHostUtilities.m").is_file())
        self.assertTrue((SOURCES / "HostAudioSessionCoordinator.h").is_file())
        self.assertTrue((SOURCES / "HostAudioSessionCoordinator.m").is_file())

        internal = read(SOURCES / "RootViewController_Internal.h")
        self.assertIn('#import "RootHostUtilities.h"', internal)
        self.assertIn('#import "HostAudioSessionCoordinator.h"', internal)
        self.assertNotIn("static NSString *CCTVDeviceLANIPv4Address(void)", internal)

        for fname in (
            "RootViewController+Playback.m",
            "MediaPlaybackViewController.m",
            "ShortDramaVerticalFeedController.m",
            "MediaPlaybackMPVAdapter.m",
            "HostPictureInPictureCoordinator.m",
            "PlaybackCoordinator.m",
        ):
            src = read(SOURCES / fname)
            self.assertIn("HostAudioSessionCoordinator", src, f"{fname} should route audio session through HostAudioSessionCoordinator")

        coordinators_h = read(SOURCES / "HostPlaybackAndResourceCoordinators.h")
        self.assertIn("+ (void)teardownEngine:(nullable id<CCTVPlaybackEngine>)engine;", coordinators_h)

    def test_arch6_and_7_transactional_backup_and_external_tvbox_bodies(self):
        backup = read(SOURCES / "HostBackup.m")
        self.assertIn("preRestoreSnapshot", backup)
        self.assertIn("mergeBackupCatalogs:replaceExisting:error:", backup)
        self.assertIn('NSClassFromString(@"TVBoxCatalogStore")', backup)

        store = read(SOURCES / "TVBoxCatalogStore.m")
        self.assertIn("TVBoxCatalogBodiesDirectory", store)
        self.assertIn("TVBoxWriteCatalogBody", store)
        self.assertIn("TVBoxReadCatalogBody", store)
        self.assertIn("TVBoxCatalogIndexStub", store)
        self.assertIn("+ (BOOL)mergeBackupCatalogs:", store)


if __name__ == "__main__":
    unittest.main()
