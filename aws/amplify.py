#!/usr/bin/env python3
"""Publish the 9 project websites on AWS Amplify Hosting. Run in AWS CloudShell:
    python3 amplify.py              all projects
    python3 amplify.py fincrime     only the named ones
Backends stay on Render. Running it again updates the same Amplify apps.
Public site settings (API address, Firebase web config) are copied from the live Vercel sites.
"""
import json, os, re, shutil, subprocess, sys, tempfile, time, urllib.parse, urllib.request, zipfile

OWNER = "https://github.com/bhavyajain123/"
FB = {"VITE_FIREBASE_API_KEY": "apiKey", "VITE_FIREBASE_AUTH_DOMAIN": "authDomain",
      "VITE_FIREBASE_PROJECT_ID": "projectId", "VITE_FIREBASE_APP_ID": "appId"}
FB6 = dict(FB, VITE_FIREBASE_STORAGE_BUCKET="storageBucket", VITE_FIREBASE_MESSAGING_SENDER_ID="messagingSenderId")
# name: (repo, frontend folder, live Vercel site, API variable, Firebase variables, single-page app)
PROJECTS = {
    "quickbite": ("quickbite", "QuickBite 5/QuickBite/frontend", "https://frontend-omega-eight-xfklkp2xkr.vercel.app", "VITE_API_URL", {}, True),
    "civicpulse": ("CivicPulse", "CivicPulse-AI-Integrated/frontend", "https://civicpulse-frontend-delta.vercel.app", "VITE_API_BASE_URL", FB6, True),
    "healthora": ("healthora", "healthora/Frontend", None, None, {}, True),
    "worksphere": ("worksphere", "frontend", "https://worksphere-olive.vercel.app", "VITE_API_URL", {}, True),
    "makeitmine": ("make-it-mine-ecommerce", "frontend", None, None, {}, False),
    "fincrime": ("-FinCrime-AI", "frontend", "https://fin-crime-ai-seven.vercel.app", "VITE_API_BASE_URL", FB, True),
    "skyroute": ("skyroute-frontend", ".", "https://skyroute-frontend-zeta.vercel.app", "VITE_API_URL", {}, True),
    "agrimind": ("agrimind-frontend", ".", "https://agrimind-frontend-alpha.vercel.app", "VITE_API_URL", FB6, True),
    "ercip": ("Enterprise-Risk-Compliance-Platform", "frontend", "https://ercp-frontend.vercel.app", "VITE_API_URL", FB, True),
}


def run(cmd, cwd=None, env=None):
    p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.returncode:
        raise RuntimeError(f"{' '.join(cmd[:3])} failed:\n" + "\n".join(p.stdout.strip().splitlines()[-12:]))
    return p.stdout


def aws(*args):
    p = subprocess.run(["aws", "amplify", *args, "--output", "json"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if p.returncode:
        raise RuntimeError(p.stderr.strip())
    return json.loads(p.stdout or "{}")


def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read().decode("utf-8", "replace")


def live_code(site):
    """All JavaScript of a live Vite site, including lazily loaded chunks."""
    html = get(site + "/")
    todo = set(re.findall(r'(?:src|href)="(/assets/[^"]+\.js)"', html))
    done, code = set(), []
    while todo:
        path = todo.pop()
        done.add(path)
        text = get(site + path)
        if text.lstrip().lower().startswith("<!doctype"):
            continue
        code.append(text)
        for ref in re.findall(r"""["'`](?:\./|/?assets/)([\w.-]+\.js)["'`]""", text):
            if "/assets/" + ref not in done:
                todo.add("/assets/" + ref)
    if not code:
        raise RuntimeError(f"No JavaScript found on {site}")
    return "\n".join(code)


def settings(site, api_var, firebase):
    code, env = live_code(site), {}
    urls = sorted(set(re.findall(r"""["'`](https://[a-z0-9-]+\.onrender\.com[^"'`\s$]*)["'`]""", code)))
    if len({urllib.parse.urlparse(u).netloc for u in urls}) != 1:
        raise RuntimeError(f"Expected one Render address on {site}, found: {urls or 'none'}")
    env[api_var] = max(urls, key=len)
    for var, key in firebase.items():
        found = set(re.findall(rf"""\b{key}:\s*["'`]([^"'`]+)["'`]""", code))
        if len(found) != 1:
            raise RuntimeError(f"Could not read {var} from {site}")
        env[var] = found.pop()
    if re.search(r"demoMode:\s*(?:!0|true)", code):
        env["VITE_DEMO_MODE"] = "true"
    return env


def build(name, work):
    repo, folder, site, api_var, firebase, _ = PROJECTS[name]
    env = settings(site, api_var, firebase) if site else {}
    src = os.path.join(work, name)
    run(["git", "clone", "-q", "--depth", "1", "-b", "main", OWNER + repo, src])
    front = os.path.join(src, folder)
    full = dict(os.environ, **env)
    # The root package of Make It Mine carries packages its pages import.
    if name == "makeitmine":
        run(["npm", "install", "--no-audit", "--no-fund"], cwd=src, env=full)
        run(["npm", "run", "build"], cwd=src, env=full)
        out = os.path.join(src, "dist")
    else:
        run(["npm", "install", "--include=dev", "--no-audit", "--no-fund"], cwd=front, env=full)
        run(["npm", "run", "build"], cwd=front, env=full)
        out = os.path.join(front, "dist")
    if not os.path.isfile(os.path.join(out, "index.html")):
        raise RuntimeError("Build finished without index.html")
    archive = os.path.join(work, name + ".zip")
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        for root, _, files in os.walk(out):
            for f in files:
                p = os.path.join(root, f)
                z.write(p, os.path.relpath(p, out))
    shutil.rmtree(src, ignore_errors=True)
    return archive


def publish(name, archive, existing):
    app = existing.get(name)
    if not app:
        args = ["create-app", "--name", name, "--platform", "WEB"]
        if PROJECTS[name][5]:
            args += ["--custom-rules", json.dumps([{"source": "/<*>", "target": "/index.html", "status": "404-200"}])]
        app = aws(*args)["app"]
    app_id = app["appId"]
    branches = [b["branchName"] for b in aws("list-branches", "--app-id", app_id)["branches"]]
    if "main" not in branches:
        aws("create-branch", "--app-id", app_id, "--branch-name", "main", "--stage", "PRODUCTION", "--no-enable-auto-build")
    where = ["--app-id", app_id, "--branch-name", "main"]
    dep = aws("create-deployment", *where)
    with open(archive, "rb") as f:
        req = urllib.request.Request(dep["zipUploadUrl"], data=f.read(), method="PUT", headers={"Content-Type": "application/zip"})
    urllib.request.urlopen(req, timeout=300).close()
    aws("start-deployment", *where, "--job-id", dep["jobId"])
    for _ in range(60):
        status = aws("get-job", *where, "--job-id", dep["jobId"])["job"]["summary"]["status"]
        if status == "SUCCEED":
            return f"https://main.{app['defaultDomain']}"
        if status in ("FAILED", "CANCELLED"):
            raise RuntimeError(f"Amplify deployment {status}")
        time.sleep(5)
    raise RuntimeError("Amplify deployment is taking too long; check the Amplify console")


def main():
    names = sys.argv[1:] or list(PROJECTS)
    bad = [n for n in names if n not in PROJECTS]
    if bad:
        sys.exit(f"Unknown: {', '.join(bad)}. Use: {', '.join(PROJECTS)}")
    try:
        existing = {a["name"]: a for a in aws("list-apps")["apps"]}
    except (RuntimeError, FileNotFoundError) as e:
        sys.exit(f"AWS is not ready on this account yet:\n{e}")
    good, failed = {}, {}
    for i, name in enumerate(names, 1):
        print(f"[{i}/{len(names)}] {name} ...", flush=True)
        work = tempfile.mkdtemp(prefix="amplify-")
        try:
            good[name] = publish(name, build(name, work), existing)
            print("   OK  " + good[name], flush=True)
        except Exception as e:
            failed[name] = str(e)
            print("   FAILED  " + str(e), flush=True)
        finally:
            shutil.rmtree(work, ignore_errors=True)
    print("\n===== RESULT =====")
    for n in names:
        print(f"{n:11} {good.get(n) or 'FAILED'}")
    if failed:
        print("\nTry the failed ones again: python3 amplify.py " + " ".join(failed))
        sys.exit(1)


if __name__ == "__main__":
    main()
