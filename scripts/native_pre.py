"""Local release preflight. No signing, copying, uploading, or approval edits."""
from pathlib import Path
import os
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
REPO = "skybluema891-dev/TNote"


def context():
    folder = Path.home() / ".codex/common-apps"
    if not (folder / "completion.py").is_file():
        raise ValueError("Common completion guard is required before release")
    sys.path.insert(0, str(folder))
    import completion as guard
    if guard.repo_name(ROOT).casefold() != REPO.casefold():
        raise ValueError("Wrong repository")
    plan, target = guard.release_context(ROOT)
    if not plan["github"] or plan["repository"].casefold() != REPO.casefold():
        raise ValueError("Unverified repository in release plan")
    return guard, plan, target


def hosted(ref):
    """Check the existing workflow's source binding. It keeps its own signature gates."""
    if os.environ.get("GITHUB_ACTIONS") != "true":
        return False
    sha = subprocess.check_output(["git", "-C", ROOT, "rev-parse", "HEAD"], text=True).strip()
    if not (os.environ.get("GITHUB_REPOSITORY") == REPO and
            os.environ.get("GITHUB_REF") == ref and
            os.environ.get("GITHUB_WORKFLOW_REF") == REPO + "/.github/workflows/release.yml@" + ref and
            os.environ.get("GITHUB_SHA") == sha and
            Path(os.environ["GITHUB_WORKSPACE"]).samefile(ROOT)):
        raise ValueError("Workflow, ref, workspace or source mismatch")
    return True


def verify(args):
    if args and args[0] == "promote" and len(args) == 2 and hosted("refs/tags/" + args[1]):
        return
    guard, plan, target = context()
    if args == ["legacy"]:
        # The compound route commits and tags another revision after testing.
        raise ValueError("Use the tested candidate_release.py preparation and promotion route")
    if len(args) == 2 and args[0] == "prepare":
        archive = Path(args[1])
        if not archive.is_absolute() or guard.digest(archive) != target["artifact"]:
            raise ValueError("Archive must be the tested Actions ZIP")
        guard.check_command(ROOT, ["candidate_release.py", "prepare", "--create-tag", "--archive", str(archive)])
    elif len(args) == 2 and args[0] == "promote":
        guard.check_command(ROOT, ["candidate_release.py", "promote", "--tag", args[1]])
    else:
        raise ValueError("Unknown release operation")


if __name__ == "__main__":
    try:
        verify(sys.argv[1:])
    except (ValueError, KeyError, IndexError, OSError, subprocess.SubprocessError) as error:
        sys.exit("Release preflight refused: " + str(error))
