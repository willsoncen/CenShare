#!/usr/bin/env python3
"""Parallel Maven mirror for the CenShare Android offline build.

Same purpose as mirror.py, but with an 8-worker thread pool: the
sequential version averaged ~8s/artifact through the egress proxy.
Reuses anything mirror.py already downloaded (skips existing files).
Writes are atomic (temp file + os.replace) so concurrent workers
cannot corrupt each other.

Usage: python3 mirror2.py <repo-dir>
"""
import os
import queue
import re
import sys
import threading
import time
import urllib.request
import xml.etree.ElementTree as ET

REPOS = [
    "https://dl.google.com/dl/android/maven2/",
    "https://repo.maven.apache.org/maven2/",
    "https://plugins.gradle.org/m2/",
]

ROOTS = [
    ("com.android.application", "com.android.application.gradle.plugin", "8.3.2"),
    ("org.jetbrains.kotlin.android", "org.jetbrains.kotlin.android.gradle.plugin", "1.9.22"),
    ("androidx.core", "core-ktx", "1.13.1"),
    ("androidx.appcompat", "appcompat", "1.7.0"),
    ("com.google.android.material", "material", "1.12.0"),
    ("androidx.constraintlayout", "constraintlayout", "2.1.4"),
    ("com.squareup.okhttp3", "okhttp", "4.12.0"),
    ("org.jetbrains.kotlinx", "kotlinx-coroutines-android", "1.8.0"),
    ("org.nanohttpd", "nanohttpd", "2.3.1"),  # 2.3.2 未发布到 Central，最高 2.3.1
    # Kotlin 插件在应用时自动往编译 classpath 里加的 stdlib（与插件同版本），
    # 但它的 POM 里把 stdlib 排除了，所以必须显式列为根，否则 Gradle 离线解析不到 1.9.22。
    ("org.jetbrains.kotlin", "kotlin-stdlib", "1.9.22"),
    ("org.jetbrains.kotlin", "kotlin-stdlib-jdk7", "1.9.22"),
    ("org.jetbrains.kotlin", "kotlin-stdlib-jdk8", "1.9.22"),
    ("org.jetbrains.kotlin", "kotlin-reflect", "1.9.22"),
    # kotlin-compiler-embeddable 的运行时依赖：应在遍历中自动带上，但并行遍历曾丢过
    # 这两个任务，显式列根兜底。
    ("org.jetbrains.kotlin", "kotlin-script-runtime", "1.9.22"),
    ("org.jetbrains.kotlin", "kotlin-reflect", "1.6.10"),
    # AGP 在 viewBinding 开启时自动加的依赖（与 AGP 同版本），POM 里不出现，需显式列根。
    ("androidx.databinding", "viewbinding", "8.3.2"),
    # Gradle 图解析选出的最高版本（由 lifecycle 2.6.2 的 dependencyManagement/冲突解决
    # 提升而来），POM 依赖遍历覆盖不到（声明只在 dependencyManagement 或 .module 变体里），
    # 需显式列根。kotlin-stdlib-common 1.9.22 同理：Gradle 从 kotlin-stdlib 1.9.22 派生。
    ("org.jetbrains.kotlin", "kotlin-stdlib-common", "1.9.22"),
    ("org.jetbrains.kotlinx", "kotlinx-coroutines-core", "1.8.0"),
    ("androidx.lifecycle", "lifecycle-viewmodel", "2.6.2"),
    ("androidx.lifecycle", "lifecycle-viewmodel-savedstate", "2.6.2"),
    ("androidx.lifecycle", "lifecycle-livedata", "2.6.2"),
    ("androidx.lifecycle", "lifecycle-livedata-core", "2.6.2"),
    # .module dependencyConstraints 升级后的版本（lifecycle-process 2.6.2、
    # emoji2-views-helper 1.3.0），约束遍历也会带上，这里显式列根兜底。
    ("androidx.lifecycle", "lifecycle-process", "2.6.2"),
    ("androidx.emoji2", "emoji2-views-helper", "1.3.0"),
]

SKIP_SCOPES = {"test", "provided", "system"}
WORKERS = 8


def ga_path(group, artifact):
    return group.replace(".", "/") + "/" + artifact


def atomic_write(dest, data):
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = dest + f".tmp{threading.get_ident()}"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, dest)


def fetch(url, retries=2):
    last = None
    for i in range(retries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "CenShare-mirror/1.0"})
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.read()
        except Exception as e:  # noqa: BLE001
            last = e
            time.sleep(0.5 + i)
    raise RuntimeError(f"fetch failed {url}: {last}")


def fetch_any(rel_path):
    for repo in REPOS:
        try:
            return fetch(repo + rel_path)
        except Exception:
            continue
    raise RuntimeError(f"not found in any repo: {rel_path}")


def strip_ns(tag):
    return tag.split("}", 1)[-1]


def children(elem, name):
    return [c for c in elem if strip_ns(c.tag) == name]


def child(elem, name):
    for c in elem:
        if strip_ns(c.tag) == name:
            return c
    return None


def text(elem, name, default=None):
    c = child(elem, name)
    if c is None or c.text is None:
        return default
    return c.text.strip()


class Pom:
    def __init__(self, group, artifact, version, xml_bytes):
        self.group, self.artifact, self.version = group, artifact, version
        self.root = ET.fromstring(xml_bytes)
        self.parent = None
        p = child(self.root, "parent")
        if p is not None:
            self.parent = (text(p, "groupId"), text(p, "artifactId"), text(p, "version"))
        self.properties = {}
        props = child(self.root, "properties")
        if props is not None:
            for c in props:
                if c.text:
                    self.properties[strip_ns(c.tag)] = c.text.strip()
        self.packaging = text(self.root, "packaging", "jar")
        self.dep_mgmt = {}
        self.bom_imports = []
        dm = child(self.root, "dependencyManagement")
        if dm is not None:
            deps = child(dm, "dependencies")
            if deps is not None:
                for d in children(deps, "dependency"):
                    g, a, v = text(d, "groupId"), text(d, "artifactId"), text(d, "version")
                    scope = text(d, "scope", "compile")
                    if scope == "import" and text(d, "type") == "pom":
                        self.bom_imports.append((g, a, v))
                    elif g and a and v:
                        self.dep_mgmt[(g, a)] = v
        self.dependencies = []
        deps = child(self.root, "dependencies")
        if deps is not None:
            for d in children(deps, "dependency"):
                ex = child(d, "exclusions")
                self.dependencies.append(
                    {
                        "groupId": text(d, "groupId"),
                        "artifactId": text(d, "artifactId"),
                        "version": text(d, "version"),
                        "scope": text(d, "scope", "compile"),
                        "optional": text(d, "optional", "false") == "true",
                        "type": text(d, "type", "jar"),
                        "exclusions": [
                            (text(e, "groupId"), text(e, "artifactId"))
                            for e in (children(ex, "exclusion") if ex is not None else [])
                        ],
                    }
                )


class Resolver:
    def __init__(self, repo_dir):
        self.repo_dir = repo_dir
        self.lock = threading.Lock()
        self.pom_cache = {}
        self.visited = set()
        self.artifacts = []
        self.failures = []
        self.constraint_targets = set()  # (g,a,v) reached only via .module constraints

    def pom_path(self, g, a, v):
        return os.path.join(self.repo_dir, ga_path(g, a), v, f"{a}-{v}.pom")

    def get_pom(self, g, a, v):
        key = (g, a, v)
        with self.lock:
            if key in self.pom_cache:
                return self.pom_cache[key]
        dest = self.pom_path(g, a, v)
        if os.path.exists(dest):
            data = open(dest, "rb").read()
        else:
            data = fetch_any(f"{ga_path(g, a)}/{v}/{a}-{v}.pom")
            atomic_write(dest, data)
        pom = Pom(g, a, v, data)
        with self.lock:
            self.pom_cache.setdefault(key, pom)
            return self.pom_cache[key]

    def subst(self, s, props, g, a, v=None):
        if s is None:
            return None
        out = s
        for _ in range(5):
            m = re.search(r"\$\{([^}]+)\}", out)
            if not m:
                break
            key = m.group(1)
            val = props.get(key)
            if val is None:
                val = {"project.groupId": g, "project.artifactId": a,
                       "project.version": v or ""}.get(key)
                if val is None:
                    break
            out = out.replace("${" + key + "}", val)
        return out

    def pick_version(self, g, a, spec):
        if not spec or (not spec.startswith("[") and not spec.startswith("(")):
            return spec
        # "[x]" = exactly version x (Maven exact-version range syntax)
        m1 = re.match(r"^\[([^\[\],]+)\]$", spec.strip())
        if m1:
            return m1.group(1)
        m = re.match(r"^([\[\(])([^,]*),([^,\]\)]*)([\]\)])$", spec.strip())
        if not m:
            return spec
        lo_b, lo, hi, hi_b = m.groups()
        try:
            data = fetch_any(f"{ga_path(g, a)}/maven-metadata.xml")
            versions = re.findall(r"<version>([^<]+)</version>", data.decode())
        except Exception:
            return None
        cands = [ver for ver in versions
                 if (not lo or ver > lo or (lo_b == "[" and ver == lo))
                 and (not hi or ver < hi or (hi_b == "]" and ver == hi))]
        return cands[-1] if cands else None

    def effective(self, g, a, v):
        chain, seen, cur = [], set(), (g, a, v)
        while cur and cur not in seen:
            seen.add(cur)
            pom = self.get_pom(*cur)
            chain.append(pom)
            cur = pom.parent
        chain.reverse()
        props, mgmt, deps = {}, {}, []
        for pom in chain:
            props.update(pom.properties)
            mgmt.update(pom.dep_mgmt)
            deps.extend(pom.dependencies)
        for pom in chain:
            for (bg, ba, bv) in pom.bom_imports:
                try:
                    # ${project.version} in a BOM import = the importing project's version
                    bv2 = self.subst(bv, props, bg, ba, pom.version)
                    bprops, bmgmt, _ = self.effective(bg, ba, bv2)
                    props.update(bprops)
                    for k, val in bmgmt.items():
                        mgmt.setdefault(k, val)
                except Exception as e:  # noqa: BLE001
                    print(f"  warn: BOM {bg}:{ba}:{bv} failed: {e}", flush=True)
        return props, mgmt, deps

    def module_path(self, g, a, v):
        return os.path.join(self.repo_dir, ga_path(g, a), v, f"{a}-{v}.module")

    def get_module(self, g, a, v):
        """Fetch Gradle Module Metadata (.module) if published; return parsed JSON or None.
        Also follows `available-at` redirects for JVM variants (KMP artifacts whose
        main jar is metadata-only, e.g. androidx.annotation -> annotation-jvm)."""
        dest = self.module_path(g, a, v)
        if os.path.exists(dest):
            data = open(dest, "rb").read()
        else:
            try:
                data = fetch_any(f"{ga_path(g, a)}/{v}/{a}-{v}.module")
            except Exception:
                return None
            atomic_write(dest, data)
        try:
            import json
            return json.loads(data.decode())
        except Exception:
            return None

    def mirror_module_files(self, g, a, v):
        """Download every file listed in the module's .module variants
        (e.g. kotlin-gradle-plugin-1.9.22-gradle82.jar for Gradle 8.2+).
        Gradle resolves variant artifacts from .module metadata, not the POM,
        so the plain <artifact>-<version>.jar is not enough."""
        mod = self.get_module(g, a, v)
        if not mod:
            return
        for variant in mod.get("variants", []):
            for f in variant.get("files", []):
                name = f.get("name")
                url = f.get("url")
                if not name or not url:
                    continue
                dest = os.path.join(self.repo_dir, ga_path(g, a), v, name)
                if os.path.exists(dest):
                    continue
                try:
                    data = fetch_any(f"{ga_path(g, a)}/{v}/{url}")
                    atomic_write(dest, data)
                    print(f"  + {g}:{a}:{v} [variant {name}]", flush=True)
                except Exception:
                    pass  # best effort: sources/klibs may not exist

    def module_dependencies(self, g, a, v):
        """Dependencies declared in .module variant metadata for JVM variants.
        Gradle uses these (not just the POM) for resolution — e.g.
        kotlinx-coroutines-android's .module requires kotlinx-coroutines-core,
        which its POM does not declare."""
        mod = self.get_module(g, a, v)
        if not mod:
            return []
        out = []
        for variant in mod.get("variants", []):
            attrs = variant.get("attributes", {})
            usage = attrs.get("org.gradle.usage")
            platform = attrs.get("org.jetbrains.kotlin.platform.type")
            if usage not in ("java-api", "java-runtime") and platform != "jvm":
                continue
            for dep in variant.get("dependencies", []):
                dg, da = dep.get("group"), dep.get("module")
                ver = dep.get("version")
                if not dg or not da or not ver:
                    continue
                if isinstance(ver, dict):
                    raw = ver.get("requires") or ver.get("prefers")
                else:
                    raw = ver
                if not raw:
                    continue
                rv = self.pick_version(dg, da, raw)
                if rv:
                    out.append((dg, da, rv))
        return out

    def module_constraints(self, g, a, v):
        """dependencyConstraints from .module variant metadata (JVM variants).
        AndroidX publishes constraints aligning all sibling modules to one
        version (e.g. lifecycle 2.6.2 constrains lifecycle-process to 2.6.2).
        Gradle upgrades any in-graph module to the constrained version, so
        the constrained artifact must exist in the mirror even though no POM
        declares it as a dependency."""
        mod = self.get_module(g, a, v)
        if not mod:
            return []
        out = []
        for variant in mod.get("variants", []):
            attrs = variant.get("attributes", {})
            usage = attrs.get("org.gradle.usage")
            platform = attrs.get("org.jetbrains.kotlin.platform.type")
            if usage not in ("java-api", "java-runtime") and platform != "jvm":
                continue
            for c in variant.get("dependencyConstraints", []):
                dg, da = c.get("group"), c.get("module")
                ver = c.get("version")
                if not dg or not da or not ver:
                    continue
                if isinstance(ver, dict):
                    raw = ver.get("requires") or ver.get("prefers")
                else:
                    raw = ver
                if not raw:
                    continue
                rv = self.pick_version(dg, da, raw)
                if rv:
                    out.append((dg, da, rv))
        return out

    def module_redirects(self, g, a, v):
        mod = self.get_module(g, a, v)
        if not mod:
            return []
        out = []
        for variant in mod.get("variants", []):
            avail = variant.get("available-at")
            if not avail:
                continue
            attrs = variant.get("attributes", {})
            usage = attrs.get("org.gradle.usage", "")
            plat = attrs.get("org.jetbrains.kotlin.platform.type", "")
            if usage in ("java-api", "java-runtime") or plat == "jvm":
                out.append((avail["group"], avail["module"], avail["version"]))
        return out

    def resolve_one(self, task):
        g, a, v, exclusions = task
        with self.lock:
            if (g, a, v) in self.visited or (g, a) in exclusions:
                return []
            self.visited.add((g, a, v))
        try:
            props, mgmt, deps = self.effective(g, a, v)
        except Exception as e:  # noqa: BLE001
            if (g, a, v) in self.constraint_targets:
                # Constraint-only target that does not exist: Gradle only needs
                # it if it is actually in the graph, so a missing one is fine.
                print(f"  skip constraint-only {g}:{a}:{v} (not published)", flush=True)
                return []
            with self.lock:
                self.failures.append(f"{g}:{a}:{v}: {e}")
            print(f"  FAIL {g}:{a}:{v}: {e}", flush=True)
            return []
        pom = self.get_pom(g, a, v)
        ext = {"jar": "jar", "aar": "aar", "bundle": "jar", "pom": None}.get(pom.packaging, "jar")
        if ext:
            dest = os.path.join(self.repo_dir, ga_path(g, a), v, f"{a}-{v}.{ext}")
            if not os.path.exists(dest):
                try:
                    data = fetch_any(f"{ga_path(g, a)}/{v}/{a}-{v}.{ext}")
                    atomic_write(dest, data)
                    print(f"  + {g}:{a}:{v} ({ext}, {len(data)} bytes)", flush=True)
                except Exception as e:  # noqa: BLE001
                    if (g, a, v) in self.constraint_targets:
                        print(f"  skip constraint-only artifact {g}:{a}:{v} (not published)", flush=True)
                        return []
                    with self.lock:
                        self.failures.append(f"{g}:{a}:{v} artifact: {e}")
                    print(f"  FAIL artifact {g}:{a}:{v}: {e}", flush=True)
            with self.lock:
                self.artifacts.append((g, a, v, ext))
        children_tasks = []
        for d in deps:
            if d["scope"] in SKIP_SCOPES or d["optional"] or d["type"] not in ("jar", "aar", "bundle"):
                continue
            # groupId/artifactId can also contain ${...} (e.g. ${project.groupId})
            dg = self.subst(d["groupId"], props, g, a, v)
            da = self.subst(d["artifactId"], props, g, a, v)
            if dg is None or da is None:
                continue
            dv = d["version"] or mgmt.get((dg, da))
            if dv is None:
                print(f"  warn: no version for {dg}:{da} (from {g}:{a})", flush=True)
                continue
            dv = self.subst(dv, props, dg, da, v)
            dv = self.pick_version(dg, da, dv)
            if dv is None:
                print(f"  warn: cannot resolve version for {dg}:{da}", flush=True)
                continue
            new_excl = exclusions | {(x[0], x[1]) for x in d["exclusions"]}
            children_tasks.append((dg, da, dv, new_excl))
        # KMP redirect: follow .module `available-at` for JVM variants so Gradle
        # resolves the real JVM module (e.g. androidx.annotation -> annotation-jvm).
        try:
            for (rg, ra, rv) in self.module_redirects(g, a, v):
                children_tasks.append((rg, ra, rv, exclusions))
        except Exception as e:  # noqa: BLE001
            print(f"  warn: .module redirect failed for {g}:{a}:{v}: {e}", flush=True)
        # .module variant dependencies: Gradle uses these in addition to the POM.
        try:
            for (rg, ra, rv) in self.module_dependencies(g, a, v):
                children_tasks.append((rg, ra, rv, exclusions))
        except Exception as e:  # noqa: BLE001
            print(f"  warn: .module deps failed for {g}:{a}:{v}: {e}", flush=True)
        # .module dependencyConstraints: AndroidX aligns sibling modules to one
        # version; Gradle upgrades any in-graph module to the constrained
        # version, so the constrained artifact must be mirrored too.
        try:
            for (rg, ra, rv) in self.module_constraints(g, a, v):
                with self.lock:
                    self.constraint_targets.add((rg, ra, rv))
                children_tasks.append((rg, ra, rv, exclusions))
        except Exception as e:  # noqa: BLE001
            print(f"  warn: .module constraints failed for {g}:{a}:{v}: {e}", flush=True)
        # Variant artifacts: .module may point Gradle at files other than the
        # plain <artifact>-<version>.jar (e.g. kotlin-gradle-plugin-*-gradle82.jar).
        try:
            self.mirror_module_files(g, a, v)
        except Exception as e:  # noqa: BLE001
            print(f"  warn: .module files failed for {g}:{a}:{v}: {e}", flush=True)
        return children_tasks


def main():
    repo_dir = os.path.abspath(sys.argv[1])
    os.makedirs(repo_dir, exist_ok=True)
    r = Resolver(repo_dir)
    q = queue.Queue()
    for root in ROOTS:
        q.put((root[0], root[1], root[2], frozenset()))

    def worker():
        while True:
            task = q.get()
            if task is None:
                q.task_done()
                return
            try:
                for child_task in r.resolve_one(task):
                    q.put(child_task)
            except Exception as e:  # noqa: BLE001
                print(f"  worker error on {task}: {e}", flush=True)
            finally:
                q.task_done()

    threads = [threading.Thread(target=worker, daemon=True) for _ in range(WORKERS)]
    for t in threads:
        t.start()
    q.join()
    for _ in threads:
        q.put(None)
    for t in threads:
        t.join()

    seen = {}
    for (g, a, v, _e) in r.artifacts:
        seen.setdefault((g, a), set()).add(v)
    for (g, a), versions in seen.items():
        d = os.path.join(repo_dir, ga_path(g, a))
        xml = (
            '<?xml version="1.0" encoding="UTF-8"?>\n<metadata>\n'
            f"  <groupId>{g}</groupId>\n  <artifactId>{a}</artifactId>\n"
            "  <versioning>\n    <latest>" + sorted(versions)[-1] + "</latest>\n"
            "    <release>" + sorted(versions)[-1] + "</release>\n    <versions>\n"
            + "".join(f"      <version>{v}</version>\n" for v in sorted(versions))
            + "    </versions>\n  </versioning>\n</metadata>\n"
        )
        open(os.path.join(d, "maven-metadata.xml"), "w").write(xml)

    print(f"\nartifacts: {len(r.artifacts)}, failures: {len(r.failures)}")
    for f in r.failures:
        print("  FAILED:", f)
    total = sum(
        os.path.getsize(os.path.join(repo_dir, ga_path(g, a), v, f"{a}-{v}.{e}"))
        for (g, a, v, e) in r.artifacts
        if os.path.exists(os.path.join(repo_dir, ga_path(g, a), v, f"{a}-{v}.{e}"))
    )
    print(f"repo size: {total / 1048576:.1f} MiB at {repo_dir}")


if __name__ == "__main__":
    main()
