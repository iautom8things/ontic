"""Stage the native PG17 runtime and check its complete loader dependency tree."""
import graphlib
import hashlib
import os
import re
import shutil
import subprocess as sp
import sys
from pathlib import Path

MAC = sys.platform == "darwin"
TOOLS = ("initdb", "pg_ctl", "postgres", "psql", "pg_dump", "pg_restore", "pg_config")
MODULES = ("dict_snowball", "pg_trgm", "plpgsql")
GLIBC = re.compile(r"(?:ld-linux-[\w-]+|lib(?:c|m|pthread|dl|rt|resolv|util|anl))\.so\.\d+")


def output(*args):
    return sp.check_output(args, text=True).strip()


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def internal_links(root):
    for path in root.rglob("*"):
        if path.is_symlink():
            require(not path.readlink().is_absolute() and
                    path.resolve(strict=True).is_relative_to(root.resolve()), f"Unsafe link {path}")


def copy_data(source, dest, *excluded):
    source = source.resolve(strict=True)
    shutil.copytree(source, dest, symlinks=True, ignore=shutil.ignore_patterns(*excluded))
    directories = graphlib.TopologicalSorter()
    for link in dest.rglob("*"):
        if not link.is_symlink():
            if link.is_dir():
                directories.add(link.parent, link)
            continue
        # PGDG links optional dictionaries into the host's spelling packages.
        # Keep only targets that were copied as part of this data tree.
        original = source / link.relative_to(dest)
        link.unlink()
        try:
            target = original.resolve(strict=True)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except (OSError, RuntimeError) as error:
            raise ValueError(f"Invalid data link {original}") from error
        if not target.is_relative_to(source):
            continue
        relative = target.relative_to(source)
        if any(part in excluded for part in relative.parts):
            continue
        if target.is_dir():
            directories.add(link.parent, dest / relative)
        link.symlink_to(os.path.relpath(dest / relative, link.parent))
    # Resolving each link alone misses cycles through sibling directories.
    try:
        directories.prepare()
    except graphlib.CycleError as error:
        raise ValueError(f"Recursive data directory in {source}") from error


def mac_links(path):
    return [line.strip().split(" (compatibility")[0]
            for line in output("otool", "-L", path).splitlines()[1:]
            if not line.strip().startswith(("/System/Library/", "/usr/lib/"))]


def rpaths(path):
    return re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset", output("otool", "-l", path))


def linux_links(path):
    for line in output("ldd", path).splitlines():
        line = line.strip()
        if line == "statically linked" or line.startswith("linux-vdso"):
            continue
        name, _, resolved = line.partition(" => ")
        source = Path((resolved or name).split(" (0x")[0])
        require(source.is_absolute() and source.is_file(), f"{path}: {line}")
        if GLIBC.fullmatch(source.name) and str(source).startswith(("/lib/", "/lib64/", "/usr/lib/")):
            continue
        yield source


def owner(src):
    if MAC:
        keg = next((p for p in src.parents if p.parent.parent.name == "Cellar"), None)
        require(keg, f"No Homebrew package for {src}")
        return keg.parent.name, keg.name, keg
    # Older Debian packages may record /lib instead of its merged-/usr path.
    for path in dict.fromkeys([str(src), str(src).removeprefix("/usr")]):
        try:
            match = sp.check_output(["dpkg", "-S", path], text=True, stderr=sp.DEVNULL)
        except sp.CalledProcessError:
            continue
        package, _, found = match.strip().partition(": ")
        require(found == path, f"Ambiguous package for {src}")
        version = output("dpkg-query", "-W", "-f=${Version}", package)
        return package.split(":")[0], version, None
    raise ValueError(f"No Debian package for {src}")


def notice(name, version, keg):
    if keg:
        files = [p for p in sorted(keg.iterdir()) if p.is_file() and
                 p.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "NOTICE"))]
        licenses = Path(__file__).parent / "licenses"
        if name == "lz4":
            # The bottle ships only the license index, which refers to lib/LICENSE.
            require(re.fullmatch(r"1\.\d+\.\d+(?:_\d+)?", version), f"Unsupported lz4 {version}")
            index = keg / "LICENSE"
            require(index in files and re.search(
                rb"(?m)^- all files in the `lib` directory use a BSD 2-Clause license$", index.read_bytes()),
                "Unexpected lz4 license index")
            license_file = licenses / "lz4-1.x.txt"
            require(hashlib.sha256(license_file.read_bytes()).hexdigest() ==
                    "8b58c446121a109ccf32edc094bba3010a3d85e4ee3702950db55e4d3e87736c",
                    "Unexpected lz4 library license")
            files.append(license_file)
        elif name == "gettext":
            # The keg's GPL covers the tools. PostgreSQL links the LGPL library.
            files.append(licenses / "libintl-LGPL-2.1-or-later.txt")
    else:
        copyright_file = Path("/usr/share/doc") / name / "copyright"
        files = [copyright_file]
        references = re.findall(rb"/usr/share/common-licenses/([\w.-]+)", copyright_file.read_bytes())
        for ref in sorted(set(references)):
            files.append(Path("/usr/share/common-licenses") / ref.decode().rstrip("."))
    body = b"\n".join(p.read_bytes() for p in files)
    require(len(body) > 900 and re.search(rb"copyright|permission|redistribution", body, re.I),
            f"Missing full license for {name}")
    return body


def native_inventory(lib, sources, prefix):
    packages = {}
    texts = {}
    owners = {}
    for path in sorted(lib.iterdir()):
        src = sources[path.resolve()]
        if src.is_relative_to(prefix):
            package = "postgres"
        else:
            if src not in owners:
                owners[src] = owner(src)
            name, version, keg = owners[src]
            package = "native-" + name
            if package not in packages:
                texts[package] = notice(name, version, keg)
                license_id = "LGPL-2.1-or-later" if keg and name == "gettext" else "See bundled copyright and license"
                packages[package] = dict(version=version, license=license_id)
            require(packages[package]["version"] == version, f"Conflicting versions for {name}")
        packages.setdefault(package, {}).setdefault("libraries", []).append(path.name)
    verify_inventory(lib, packages)
    return packages, texts


def verify_inventory(lib, packages):
    names = [file for entry in packages.values() for file in entry.get("libraries", [])]
    require(names and sorted(names) == sorted(p.name for p in lib.iterdir()),
            "Missing, duplicate or stale PostgreSQL library attribution")
    print(f"{len(names)} PostgreSQL library files attributed to "
          f"{sum('libraries' in p for p in packages.values())} packages")


def stage(prefix, root):
    root = root.resolve()
    prefix = prefix.resolve()
    config = prefix / "bin/pg_config"
    # Postgres locates data by matching the compiled bin suffix against the
    # real executable path. Recreate just that layout below a private prefix.
    paths = [Path(output(config, flag)) for flag in ("--bindir", "--sharedir", "--pkglibdir")]
    base = Path(os.path.commonpath(paths))
    require(base != Path("/") and paths[0] == prefix / "bin", "Unexpected PG17 layout")
    binaries, share, lib = [root / path.relative_to(base) for path in paths]
    source = prefix / "share/postgresql" if MAC else paths[1]
    modules = prefix / "lib/postgresql" if MAC else paths[2]
    copyright_file = prefix / "COPYRIGHT" if MAC else Path("/usr/share/doc/postgresql-17/copyright")
    binaries.mkdir(parents=True)
    lib.mkdir(parents=True)
    if binaries != root / "bin":
        (root / "bin").symlink_to(binaries.relative_to(root))
    shutil.copyfile(copyright_file, root / "COPYRIGHT")
    copy_data(source, share, "man", "doc")
    if not MAC and (source.parent / "postgresql.conf.sample").is_file():
        shutil.copyfile(source.parent / "postgresql.conf.sample", share.parent / "postgresql.conf.sample")
    if not (share / "timezone").exists():
        copy_data(Path("/usr/share/zoneinfo"), share / "timezone", "localtime")
    sources = {}

    def add(source, directory=lib):
        src = source.resolve(strict=True)
        dest = directory / src.name
        if source.name != src.name:
            link = directory / source.name
            if not link.is_symlink():
                link.symlink_to(src.name)
            require(link.readlink() == Path(src.name), f"Conflicting link {link}")
        if dest in sources:
            require(sources[dest] == src, f"Conflicting dependency {src}")
            return
        sources[dest] = src
        shutil.copyfile(src, dest)
        dest.chmod(0o755)
        if MAC:
            # Short names also fit dylibs built without extra header padding.
            options = []
            for dep in mac_links(src):
                local = dep.replace("@loader_path/", str(src.parent) + "/")
                target = Path(local)
                require(target.is_absolute(), f"Unresolved load command {dep}")
                if target.resolve() == src:
                    options.extend(["-id", "@loader_path/" + dest.name])
                else:
                    add(target)
                    relative = os.path.relpath(lib / target.name, directory)
                    options.extend(["-change", dep, "@loader_path/" + relative])
            for search in rpaths(src):
                options.extend(["-delete_rpath", search])
            if options:
                sp.run(["install_name_tool", *options, dest], check=True, stderr=sp.PIPE)
            sp.run(["codesign", "--force", "--sign", "-", "--identifier", dest.name, dest],
                   check=True, stderr=sp.PIPE)
        else:
            for dep in linux_links(src):
                add(dep)
            search = "$ORIGIN" if directory == lib else "$ORIGIN/../lib"
            sp.run(["patchelf", "--set-rpath", search, dest], check=True)

    for name in TOOLS:
        add(prefix / "bin" / name, binaries)
    suffix = ".dylib" if MAC else ".so"
    for name in MODULES:
        add(modules / (name + suffix))
    for module in sorted(modules.glob("*_and_*" + suffix)):
        add(module)
    if MAC:
        add(modules / "libpq.dylib")
    verify(root)
    return native_inventory(lib, sources, prefix)


def verify(root):
    root = root.resolve()
    internal_links(root)
    binaries = (root / "bin").resolve()
    share, lib = [Path(output(binaries / "pg_config", flag)) for flag in ("--sharedir", "--pkglibdir")]
    for directory in [share, lib]:
        require(directory.resolve().is_relative_to(root), f"Host PostgreSQL path {directory}")
    for pattern in ("timezone/UTC", "extension/pg_trgm.control", "extension/pg_trgm--*.sql"):
        require(any(p.is_file() for p in share.glob(pattern)), f"Missing {pattern}")
    require(any(lib.glob("pg_trgm.*")), "Missing pg_trgm module")
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        if path.parent != binaries and not re.search(r"\.(dylib|so)(\.|$)", path.name):
            continue
        if MAC:
            require(not rpaths(path), f"Unexpected rpath in {path}")
            for dep in mac_links(path):
                target = path.parent / dep.removeprefix("@loader_path/")
                require(dep.startswith("@loader_path/") and target.is_file() and
                        target.resolve().is_relative_to(root), f"{path}: {dep}")
            sp.run(["codesign", "--verify", path], check=True)
        else:
            expected = "$ORIGIN" if path.parent == lib else "$ORIGIN/../lib"
            for needed in output("patchelf", "--print-needed", path).splitlines():
                require("/" not in needed, f"Unexpected DT_NEEDED {needed} in {path}")
            require(output("patchelf", "--print-rpath", path) == expected, f"Bad RUNPATH {path}")
            for dep in linux_links(path):
                require(dep.resolve().is_relative_to(root), f"Host library {dep} in {path}")
    print("PostgreSQL 17 portable paths, shared libraries and pg_trgm OK")
    require(all(p.parent == lib for p in root.rglob("*") if
                re.search(r"\.(dylib|so)(\.|$)", p.name)), "Library outside PostgreSQL library directory")
    return lib
