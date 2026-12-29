"""Build and publish a tested local release without a hosted runner."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[2]
REPO = "braheezy/wick"
TAP = "repos/braheezy/homebrew-tap/contents/Formula/wick.rb"
ASSETS = {"wick-kernels-arm64.tar", "wick-linux-source.tar"}
VERSION = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?")


def read(*args, env=None):
    return subprocess.check_output(args, text=True, env=env).strip()


def run(*args, cwd=ROOT, env=None):
    subprocess.run(args, cwd=cwd, env=env, check=True)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def manifest(dist, tag, revision):
    assets = set(dist.iterdir()) - {dist / "manifest.json"}
    bottles = [p for p in assets if re.fullmatch(
        rf"wick-{re.escape(tag[1:])}\.arm64_[a-z_]+\.bottle\.tar\.gz", p.name)]
    if len(bottles) != 1 or {p.name for p in assets} != ASSETS | {bottles[0].name}:
        raise ValueError("Expected exactly one matching Apple Silicon bottle and both kernel archives")
    if any(p.is_symlink() or not p.is_file() or not p.stat().st_size for p in assets):
        raise ValueError("Expected regular, nonempty release files")
    return dict(tag=tag, revision=revision, assets={p.name: digest(p) for p in sorted(assets)})


def check_bottle(path):
    # Homebrew records the build prefix in the receipt. Zig can embed cache paths.
    home = os.fsencode(Path.home()) + b"/"
    with tarfile.open(path, "r:gz") as archive:
        for entry in archive:
            if entry.isfile() and home in archive.extractfile(entry).read():
                raise ValueError(f"Local home directory in {entry.name}")


def bottle(work, src, tag, env):
    # A real brew install/uninstall/pour cycle must never target the user's Cellar.
    prefix = work / "brew"
    run("git", "clone", "-q", "--no-hardlinks", read("brew", "--repository"), prefix)
    # Reuse the pinned toolchain download. Homebrew still verifies its SHA-256.
    cache = work / "cache"
    (cache / "downloads").mkdir(parents=True)
    downloads = Path(read("brew", "--cache")) / "downloads"
    version = read("zig", "version")
    for path in downloads.glob(f"*--zig-aarch64-macos-{version}.tar.xz"):
        if path.is_file() and not path.is_symlink():
            shutil.copyfile(path, cache / "downloads" / path.name)
    env = dict(env, PATH=f"{prefix}/bin:{env['PATH']}", XDG_CONFIG_HOME=str(work / "config"),
               HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_INSTALL_CLEANUP="1", HOMEBREW_NO_ANALYTICS="1",
               HOMEBREW_DEVELOPER="1", HOMEBREW_LOGS=str(work / "logs"), HOMEBREW_CACHE=str(cache),
               GITHUB_REF_NAME=tag, GITHUB_REPOSITORY=REPO, GITHUB_SERVER_URL="https://github.com")
    for option, expected in (("--prefix", prefix), ("--repository", prefix), ("--cellar", prefix / "Cellar")):
        if Path(read("brew", option, env=env)).resolve() != expected:
            raise ValueError(f"Homebrew {option} is outside the temporary installation")
    run("bash", ".github/homebrew/bottle.sh", "--local", cwd=src, env=env)
    check_bottle(next((src / "dist").glob("*.bottle.tar.gz")))


def prepare(dist, tag, revision):
    if dist.exists():
        raise ValueError(f"Release already staged at {dist}")
    dist.parent.mkdir(parents=True, exist_ok=True)
    # Homebrew forbids a writable prefix in the build sandbox, including /tmp.
    # mkdtemp creates a private 0700 directory outside the user's home.
    with tempfile.TemporaryDirectory(prefix="wick-release-", dir="/Users/Shared") as temp:
        work = Path(temp)
        src = work / "src"
        run("git", "clone", "-q", "--no-hardlinks", "--no-checkout", ROOT, src)
        run("git", "checkout", "-q", "--detach", revision, cwd=src)
        env = os.environ.copy()
        for key in ("GH_TOKEN", "GITHUB_TOKEN", "HOMEBREW_GITHUB_API_TOKEN"):
            env.pop(key, None)
        run("bash", ".github/ci.sh", cwd=src, env=env)
        env.setdefault("BUILDKIT_HOST", f"unix://{Path.home()}/.wick/buildkit.sock")
        env.setdefault("WICK_KERNEL_CACHE", str(ROOT / "zig-out"))
        run("bash", ".github/homebrew/kernels.sh", cwd=src, env=env)
        bottle(work, src, tag, env)
        stage = src / "dist"
        info = manifest(stage, tag, revision)
        (stage / "manifest.json").write_text(json.dumps(info, indent=2) + "\n")
        # The checkout can be on another volume. Expose only complete releases.
        with tempfile.TemporaryDirectory(dir=dist.parent) as staging:
            ready = Path(staging) / "dist"
            shutil.move(stage, ready)
            ready.rename(dist)
    print(f"Tested release {tag} at {revision} staged in {dist}")


def api(path):
    return json.loads(read("gh", "api", "--hostname", "github.com", f"repos/{REPO}/{path}"))


def check_remote():
    origin = read("git", "remote", "get-url", "--push", "--all", "origin")
    if origin.removesuffix(".git") not in (f"git@github.com:{REPO}", f"https://github.com/{REPO}"):
        raise ValueError(f"Expected origin to push only to {REPO}")
    # Match Wick's protected tag ruleset exactly. Stop if the policy changes.
    for summary in api("rulesets"):
        if summary["target"] != "tag" or summary["enforcement"] != "active":
            continue
        policy = api(f"rulesets/{summary['id']}")
        refs = policy["conditions"].get("ref_name")
        rules = {rule["type"] for rule in policy["rules"]}
        if refs == {"include": ["refs/tags/v*"], "exclude": []} and {"creation", "update", "deletion"} <= rules:
            return origin
    raise ValueError("Cannot confirm active protection for v* tags")


def remote_revision(origin, ref):
    # Prefer the peeled commit for annotated tags.
    peeled = ref + "^{}"
    refs = {}
    for line in read("git", "ls-remote", origin, ref, peeled).splitlines():
        sha, name = line.split()
        refs[name] = sha
    return refs.get(peeled, refs.get(ref))


def checked_assets(dist, tag, revision):
    if not (dist / "manifest.json").is_file():
        raise ValueError(f"Run task release:prepare TAG={tag} first")
    info = manifest(dist, tag, revision)
    if info != json.loads((dist / "manifest.json").read_text()):
        raise ValueError("Staged release does not match HEAD, tag or asset digests")
    return info["assets"]


def publish(dist, tag, revision):
    assets = checked_assets(dist, tag, revision)
    origin = check_remote()
    ref = f"refs/tags/{tag}"
    remote = remote_revision(origin, ref)
    if remote is None:
        # Tag in a disposable clone. Neither replace a local tag nor push other refs.
        with tempfile.TemporaryDirectory() as tmp:
            run("git", "clone", "-q", "--no-checkout", "--no-tags", "--no-hardlinks", ROOT, tmp)
            run("git", "tag", "-a", tag, revision, "-m", f"Wick local release {tag}", cwd=tmp)
            run("git", "push", origin, f"{ref}:{ref}", cwd=tmp)
        remote = remote_revision(origin, ref)
    if remote != revision:
        raise ValueError("Published tag does not resolve to the tested commit")
    flags = ["--prerelease"] if "-" in tag else []
    run("gh", "release", "create", tag, "--repo", f"github.com/{REPO}", "--verify-tag",
        "--generate-notes", "--title", f"Wick {tag}", *flags, *(dist / name for name in assets))


def tap(dist, tag, revision):
    if "-" in tag:
        raise ValueError("Prereleases do not update the tap")
    assets = checked_assets(dist, tag, revision)
    if remote_revision(check_remote(), f"refs/tags/{tag}") != revision:
        raise ValueError("Published tag does not resolve to the tested commit")
    published = api(f"releases/tags/{tag}")
    digests = {a["name"]: a.get("digest") for a in published["assets"]}
    if any(digests.get(name) != f"sha256:{sha}" for name, sha in assets.items()):
        raise ValueError("Published assets do not match the tested release")
    # Use the same guarded Contents API update as Actions. Only the exact
    # formula inputs that went into the tested release may be used.
    run("git", "diff", "--quiet", revision, "--", ".github/homebrew/formula.py",
        ".github/homebrew/runtime.rb", "guest/kernel/bundle.sha256")
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        (work / "release.json").write_text(json.dumps(published))
        (work / "tap.json").write_text(read("gh", "api", "--hostname", "github.com", TAP + "?ref=main"))
        run("python3", "-I", ROOT / ".github/homebrew/formula.py", "publish", tag, revision, cwd=work)
        if (work / "update.json").exists():
            run("gh", "api", "--hostname", "github.com", "--silent", "--method", "PUT", TAP,
                "--input", "update.json", cwd=work)
        print(f"Homebrew tap is current for {tag}")


def release(dist, tag, revision):
    if not dist.exists():
        prepare(dist, tag, revision)
    publish(dist, tag, revision)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = {"release": release, "prepare": prepare, "publish": publish, "tap": tap}
    parser.add_argument("action", choices=actions)
    parser.add_argument("tag")
    args = parser.parse_args()
    os.chdir(ROOT)
    if not VERSION.fullmatch(args.tag):
        parser.error("Expected vMAJOR.MINOR.PATCH with an optional prerelease suffix")
    run("git", "check-ref-format", f"refs/tags/{args.tag}")
    revision = read("git", "rev-parse", "HEAD")
    dist = ROOT / "zig-out/releases" / args.tag
    building = args.action == "prepare" or (args.action == "release" and not dist.exists())
    if building and read("git", "status", "--porcelain"):
        parser.error("Commit or set aside local changes before building HEAD")
    action = actions[args.action]
    try:
        action(dist, args.tag, revision)
        if args.action in ("publish", "release") and "-" not in args.tag:
            print(f"To update the Homebrew tap, run task release:tap TAG={args.tag}")
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Release {args.action} failed — {error}") from None


if __name__ == "__main__":
    main()
