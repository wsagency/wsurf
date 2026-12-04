#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 WSurf Agency
# SPDX-License-Identifier: BUSL-1.1

"""Exercise the Production signing gate with synthetic profiles and signatures."""

import datetime
import plistlib
import runpy
import subprocess
import unittest
from io import BytesIO
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "Tools/check-icloud-production-signing.py"
APP = "io.wsagency.wsurf"
EXCHANGE = APP + ".CredentialExchange"
TEAM = "5X68L55TNU"
APP_ID = "com.apple.application-identifier"
TEAM_KEY = "com.apple.developer.team-identifier"
PROVIDER = "com.apple.developer.authentication-services.autofill-credential-provider"
DOMAINS = "com.apple.developer.associated-domains"
GROUPS = "keychain-access-groups"
CONTAINERS = "com.apple.developer.icloud-container-identifiers"
SERVICES = "com.apple.developer.icloud-services"
ENVIRONMENT = "com.apple.developer.icloud-container-environment"
PUSH = "com.apple.developer.aps-environment"
MANAGED_PASSKEY = "com.apple.developer.web-browser.public-key-credential"
DOMAIN = "webcredentials:wsurf.app"
CLOUD = {
    CONTAINERS: ["iCloud.io.wsagency.wsurf"], SERVICES: ["CloudKit"],
    ENVIRONMENT: "Production", PUSH: "production",
}
EXTRA_CLOUD = [
    "com.apple.developer.icloud-container-development-container-identifiers",
    "com.apple.developer.ubiquity-container-identifiers",
    "com.apple.developer.ubiquity-kvstore-identifier",
    "aps-environment",
]


def profile(bundle_id, certificates):
    return {
        "Platform": ["OSX"],
        "ProvisionsAllDevices": True,
        "ExpirationDate": datetime.datetime(2099, 1, 1),
        "ApplicationIdentifierPrefix": ["EXAMPLE"],
        "TeamIdentifier": [TEAM],
        "DeveloperCertificates": certificates,
        "Entitlements": {APP_ID: "EXAMPLE." + bundle_id, TEAM_KEY: TEAM, PROVIDER: True},
    }


class ProductionSigningTests(unittest.TestCase):
    def setUp(self):
        self.base = plistlib.loads((ROOT / "WSurf/WSurf.entitlements").read_bytes())
        self.host = profile(APP, [b"host", b"old"])
        self.exchange = profile(EXCHANGE, [b"extension"])
        self.host["Entitlements"].update({**CLOUD, GROUPS: ["EXAMPLE.*"], DOMAINS: ["*"]})
        self.signed = {**self.base, **CLOUD, GROUPS: ["EXAMPLE." + APP], APP_ID: "EXAMPLE." + APP, TEAM_KEY: TEAM}
        self.signed_exchange = self.exchange["Entitlements"].copy()
        self.checker = runpy.run_path(str(CHECKER))

    def prepare(self):
        return self.checker["production_entitlements"](self.base, self.host)

    def verify_claims(self):
        verify = self.checker["verify"]
        with patch.dict(verify.__globals__, {
            "read_profile": lambda path: self.exchange if ".appex" in str(path) else self.host,
            "signed_entitlements": lambda bundle, identifier, profile: (
                self.signed_exchange if identifier == EXCHANGE else self.signed
            ),
        }):
            verify(Path("fixture/WSurf.app"))

    def test_prepare_cli_writes_only_the_four_production_entitlements_on_top_of_the_base(self):
        output = BytesIO()
        with (
            patch("sys.argv", [str(CHECKER), "prepare", "fixture.provisionprofile"]),
            patch("sys.stdout") as stdout,
            patch("subprocess.check_output", return_value=plistlib.dumps(self.host)) as decode,
        ):
            stdout.buffer = output
            self.checker["main"]()
        decode.assert_called_once_with(
            ("/usr/bin/security", "cms", "-D", "-i", Path("fixture.provisionprofile")), stderr=subprocess.DEVNULL,
        )
        self.assertTrue(CLOUD.keys().isdisjoint(self.base))
        self.assertEqual(plistlib.loads(output.getvalue()), {**self.base, **CLOUD})

    def test_host_accepts_exact_or_apple_wildcard_grants_and_production_in_an_environment_list(self):
        grants = self.host["Entitlements"]
        grants[ENVIRONMENT] = ["Development", "Production"]
        grants[CONTAINERS] = ["iCloud.example.other", *CLOUD[CONTAINERS]]
        for domains in [DOMAIN, [DOMAIN], "webcredentials:*", ["*"]]:
            for group in ["EXAMPLE." + APP, "EXAMPLE.io.wsagency.*", "EXAMPLE.*"]:
                for services in ["*", ["*"], ["CloudDocuments", "CloudKit"]]:
                    with self.subTest(domains=domains, group=group, services=services):
                        grants.update({DOMAINS: domains, GROUPS: [group], SERVICES: services})
                        self.assertEqual(self.prepare(), {**self.base, **CLOUD})

    def test_both_profiles_must_be_current_mac_developer_id_profiles_for_the_team(self):
        cases = [
            {"Platform": ["iOS"]},
            {"ProvisionsAllDevices": False, "ProvisionedDevices": ["development-device"]},
            {"ProvisionedDevices": ["development-device"]},
            {"ProvisionsAllDevices": 1},
            {"ExpirationDate": datetime.datetime(2000, 1, 1)},
            {"TeamIdentifier": ["OTHERTEAM0"]},
            {"DeveloperCertificates": []},
            {"DeveloperCertificates": [b""]},
        ]
        for selected in (self.host, self.exchange):
            original = selected.copy()
            for change in cases:
                selected.update(change)
                with self.subTest(bundle=selected["Entitlements"][APP_ID], change=change):
                    with self.assertRaises(ValueError):
                        self.verify_claims()
                    if selected is self.host:
                        with self.assertRaises(ValueError):
                            self.prepare()
                selected.clear()
                selected.update(original)

    def test_both_profiles_require_the_exact_app_id_team_and_provider_grant(self):
        for selected in (self.host, self.exchange):
            grants = selected["Entitlements"]
            for key, value in [(APP_ID, "EXAMPLE.*"), (APP_ID, "OTHER." + APP), (TEAM_KEY, "OTHERTEAM0"), (PROVIDER, 1)]:
                original = grants[key]
                grants[key] = value
                with self.subTest(bundle=original, key=key, value=value), self.assertRaises(ValueError):
                    self.verify_claims()
                grants[key] = original

    def test_rejects_missing_or_inadequate_host_grants_at_prepare_and_verify(self):
        grants = self.host["Entitlements"]
        for key, invalid in {
            GROUPS: [["*"], ["OTHER.*"], ["EXAMPLE.io.*.wsurf"]],
            DOMAINS: [["applinks:wsurf.app"], ["webcredentials:other.example"]],
            PROVIDER: [False, 1], CONTAINERS: [["*"], ["iCloud.example.other"]],
            SERVICES: [["CloudDocuments"]], ENVIRONMENT: ["Development", ["Development"], "*"],
            PUSH: ["development", ["production"]],
        }.items():
            original = grants.pop(key)
            with self.subTest(key=key, missing=True):
                with self.assertRaisesRegex(ValueError, key):
                    self.prepare()
                with self.assertRaisesRegex(ValueError, key):
                    self.verify_claims()
            for value in invalid:
                grants[key] = value
                with self.subTest(key=key, value=value):
                    with self.assertRaisesRegex(ValueError, key):
                        self.prepare()
                    with self.assertRaisesRegex(ValueError, key):
                        self.verify_claims()
            grants[key] = original

    def test_signed_host_requires_exact_production_values_and_app_grants(self):
        self.verify_claims()
        for key, wrong in {
            CONTAINERS: [*CLOUD[CONTAINERS], "iCloud.example.other"], SERVICES: ["CloudKit", "CloudDocuments"],
            ENVIRONMENT: "Development", PUSH: "development", DOMAINS: ["*"], GROUPS: ["EXAMPLE.*"],
            PROVIDER: 1, APP_ID: "EXAMPLE." + EXCHANGE, TEAM_KEY: "OTHERTEAM0",
        }.items():
            original = self.signed.pop(key)
            with self.subTest(key=key, missing=True), self.assertRaisesRegex(ValueError, key):
                self.verify_claims()
            self.signed[key] = wrong
            with self.subTest(key=key, value=wrong), self.assertRaisesRegex(ValueError, key):
                self.verify_claims()
            self.signed[key] = original

    def test_signed_extension_requires_its_own_exact_identity_and_provider_grant(self):
        for key, wrong in [(APP_ID, "EXAMPLE." + APP), (TEAM_KEY, "OTHERTEAM0"), (PROVIDER, False)]:
            original = self.signed_exchange[key]
            self.signed_exchange[key] = wrong
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                self.verify_claims()
            self.signed_exchange[key] = original

    def test_signed_bundles_reject_extra_cloud_and_managed_passkey_entitlements(self):
        for signed, denied in [(self.signed, EXTRA_CLOUD), (self.signed_exchange, [*EXTRA_CLOUD, *CLOUD])]:
            for key in [*denied, MANAGED_PASSKEY]:
                signed[key] = False  # The presence of the key is enough to reject it.
                with self.subTest(bundle=signed[APP_ID], key=key), self.assertRaisesRegex(ValueError, key):
                    self.verify_claims()
                del signed[key]

    def test_verify_checks_each_bundle_against_its_own_developer_id_signature_requirement(self):
        app = Path("fixture/WSurf.app")
        exchange = app / "Contents/PlugIns/WSurfCredentialExchange.appex"
        documents = {
            app / "Contents/embedded.provisionprofile": self.host,
            exchange / "Contents/embedded.provisionprofile": self.exchange,
            app: self.signed,
            exchange: self.signed_exchange,
        }
        fingerprints = {
            app: ["86dd1cf45142e904cb2e99c2721fac3ca198c6ca", "c00dbbc9dadfbe1e232e93a729dd4752fade0abf"],
            exchange: ["f98961015a0ac393630f4eda3749d644a716da64"],
        }
        for rejected_bundle in (None, app, exchange):
            with (
                self.subTest(rejected=rejected_bundle),
                patch("subprocess.check_output", side_effect=lambda command, **_: plistlib.dumps(documents[command[-1]])),
                patch("subprocess.run", side_effect=lambda command: subprocess.CompletedProcess(command, int(command[-1] == rejected_bundle))) as codesign,
            ):
                if rejected_bundle is None:
                    self.checker["verify"](app)
                    self.assertEqual([call.args[0][-1] for call in codesign.call_args_list], [app, exchange])
                else:
                    with self.assertRaisesRegex(ValueError, "valid Developer ID Application signature"):
                        self.checker["verify"](app)
                for call in codesign.call_args_list:
                    binary, verify, strict, requirement, bundle = call.args[0]
                    self.assertEqual((binary, verify, strict), ("/usr/bin/codesign", "--verify", "--strict"))
                    self.assertIn("anchor apple generic", requirement)
                    ident = APP if bundle == app else EXCHANGE
                    self.assertIn(f'identifier "{ident}"', requirement)
                    self.assertIn(f'certificate leaf[subject.OU] = "{TEAM}"', requirement)
                    self.assertIn("certificate leaf[field.1.2.840.113635.100.6.1.13] exists", requirement)
                    leaves = " or ".join(f'certificate leaf = H"{fingerprint}"' for fingerprint in fingerprints[bundle])
                    self.assertTrue(requirement.endswith(f" and ({leaves})"), requirement)

    def test_prepare_validates_credential_exchange_profile_and_rejects_managed_passkey_in_base(self):
        output = BytesIO()
        profiles = {
            Path("host.provisionprofile"): self.host,
            Path("exchange.provisionprofile"): self.exchange,
        }
        with (
            patch("sys.argv", [str(CHECKER), "prepare", "host.provisionprofile", "--credential-exchange-profile", "exchange.provisionprofile"]),
            patch("sys.stdout") as stdout,
            patch("subprocess.check_output", side_effect=lambda command, **_: plistlib.dumps(profiles[command[-1]])),
        ):
            stdout.buffer = output
            self.checker["main"]()
        self.assertEqual(plistlib.loads(output.getvalue()), {**self.base, **CLOUD})

        expired_exchange = {**self.exchange, "ExpirationDate": datetime.datetime(2000, 1, 1)}
        with self.assertRaisesRegex(ValueError, "expired"):
            self.checker["production_entitlements"](self.base, self.host, expired_exchange)

        base_with_passkey = {**self.base, MANAGED_PASSKEY: True}
        with self.assertRaisesRegex(ValueError, MANAGED_PASSKEY):
            self.checker["production_entitlements"](base_with_passkey, self.host)

    def test_release_and_tip_workflows_export_with_production_icloud_environment_and_verify_both_profiles(self):
        for name in (".github/workflows/release.yml", ".github/workflows/tip.yml"):
            text = (ROOT / name).read_text(encoding="utf-8")
            with self.subTest(workflow=name):
                self.assertIn("<key>iCloudContainerEnvironment</key><string>Production</string>", text)
                self.assertIn('python3 Tools/check-icloud-production-signing.py prepare "$PROFILE" --credential-exchange-profile "$EXCHANGE_PROFILE"', text)
                self.assertIn('python3 Tools/check-icloud-production-signing.py verify "build/export/$APP.app"', text)


if __name__ == "__main__":
    unittest.main()
