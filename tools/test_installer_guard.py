"""Windows-only Inno smoke test. No application payload or registry entries."""
import ctypes
import os
from pathlib import Path
import re
import subprocess
import uuid


def test_guard():
    output = Path(os.environ["CODEX_VERIFY_DIR"]).resolve(strict=True)
    compiler = Path(os.environ["LOCALAPPDATA"]) / "Programs/Inno Setup 6/ISCC.exe"
    spec = (Path(__file__).resolve().parents[1] / "installer/TNote.iss").read_text("utf-8-sig")
    native = (Path(__file__).resolve().parents[1] / "windows/runner/main.cpp").read_text("utf-8")
    setup, running = (re.search(rf"{name} = '([^']+)'", spec)[1]
                      for name in ("SetupGuard", "RunningMutex"))
    wizard = re.search(r"(?m)^SetupMutex=(.+)$", spec)[1]
    assert setup != wizard and all(f'L"{s}"' in native for s in (setup, running))
    assert re.search(r"(?m)^Filename: .*MyAppExeName.*postinstall .*BeforeInstall: ReleaseRunnerGuard$", spec)
    assert "if CheckForMutexes(RunningMutex)" in spec
    # Isolate every name. Do not block a real installation or a running editor.
    prefix = "TNoteTest" + uuid.uuid4().hex
    code = spec.split("[Code]\n", 1)[1].replace(setup, prefix + "Guard").replace(running, prefix + "App")
    fixture = f"""#define MyAppVersion "0.0.0"
#define MyBuildNumber "0"
[Setup]
AppId={prefix}
AppName=TNote guard test
AppVersion=0
PrivilegesRequired=lowest
CreateAppDir=no
Uninstallable=no
UsePreviousAppDir=no
SetupMutex={prefix}Wizard
OutputBaseFilename=guard
OutputDir=.
[Code]
{code}
"""
    # Exercise the same callback without installing or launching the application.
    marker = "  if CurStep = ssDone then begin"
    assert code.count(marker) == 1
    fixture = fixture.replace(marker, """  if CurStep = ssPostInstall then begin
    if not CheckForMutexes(SetupGuard) then RaiseException('guard missing');
    ReleaseRunnerGuard();
    if CheckForMutexes(SetupGuard) then RaiseException('launch still blocked');
    Log('TNOTE_GUARD_OK');
  end;
""" + marker)
    src = output / "guard.iss"
    src.write_text(fixture, "utf-8-sig")
    subprocess.run([compiler, "/Qp", src.name], cwd=output, check=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateMutexW.restype = ctypes.c_void_p
    kernel.CloseHandle.argtypes = [ctypes.c_void_p]
    for hold in ("Guard", "App", "None"):
        handle = None
        if hold != "None":
            handle = kernel.CreateMutexW(None, False, prefix + hold)
            assert handle
        try:
            log = output / (hold + ".log")
            proc = subprocess.run([output / "guard.exe", "/VERYSILENT", "/SUPPRESSMSGBOXES",
                                   "/NORESTART", "/LOG=" + log.name], cwd=output, timeout=30)
            message = b"TNOTE_GUARD_OK" in log.read_bytes()
            assert (proc.returncode == 0) == (hold == "None") == message, (hold, proc.returncode)
            print(hold, proc.returncode, message)
        finally:
            if handle:
                kernel.CloseHandle(handle)


if __name__ == "__main__":
    test_guard()
