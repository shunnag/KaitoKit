#!/usr/bin/env python3
"""Xcode 27 で build した test bundle と、その実行に要る xctest・framework・dylib を一つの directory へ集める。

macos-26 の runner は Xcode 27 の bundle を system の xctest では load できない。同梱した runner と依存だけで
動くように otool の依存を辿り、全ての実体に両 arch の slice があることを確かめる。
checkout の root で実行する。--self-test は偽の otool / lipo を使うため、macOS 以外でも動く。
"""

import argparse
from collections import deque
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile


ARCHITECTURES = ("arm64", "x86_64")
BUNDLES = ("KaitoKitTests", "KaitoKitCompatTests")


class BinaryTools:
    """otool / lipo の呼び出し。self-test は同じ method を持つ偽物に替える。"""

    def dependencies(self, binary, architecture):
        return subprocess.check_output([
            "otool", "-arch", architecture, "-L", str(binary)
        ], text=True)

    def load_commands(self, binary, architecture):
        return subprocess.check_output([
            "otool", "-arch", architecture, "-l", str(binary)
        ], text=True)

    def slices(self, binary):
        return subprocess.check_output(["lipo", "-archs", str(binary)], text=True).split()

    def verify_slice(self, binary, architecture):
        subprocess.run(["lipo", str(binary), "-verify_arch", architecture], check=True)


def system_path(path):
    return str(path).startswith(("/usr/lib/", "/System/Library/", "/Library/Apple/System/Library/"))


def expand(path, binary, executable):
    return Path(path.replace("@loader_path", str(binary.parent)).replace(
        "@executable_path", str(executable.parent)
    )).resolve()


def bundle_executable(info_plist):
    with info_plist.open("rb") as info:
        return plistlib.load(info)["CFBundleExecutable"]


class DependencyPackager:
    """roots から依存を幅優先で辿り、system 以外を stage へ写す。"""

    def __init__(self, tools, stage, runner, platform, search_paths):
        self.tools = tools
        self.stage = stage
        self.runtime = stage / ".build/ci-runtime"
        self.runner = runner
        self.platform = platform
        self.search_paths = search_paths
        self.resolved_rpaths = {}
        self.verified = set()
        self.copied = {}

    def resolve_dependency(self, name, binary, executable, rpaths):
        if name.startswith("@rpath/"):
            # 同じ install name は最初の解決先を使う（platform / SharedFrameworks の重複）。
            if name in self.resolved_rpaths:
                return self.resolved_rpaths[name]
            suffix = name.removeprefix("@rpath/")
            candidates = [directory / suffix for directory in [*rpaths, *self.search_paths]]
            if suffix.startswith("Testing.framework/"):
                # SharedFrameworks の Testing は arm64-only。同名の universal な platform copy を優先する。
                candidates.insert(0, self.platform / "Library/Frameworks" / suffix)
        else:
            candidates = [expand(name, binary, executable)]
        for candidate in candidates:
            if candidate.is_file():
                dependency = candidate.resolve()
                if name.startswith("@rpath/"):
                    self.resolved_rpaths[name] = dependency
                return dependency
        # shared cache 内の system dylib は file として存在しない。
        if not name.startswith("@") and system_path(Path(name)):
            return None
        raise RuntimeError(f"Cannot resolve {name} from {binary}")

    def verify_universal(self, binary):
        if binary not in self.verified:
            for architecture in ARCHITECTURES:
                self.tools.verify_slice(binary, architecture)
            self.verified.add(binary)

    def copy_dependencies(self, roots):
        for binary in roots:
            self.verify_universal(binary)
        queue = deque((binary, self.runner, architecture, []) for binary in roots for architecture in ARCHITECTURES)
        visited = set()
        while queue:
            binary, executable, architecture, inherited_rpaths = queue.popleft()
            binary = binary.resolve()
            if (binary, architecture) in visited or system_path(binary):
                continue
            visited.add((binary, architecture))
            dependencies = self.tools.dependencies(binary, architecture)
            loads = self.tools.load_commands(binary, architecture)
            print(dependencies, end="", flush=True)
            rpaths = [expand(match.group(1), binary, executable) for match in re.finditer(
                r"cmd LC_RPATH\n\s+cmdsize \d+\n\s+path (.*?) \(offset \d+\)", loads
            )]
            rpaths = list(dict.fromkeys([*rpaths, *inherited_rpaths]))
            weak = set(re.findall(
                r"cmd LC_LOAD_WEAK_DYLIB\n\s+cmdsize \d+\n\s+name (.*?) \(offset \d+\)", loads
            ))
            for name in re.findall(r"^\s+(.+?) \(compatibility version", dependencies, re.MULTILINE):
                if not name.startswith("@") and system_path(Path(name)):
                    continue
                dependency = self.resolve_dependency(name, binary, executable, rpaths)
                if dependency is None or dependency == binary or system_path(dependency):
                    continue
                if name in weak:
                    slices = self.tools.slices(dependency)
                    missing = [arch for arch in ARCHITECTURES if arch not in slices]
                    if missing:
                        print(f"Skip weak dependency ({architecture}; missing {missing}): {dependency}", flush=True)
                        continue
                # 全ての同梱依存は universal。strong dependency の slice 不足はここで失敗する。
                self.verify_universal(dependency)
                self.copy(name, dependency)
                queue.append((dependency, executable, architecture, rpaths))

    def copy(self, name, dependency):
        framework = next((p for p in dependency.parents if p.suffix == ".framework"), None)
        if framework:
            source, target = framework, self.runtime / "Frameworks" / framework.name
        else:
            source, target = dependency, self.runtime / "lib" / Path(name).name
        if target in self.copied and self.copied[target] != source:
            raise RuntimeError(f"Conflicting dependencies: {target}: {self.copied[target]} vs {source}")
        if target not in self.copied:
            self.copied[target] = source
            if framework:
                shutil.copytree(source, target, symlinks=True)
            else:
                shutil.copy2(source, target)
            print(f"Dependency: {source} -> {target.relative_to(self.stage)}", flush=True)

    def verify_copies(self):
        for target, source in self.copied.items():
            if source.suffix == ".framework":
                self.verify_universal(target / bundle_executable(source / "Resources/Info.plist"))
            else:
                self.verify_universal(target)


def package(root, products, stage, developer, runner, tools):
    runtime = stage / ".build/ci-runtime"
    for directory in (runtime / "bin", runtime / "lib", runtime / "Frameworks"):
        directory.mkdir(parents=True, exist_ok=True)
    (runtime / "checkout-path.txt").write_text(str(root) + "\n")

    platform = developer / "Platforms/MacOSX.platform/Developer"
    shutil.copy2(runner, runtime / "bin/xctest")
    search_paths = [
        platform / "Library/Frameworks", platform / "Library/PrivateFrameworks",
        platform / "usr/lib", platform / "usr/lib/swift/macosx",
        developer / "Library/Frameworks", developer / "Library/PrivateFrameworks",
        developer.parent / "SharedFrameworks",
        developer / "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx",
    ]
    products.relative_to(root / ".build")
    roots = [runner, products / "kaito"]
    for name in BUNDLES:
        bundle = products / f"{name}.xctest"
        if not bundle.is_dir():
            raise RuntimeError(f"Missing test bundle: {bundle}")
        relative = bundle.relative_to(root)
        target = stage / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(bundle, target, symlinks=True)
        (runtime / f"{name}-bundle.txt").write_text(str(relative) + "\n")
        roots.append(bundle / "Contents/MacOS" / bundle_executable(bundle / "Contents/Info.plist"))
        print(f"Package: {relative}", flush=True)
    # CLI test は bundle の隣を探す。Xcode 27 の Products/Debug の相対配置を保つ。
    shutil.copy2(products / "kaito", stage / (products / "kaito").relative_to(root))
    # .build/debug を直接使う fixture test にも、build が作った相対 symlink を保つ。
    debug_link = root / ".build/debug"
    debug_target = os.readlink(debug_link)
    if Path(debug_target).is_absolute() or debug_link.resolve() != products:
        raise RuntimeError(f"Unexpected .build/debug symlink: {debug_target}")
    (stage / ".build/debug").symlink_to(debug_target, target_is_directory=True)
    print(f"Package: .build/debug -> {debug_target}", flush=True)

    packager = DependencyPackager(tools, stage, runner, platform, search_paths)
    packager.copy_dependencies(roots)
    # source だけでなく artifact の実体にも両 arch があることを確かめる。
    for binary in roots:
        packager.verify_universal(runtime / "bin/xctest" if binary == runner else stage / binary.relative_to(root))
    packager.verify_copies()


def developer_directory():
    # xcrun と同じ Xcode を探す。自前 runner の DEVELOPER_DIR を優先する。
    developer = Path(os.environ.get("DEVELOPER_DIR") or subprocess.check_output(
        ["xcode-select", "-p"], text=True
    ).strip()).resolve()
    if developer.suffix == ".app":
        developer /= "Contents/Developer"
    return developer


class FakeTools:
    """self-test 用。登録した binary の otool / lipo の出力を、実物と同じ書式で返す。"""

    def __init__(self):
        self.binaries = {}
        self.verified = []

    def add(self, path, loads=(), weak=(), rpaths=(), slices=ARCHITECTURES):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(str(path), encoding="utf-8")
        self.binaries[path] = {"loads": loads, "weak": weak, "rpaths": rpaths, "slices": slices}
        return path

    def dependencies(self, binary, architecture):
        entry = self.binaries[binary]
        lines = [f"{binary}:"]
        for name in entry["loads"]:
            suffix = ", weak" if name in entry["weak"] else ""
            lines.append(f"\t{name} (compatibility version 1.0.0, current version 1.0.0{suffix})")
        return "\n".join(lines) + "\n"

    def load_commands(self, binary, architecture):
        entry = self.binaries[binary]
        commands = []
        for name in entry["loads"]:
            command = "LC_LOAD_WEAK_DYLIB" if name in entry["weak"] else "LC_LOAD_DYLIB"
            commands.append(f"          cmd {command}\n      cmdsize 96\n         name {name} (offset 24)\n"
                            "   time stamp 2 Thu Jan  1 09:00:02 1970\n      current version 1.0.0\n"
                            "compatibility version 1.0.0\n")
        commands.extend(f"          cmd LC_RPATH\n      cmdsize 48\n         path {path} (offset 12)\n"
                        for path in entry["rpaths"])
        return f"{binary}:\n" + "".join(f"Load command {index}\n{text}" for index, text in enumerate(commands))

    def slices(self, binary):
        return list(self.binaries[binary]["slices"])

    def verify_slice(self, binary, architecture):
        # 写した先の実体は、元の path を内容に持つ。
        source = Path(binary.read_text(encoding="utf-8"))
        self.verified.append((binary, architecture))
        if architecture not in self.binaries[source]["slices"]:
            raise subprocess.CalledProcessError(1, ["lipo", str(binary), "-verify_arch", architecture])


def self_test():
    def must_fail(message, action):
        try:
            action()
        except (RuntimeError, ValueError, subprocess.CalledProcessError) as error:
            assert message in str(error), f"unexpected self-test failure: {error}"
            return
        raise AssertionError("self-test accepted: " + message)

    def install_name(framework):
        return f"@rpath/{framework}.framework/Versions/A/{framework}"

    class Fixture:
        """最小の Xcode・checkout・build 済み bundle を作り、本番と同じ package() に渡す。"""

        def __init__(self, directory):
            self.tools = FakeTools()
            self.root = directory / "checkout"
            self.stage = directory / "stage"
            self.developer = directory / "Xcode.app/Contents/Developer"
            self.platform = self.developer / "Platforms/MacOSX.platform/Developer"
            self.shared = self.developer.parent / "SharedFrameworks"
            self.products = self.root / ".build/out/Products/Debug"
            self.runner = self.tools.add(self.platform / "Library/Xcode/Agents/xctest",
                                         loads=["/usr/lib/libSystem.B.dylib"])
            self.tools.add(self.products / "kaito", loads=["/usr/lib/libSystem.B.dylib"])
            for name in BUNDLES:
                self.bundle(name)
            (self.root / ".build/debug").symlink_to("out/Products/Debug", target_is_directory=True)

        def bundle(self, name, **binary):
            contents = self.products / f"{name}.xctest/Contents"
            self.tools.add(contents / "MacOS" / name, **binary)
            (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": name}))

        def framework(self, directory, name, **binary):
            framework = directory / f"{name}.framework"
            executable = self.tools.add(framework / "Versions/A" / name, **binary)
            (framework / "Versions/A/Resources").mkdir()
            (framework / "Versions/A/Resources/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": name}))
            (framework / "Versions/Current").symlink_to("A", target_is_directory=True)
            (framework / name).symlink_to(f"Versions/Current/{name}")
            (framework / "Resources").symlink_to("Versions/Current/Resources", target_is_directory=True)
            return executable

        def package(self):
            output = io.StringIO()
            with redirect_stdout(output):
                package(self.root, self.products, self.stage, self.developer, self.runner, self.tools)
            return output.getvalue()

        def packaged(self, directory):
            return sorted(path.name for path in (self.stage / ".build/ci-runtime" / directory).iterdir())

    with tempfile.TemporaryDirectory() as temporary:
        # macOS の一時 directory は symlink の下にある。本番の root と同じく解決した path を使う。
        base = Path(temporary).resolve()

        # 依存の依存まで辿る。rpath は load 元から引き継ぎ、自分自身の install name と system は写さない。
        # weak dependency は、両 arch がそろうものだけ写す。
        fixture = Fixture(base / "closure")
        extra = base / "closure/extra"
        fixture.bundle("KaitoKitTests",
                       loads=[install_name("Direct"), install_name("WeakUniversal"), install_name("WeakArm"),
                              "/usr/lib/swift/libswiftCore.dylib"],
                       weak=[install_name("WeakUniversal"), install_name("WeakArm")], rpaths=[str(extra)])
        fixture.framework(fixture.shared, "Direct", loads=[install_name("Direct"), "@rpath/libIndirect.dylib"])
        fixture.framework(fixture.shared, "WeakUniversal")
        weak_arm = fixture.framework(fixture.shared, "WeakArm", loads=["@rpath/libUnreached.dylib"], slices=["arm64"])
        fixture.tools.add(extra / "libIndirect.dylib", loads=["@rpath/libIndirect.dylib", "@loader_path/libBeside.dylib"])
        fixture.tools.add(extra / "libBeside.dylib")
        output = fixture.package()
        runtime = fixture.stage / ".build/ci-runtime"
        assert fixture.packaged("Frameworks") == ["Direct.framework", "WeakUniversal.framework"]
        assert fixture.packaged("lib") == ["libBeside.dylib", "libIndirect.dylib"]
        for architecture in ARCHITECTURES:
            assert f"Skip weak dependency ({architecture}; missing ['x86_64']): {weak_arm}\n" in output
        assert output.count("Dependency: ") == 4
        assert os.readlink(runtime / "Frameworks/Direct.framework/Direct") == "Versions/Current/Direct"
        assert os.readlink(fixture.stage / ".build/debug") == "out/Products/Debug"
        assert (runtime / "checkout-path.txt").read_text() == f"{fixture.root}\n"
        assert (runtime / "KaitoKitTests-bundle.txt").read_text() == ".build/out/Products/Debug/KaitoKitTests.xctest\n"
        assert (fixture.stage / ".build/debug/KaitoKitCompatTests.xctest/Contents/MacOS/KaitoKitCompatTests").is_file()
        # 元の binary だけでなく、写した全ての実体の slice を両 arch で確かめている。
        for copy in (runtime / "bin/xctest", fixture.stage / ".build/out/Products/Debug/kaito",
                     runtime / "Frameworks/Direct.framework/Direct", runtime / "lib/libIndirect.dylib"):
            assert [item for item in fixture.tools.verified if item[0] == copy] == [(copy, "arm64"), (copy, "x86_64")]

        # 同じ slice 不足でも、strong dependency なら失敗する。
        fixture = Fixture(base / "strong")
        fixture.bundle("KaitoKitTests", loads=[install_name("StrongArm")])
        fixture.framework(fixture.shared, "StrongArm", slices=["arm64"])
        must_fail("'-verify_arch', 'x86_64'", fixture.package)

        # 同じ install name は、後の load 元の rpath が別の copy を指しても、最初の解決先だけを使う。
        fixture = Fixture(base / "duplicate")
        first, second = base / "duplicate/first", base / "duplicate/second"
        fixture.bundle("KaitoKitTests", loads=["@rpath/libSame.dylib"], rpaths=[str(first)])
        fixture.bundle("KaitoKitCompatTests", loads=["@rpath/libSame.dylib"], rpaths=[str(second)])
        source = fixture.tools.add(first / "libSame.dylib")
        fixture.tools.add(second / "libSame.dylib")
        assert fixture.package().count("Dependency: ") == 1
        assert (fixture.stage / ".build/ci-runtime/lib/libSame.dylib").read_text() == str(source)

        # 別の実体が同じ同梱先になる組は、どちらかを黙って選ばずに失敗する。
        fixture = Fixture(base / "conflict")
        copies = [fixture.tools.add(base / "conflict" / name / "libSame.dylib") for name in ("first", "second")]
        fixture.bundle("KaitoKitTests", loads=[str(path) for path in copies])
        must_fail(f"libSame.dylib: {copies[0]} vs {copies[1]}", fixture.package)

        # Testing.framework だけは rpath より platform の copy を優先する。
        fixture = Fixture(base / "testing")
        fixture.bundle("KaitoKitTests", loads=[install_name("Testing")], rpaths=[str(fixture.shared)])
        fixture.framework(fixture.shared, "Testing", slices=["arm64"])
        preferred = fixture.framework(fixture.platform / "Library/Frameworks", "Testing")
        fixture.package()
        assert (fixture.stage / ".build/ci-runtime/Frameworks/Testing.framework/Testing").read_text() == str(preferred)

        fixture = Fixture(base / "unresolved")
        fixture.bundle("KaitoKitTests", loads=["@rpath/libMissing.dylib"])
        must_fail("Cannot resolve @rpath/libMissing.dylib", fixture.package)

        fixture = Fixture(base / "bundle")
        shutil.rmtree(fixture.products / "KaitoKitCompatTests.xctest")
        must_fail("Missing test bundle", fixture.package)

        fixture = Fixture(base / "link")
        (fixture.root / ".build/debug").unlink()
        (fixture.root / ".build/debug").symlink_to(fixture.products, target_is_directory=True)
        must_fail("Unexpected .build/debug symlink", fixture.package)
    print("package runtime tests self-test OK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--debug-bin", type=Path, help="swift build --show-bin-path の結果")
    parser.add_argument("--stage", type=Path, help="同梱物を置く directory")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if args.debug_bin is None or args.stage is None:
        parser.error("--debug-bin and --stage are required")
    developer = developer_directory()
    runner = Path(subprocess.check_output(["xcrun", "-f", "xctest"], text=True).strip()).resolve()
    package(Path.cwd().resolve(), args.debug_bin.resolve(), args.stage, developer, runner, BinaryTools())


if __name__ == "__main__":
    sys.exit(main())
