"""Export for registered devices or App Store Connect. Never upload or overwrite."""
from pathlib import Path
import hashlib
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
APP = "TNote"
BUNDLE = "com.tnote.app"


def check_package(ipa, version, number):
    with zipfile.ZipFile(ipa) as archive:
        plists = [item for item in archive.namelist()
                  if re.fullmatch(r"Payload/[^/]+\.app/(?:PlugIns/[^/]+\.appex/)?Info\.plist", item)]
        ids = set()
        for name in plists:
            info = plistlib.loads(archive.read(name))
            ids.add(info["CFBundleIdentifier"])
            if (info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (version, number):
                raise ValueError("アプリ本体と拡張機能のバージョンを確認してください")
            if name.removesuffix("Info.plist") + "embedded.mobileprovision" not in archive.namelist():
                raise ValueError("端末用プロファイルがありません")
        if ids != {BUNDLE, BUNDLE + ".ShareExtension"}:
            raise ValueError("アプリ識別子が一致しません")


def main():
    action, *args = sys.argv[1:]
    if os.name == "nt":
        return subprocess.run(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
                               "-File", "tools/windows-workflow.ps1", action, *args],
                              cwd=ROOT, check=True)
    if sys.platform != "darwin":
        raise SystemExit("Run on a Mac")
    env = os.environ.copy()
    dev = Path(env["COMMON_APP_DEV"]).resolve(strict=True)
    if dev != ROOT:
        raise SystemExit("開発フォルダが一致しません")
    build = Path(env["COMMON_APP_BUILD"]) / "ios-distribution"
    build.mkdir(parents=True, exist_ok=True)
    scratch = Path(env["CODEX_VERIFY_DIR"])
    env["PATH"] = str(ROOT / ".cache/rust-tools/cargo/bin") + os.pathsep + env["PATH"]
    env.setdefault("RUSTUP_TOOLCHAIN", "1.90.0")
    with tempfile.TemporaryDirectory(prefix="ios-tool-", dir="/private/tmp") as names:
        # Keep temporary bytes in the managed area. SwiftPM needs a short path.
        tmp = Path(names) / "tmp"
        tmp.symlink_to(scratch, target_is_directory=True)
        env.update(TMPDIR=str(tmp)+"/", TMP=str(tmp), TEMP=str(tmp))

        def run(*cmd):
            subprocess.run([*cmd], cwd=ROOT, env=env, check=True)

        if action in {"inspect", "install"}:
            from ios_personal import check_personal
            if not args or not re.fullmatch(re.escape(APP) + r"-\d+\.\d+\.\d+-\d+-ios-release-testing(?:-r\d+)?", args[0]):
                raise SystemExit("完成アプリ内の登録端末用フォルダ名を指定してください")
            tag, *models = args
            ipa = Path(env["COMMON_APP_RELEASE"]) / tag / (tag + ".ipa")
            version, number, *_ = tag.removeprefix(APP + "-").split("-")
            check_package(ipa, version, number)
            check_personal(ipa, BUNDLE, env.get("APPLE_TEAM_ID", ""), models, action == "install")
            return
        run("flutter", "pub", "get")
        if action == "test":
            run(sys.executable, "-B", "scripts/test_ios_workflow.py")
            # Flutter 3.47's LSP client counts characters, not UTF-8 bytes.
            # Only the analysis paths need an ASCII spelling on this SDK.
            alias = Path(names) / "project"
            alias.symlink_to(ROOT, target_is_directory=True)
            run("flutter", "analyze", "--no-pub", "--no-fatal-infos", alias / "lib", alias / "test")
            run("flutter", "test", "--no-pub", "--reporter", "expanded")
            return
        version, number = re.findall(r"^version: (\d+\.\d+\.\d+)\+(\d+)\s*$",
                                     (ROOT / "pubspec.yaml").read_text(), re.M)[0]
        if action != "build" or args not in ([version], [version + "+" + number]):
            raise SystemExit("pubspec.yaml のバージョンを指定してください")
        team = env.get("APPLE_TEAM_ID", "")
        if not re.fullmatch("[A-Z0-9]{10}", team):
            raise SystemExit("既存チームの APPLE_TEAM_ID が必要です")
        method = env.get("IOS_EXPORT_METHOD", "release-testing")
        if method not in {"release-testing", "app-store-connect"}:
            raise SystemExit("iOSの配布方式が不正です")
        tag = f"{APP}-{version}-{number}-ios-{method}"
        revision = env.get("IOS_RESIGN_REVISION", "")
        if revision:
            if method != "release-testing" or not re.fullmatch(r"[1-9][0-9]*", revision):
                raise SystemExit("再署名用の出力番号が不正です")
            tag += "-r" + revision
        dest = Path(env["COMMON_APP_RELEASE"]) / tag
        if dest.exists():
            raise SystemExit("同一版が存在します。上書きしません")
        run("flutter", "build", "ios", "--release", "--config-only", "--no-codesign", "--no-pub")
        work = Path(tempfile.mkdtemp(prefix=tag, dir=build))
        options = work / "ExportOptions.plist"
        options.write_bytes(plistlib.dumps({"method": method, "teamID": team,
                                            "signingStyle": "automatic", "destination": "export",
                                            "manageAppVersionAndBuildNumber": False}))
        archive = work / "Runner.xcarchive"
        run("xcodebuild", "-workspace", "ios/Runner.xcworkspace", "-scheme", "Runner",
            "-configuration", "Release", "-destination", "generic/platform=iOS",
            "-archivePath", archive, "-derivedDataPath", build.parent / "ios-derived",
            "-allowProvisioningUpdates", "DEVELOPMENT_TEAM=" + team, "archive")
        export = work / "export"
        run("xcodebuild", "-exportArchive", "-archivePath", archive,
            "-exportOptionsPlist", options, "-exportPath", export, "-allowProvisioningUpdates")
        ipa, = export.glob("*.ipa")
        check_package(ipa, version, number)
        ready = work / "ready"
        ready.mkdir()
        result = ready / (tag + ".ipa")
        shutil.copyfile(ipa, result)
        with result.open("rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
        (ready / "SHA256.txt").write_text(digest + "  " + result.name + "\n")
        dest.parent.mkdir(parents=True, exist_ok=True)
        ready.rename(dest)
        print(dest)


if __name__ == "__main__":
    main()
