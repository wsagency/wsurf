#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 WSurf Agency
# SPDX-License-Identifier: BUSL-1.1

"""Prepare and verify WSurf Developer ID signing for Production CloudKit."""

import argparse
import datetime
import hashlib
import plistlib
import subprocess
import sys
from pathlib import Path


HOST = "io.wsagency.wsurf"
EXCHANGE = HOST + ".CredentialExchange"
TEAM = "5X68L55TNU"
BASE = Path(__file__).resolve().parents[1] / "WSurf/WSurf.entitlements"
PREFIX = "com.apple.developer."
CONTAINERS = PREFIX + "icloud-container-identifiers"
SERVICES = PREFIX + "icloud-services"
ENVIRONMENT = PREFIX + "icloud-container-environment"
PUSH = PREFIX + "aps-environment"
DOMAINS = PREFIX + "associated-domains"
PROVIDER = PREFIX + "authentication-services.autofill-credential-provider"
MANAGED_PASSKEY = PREFIX + "web-browser.public-key-credential"
GROUPS = "keychain-access-groups"
TEAM_KEY = PREFIX + "team-identifier"
APP_ID = "com.apple.application-identifier"
DOMAIN = "webcredentials:wsurf.app"
CLOUD = {
    CONTAINERS: ["iCloud.io.wsagency.wsurf"],
    SERVICES: ["CloudKit"],
    ENVIRONMENT: "Production",
    PUSH: "production",
}


def read_plist(*args):
    return plistlib.loads(subprocess.check_output(args, stderr=subprocess.DEVNULL))


def read_profile(path):
    profile = read_plist("/usr/bin/security", "cms", "-D", "-i", path)
    if not isinstance(profile, dict):
        raise ValueError(f"{path} does not contain a provisioning profile dictionary")
    return profile


def values(value):
    if isinstance(value, str):
        return [value]
    if isinstance(value, list) and all(isinstance(item, str) for item in value):
        return value
    return []


def profile_prefix(profile, identifier):
    if ("OSX" not in values(profile.get("Platform")) or profile.get("ProvisionsAllDevices") is not True
            or profile.get("ProvisionedDevices")):
        raise ValueError(f"{identifier} needs a macOS Developer ID profile (ProvisionsAllDevices = true)")
    expires = profile.get("ExpirationDate")
    now = datetime.datetime.now(datetime.timezone.utc)
    if not isinstance(expires, datetime.datetime) or expires.replace(tzinfo=expires.tzinfo or now.tzinfo) <= now:
        raise ValueError(f"the profile for {identifier} is expired or has no valid expiration date")
    grants = profile.get("Entitlements")
    if not isinstance(grants, dict) or profile.get("TeamIdentifier") != [TEAM] or grants.get(TEAM_KEY) != TEAM:
        raise ValueError(f"the profile for {identifier} needs team {TEAM}")
    certificates = profile.get("DeveloperCertificates")
    if not isinstance(certificates, list) or not certificates or not all(isinstance(cert, bytes) and cert for cert in certificates):
        raise ValueError(f"the profile for {identifier} needs signing certificates")
    if grants.get(PROVIDER) is not True:
        raise ValueError(f"the profile for {identifier} must grant {PROVIDER}")
    for prefix in values(profile.get("ApplicationIdentifierPrefix")):
        if prefix and grants.get(APP_ID) == f"{prefix}.{identifier}":
            return prefix
    raise ValueError(f"the profile must grant the exact {identifier} app ID")


def check_host_profile(profile):
    prefix = profile_prefix(profile, HOST)
    grants = profile["Entitlements"]
    group = f"{prefix}.{HOST}"
    group_grants = values(grants.get(GROUPS))
    if group not in group_grants and not any(
        grant.startswith(prefix + ".") and grant.endswith("*") and group.startswith(grant[:-1])
        for grant in group_grants
    ):
        raise ValueError(f"the host profile must grant {GROUPS} for {group}")

    allowed = {
        DOMAINS: {DOMAIN, "*", "webcredentials:*"},
        CONTAINERS: set(CLOUD[CONTAINERS]),
        SERVICES: {"CloudKit", "*"},
        ENVIRONMENT: {"Production"},
    }
    for key, choices in allowed.items():
        if choices.isdisjoint(values(grants.get(key))):
            raise ValueError(f"the host profile must grant {key} for {DOMAIN if key == DOMAINS else CLOUD[key]}")
    if grants.get(PUSH) != CLOUD[PUSH]:
        raise ValueError(f"the host profile must grant {PUSH} = {CLOUD[PUSH]}")
    return prefix


def production_entitlements(base, profile, exchange_profile=None):
    if MANAGED_PASSKEY in base:
        raise ValueError(f"{HOST} base entitlements must omit {MANAGED_PASSKEY}")
    check_host_profile(profile)
    if exchange_profile is not None:
        profile_prefix(exchange_profile, EXCHANGE)
    return {**base, **CLOUD}


def check_signed(signed, required, allowed_cloud, identifier):
    if not isinstance(signed, dict):
        raise ValueError(f"{identifier} needs a signed entitlements dictionary")
    for key, expected in required.items():
        actual = signed.get(key)
        if type(actual) is not type(expected) or actual != expected:
            raise ValueError(f"the signature for {identifier} must carry {key} = {expected}")
    cloud = {
        key for key in signed
        if key in ("aps-environment", PUSH) or key.startswith((PREFIX + "icloud-", PREFIX + "ubiquity-"))
    }
    extras = cloud.difference(allowed_cloud)
    if extras:
        raise ValueError(f"{identifier} has unexpected iCloud or push entitlements: {', '.join(sorted(extras))}")
    if MANAGED_PASSKEY in signed:
        raise ValueError(f"{identifier} must omit {MANAGED_PASSKEY}")


def signed_entitlements(bundle, identifier, profile):
    # Code signing requirements express certificate fingerprints as SHA-1 hashes.
    leaves = " or ".join(f'certificate leaf = H"{hashlib.sha1(cert).hexdigest()}"'
                         for cert in profile["DeveloperCertificates"])
    requirement = (f'anchor apple generic and identifier "{identifier}" '
                   f'and certificate leaf[subject.OU] = "{TEAM}" '
                   'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
                   f'and ({leaves})')
    result = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R=" + requirement, bundle])
    if result.returncode:
        raise ValueError(f"{identifier} needs a valid Developer ID Application signature from a certificate in its profile")
    return read_plist("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", bundle)


def verify(app):
    extension = app / "Contents/PlugIns/WSurfCredentialExchange.appex"
    host_profile = read_profile(app / "Contents/embedded.provisionprofile")
    exchange_profile = read_profile(extension / "Contents/embedded.provisionprofile")
    prefix = check_host_profile(host_profile)
    exchange_prefix = profile_prefix(exchange_profile, EXCHANGE)
    signed = signed_entitlements(app, HOST, host_profile)
    signed_exchange = signed_entitlements(extension, EXCHANGE, exchange_profile)
    identity = {TEAM_KEY: TEAM, PROVIDER: True}
    host_required = {
        **identity, APP_ID: f"{prefix}.{HOST}", GROUPS: [f"{prefix}.{HOST}"], DOMAINS: [DOMAIN], **CLOUD,
    }
    check_signed(signed, host_required, CLOUD, HOST)
    check_signed(signed_exchange, {**identity, APP_ID: f"{exchange_prefix}.{EXCHANGE}"}, (), EXCHANGE)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare = commands.add_parser("prepare", help="write the Production host entitlements to standard output")
    prepare.add_argument("profile", type=Path)
    prepare.add_argument("--credential-exchange-profile", type=Path, default=None)
    inspect = commands.add_parser("verify", help="verify Developer ID profiles, signatures and signed entitlements")
    inspect.add_argument("app", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "prepare":
            base = plistlib.loads(BASE.read_bytes())
            exchange_profile = (
                read_profile(args.credential_exchange_profile)
                if args.credential_exchange_profile is not None
                else None
            )
            entitlements = production_entitlements(base, read_profile(args.profile), exchange_profile)
            sys.stdout.buffer.write(plistlib.dumps(entitlements))
        else:
            verify(args.app)
            print("Verified Developer ID signing for iCloud.io.wsagency.wsurf (Production).")
    except (OSError, subprocess.CalledProcessError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"WSurf production signing: {error}\n")


if __name__ == "__main__":
    main()
