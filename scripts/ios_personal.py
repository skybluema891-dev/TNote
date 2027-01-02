"""Verify and update specific registered devices. No upload, uninstall or secret output."""
import datetime as dt
import hashlib
import json
import os
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def check_personal(ipa, bundle, team, models, install=False):
    def call(*args):
        result = subprocess.run(args, capture_output=True)
        if result.returncode:
            raise SystemExit(f"{args[0]} {args[1]} failed ({result.returncode}). 端末の信頼・接続・署名を確認してください")
        return result.stdout

    require(re.fullmatch(r"[A-Z0-9]{10}", team), "既存チームを指定してください")
    require(len(models) == len(set(models)), "端末モデルが重複しています")
    with ipa.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    require((ipa.parent / "SHA256.txt").read_text().split()[0] == digest, "IPAの照合失敗")
    with tempfile.TemporaryDirectory(dir=os.environ["CODEX_VERIFY_DIR"]) as tmp:
        folder = Path(tmp)
        call("ditto", "-x", "-k", str(ipa), tmp)
        app, = (folder / "Payload").glob("*.app")
        ext, = (app / "PlugIns").glob("*.appex")
        call("codesign", "--verify", "--deep", "--strict", str(app))

        def ctl(*args):
            output = folder / "device.json"
            output.unlink(missing_ok=True)
            call("xcrun", "devicectl", *args, "--timeout", "100", "--json-output", str(output))
            return json.loads(output.read_bytes())["result"]

        devices = []
        if models:
            connected = ctl("list", "devices")["devices"]
            for model in models:
                matches = [d for d in connected if d["hardwareProperties"].get("reality") == "physical"
                           and d["hardwareProperties"].get("productType") == model
                           and d["connectionProperties"].get("pairingState") == "paired"]
                require(len(matches) == 1, f"{model} の接続とペアリングを確認してください")
                devices.extend(matches)
        earliest = []
        for part in (app, ext):
            info = plistlib.loads((part / "Info.plist").read_bytes())
            identifier = info["CFBundleIdentifier"]
            signed = plistlib.loads(call("codesign", "-d", "--entitlements", ":-", str(part)))
            profile = plistlib.loads(call("security", "cms", "-D", "-i", str(part / "embedded.mobileprovision")))
            ids = profile.get("ProvisionedDevices", [])
            require(ids and not profile.get("ProvisionsAllDevices"), "登録端末用プロファイルではありません")
            require(all(d["hardwareProperties"]["udid"] in ids for d in devices), "端末が配布対象外です")
            groups = {"group.com.tnote.app" if bundle == "com.tnote.app" else "group.com.madrive.maDrive.phase3.files"}
            if part == app:
                groups.add("group.com.tnote.app.drive")
                app_groups = groups
            for ent in (signed, profile["Entitlements"]):
                require(not ent.get("get-task-allow") and not ent.get("beta-reports-active") and
                        ent["application-identifier"] == team + "." + identifier and
                        set(ent["com.apple.security.application-groups"]) == groups, "署名か共有範囲が異なります")
            prefix = str(folder / ("app-cert-" if part == app else "extension-cert-"))
            call("codesign", "-d", "--extract-certificates=" + prefix, str(part))
            leaf = Path(prefix + "0")
            require(leaf.read_bytes() in profile["DeveloperCertificates"], "配布証明書不一致")
            cert = call("openssl", "x509", "-inform", "DER", "-in", str(leaf), "-noout", "-subject", "-enddate").decode()
            require("Apple Distribution:" in cert, "Apple Distribution署名が必要です")
            end = dt.datetime.strptime(cert.split("notAfter=")[1].strip(), "%b %d %H:%M:%S %Y GMT")
            earliest.extend([profile["ExpirationDate"], end])
            print(identifier, "Apple Distribution", "profile UTC", profile["ExpirationDate"], "cert UTC", end,
                  "対象確認", len(devices), "groups", len(groups))
        now = dt.datetime.now(dt.UTC).replace(tzinfo=None)
        print("更新期限 UTC", min(earliest), "残日数", (min(earliest) - now).days, "SHA256", digest, flush=True)
        require(min(earliest) > now, "配布期限を過ぎています")
        if not install:
            return
        require(devices, "導入対象を明示してください")
        version, number = info["CFBundleShortVersionString"], info["CFBundleVersion"]

        def installed(d):
            rows = ctl("device", "info", "apps", "--device", d["identifier"], "--include-app-group-identifiers")["apps"]
            return next((row for row in rows if row.get("bundleIdentifier") == bundle), None)

        for d in devices:
            state = ctl("device", "info", "lockState", "--device", d["identifier"])
            require(not state.get("passcodeRequired"), "端末のロックを解除してください")
            old = installed(d)
            if old:
                require(tuple(map(int, old["version"].split("."))) <= tuple(map(int, version.split("."))) and
                        int(old["bundleVersion"]) <= int(number) and
                        set(old["appGroupIdentifiers"]) <= app_groups, "旧版への戻し、または共有範囲の縮小を停止")
        for d in devices:
            ctl("device", "install", "app", "--device", d["identifier"], str(app))
            row = installed(d)
            require(row and (row["version"], row["bundleVersion"]) == (version, number)
                    and set(row["appGroupIdentifiers"]) == app_groups, "導入後の照合失敗")
            print(d["hardwareProperties"]["productType"], bundle, version, number, "installed", flush=True)
