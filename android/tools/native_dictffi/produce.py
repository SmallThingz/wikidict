"""Build Android reader objects and DSOs on Linux or macOS, using Zig and NDK r29.

Incremental example (start with an existing directory named stage):
  produce.py object --abi x86 --ndk NDK --xz-include INCLUDE --out reader.o
  produce.py link --abi x86 --ndk NDK --object reader.o --out stage/x86
  verify.py --ndk NDK --ffi-root stage

Invoke the scripts with python3. Object and link may use separate NDK installs.
Object also accepts --sysroot pointing to a genuine r29 Bionic header sysroot.
For an object built from a separate reader checkout, use --project. The reader
must preserve host signal dispositions; an ELF header check cannot prove that.
Link publishes only the requested, statically verified ABI. Run verify.py on the
completed four-ABI stage before passing it to :native as -PdictffiAndroidDir.
Alternatively, 'all' explicitly builds and verifies four ABIs from a full NDK.
The app decodes XZ before dict_open; this does not ship a system liblzma.
"""
import argparse
import ctypes
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

if __package__:
    from . import verify
else:
    import verify


# NDK sysroot tuples come from the verifier. Only these Zig/Clang spellings differ.
CPUS = {"armeabi-v7a": "baseline+v7a+vfp3d16", "arm64-v8a": "baseline+reserve_x18",
        "x86": "pentium4", "x86_64": "baseline"}

# Configure the stock artifact as a local dependency. Only the adapter's
# object install is selected; no product modules or install steps are copied.
ADAPTER = """\
const std = @import("std");
pub fn build(b: *std.Build) void {
    const kit = b.option([]const u8, "kit", "NDK target libc paths").?;
    const target = b.standardTargetOptions(.{});
    const project = b.dependency("project", .{
        .target = target,
        .optimize = std.builtin.Optimize.safe,
        .@"lzma-include-dir" = b.option([]const u8, "xz", "Isolated XZ headers").?,
    });
    const root = project.artifact("dictffi").root_module;
    for (root.getGraph().modules) |mod| {
        mod.pic = true;
        mod.strip = true;
    }
    const storage = root.import_table.get("blob_storage").?;
    const lzma = storage.import_table.get("lzma").?;
    const generated = lzma.root_source_file.?.generated;
    const translate = b.graph.generated_files.items[@backingInt(generated.index)]
        .cast(std.Build.Step.TranslateC).?;
    // TranslateC is separate from the object and does not inherit its libc kit.
    translate.link_libc = false;
    translate.addSystemIncludePath(b.graph.cwdRelativePath(b.option([]const u8, "abi-inc", "NDK ABI headers").?));
    translate.addSystemIncludePath(b.graph.cwdRelativePath(b.option([]const u8, "sys-inc", "NDK common headers").?));
    translate.defineCMacro("__ANDROID_MIN_SDK_VERSION__", b.fmt("{d}", .{target.result.os.version_range.linux.android}));

    const obj = b.addObject(.{ .name = "dictffi", .root_module = root, .use_llvm = true });
    obj.setLibCFile(b.graph.cwdRelativePath(kit));
    b.getInstallStep().dependOn(&b.addInstallFile(obj.getEmittedBin(), "dictffi.o").step);
}
"""
MANIFEST = """\
.{
    .name = .android_dictffi,
    .version = "0.0.0",
    .fingerprint = 0x2f623a1d615fc382,
    .dependencies = .{ .project = .{ .path = "project" } },
    .paths = .{ "build.zig", "build.zig.zon" },
}
"""


def member(root, path, *, executable=False):
    if not path.is_file() or not path.resolve().is_relative_to(root) or (executable and not os.access(path, os.X_OK)):
        raise ValueError(f"missing or invalid {'executable' if executable else 'file'}: {path}")
    return path  # retain the basename for multicall tools


def prebuilt(ndk):
    host = {"linux": "linux-x86_64", "darwin": "darwin-x86_64"}.get(sys.platform)
    if not host:
        raise ValueError("requires a Linux or macOS NDK host")
    revision = re.findall(r"^Pkg\.Revision[ \t]*=[ \t]*(\S+)[ \t]*$",
                          member(ndk, ndk / "source.properties").read_text(), re.M)
    if revision != [verify.NDK]:
        raise ValueError(f"expected NDK {verify.NDK}, got {revision}")
    pre = (ndk / "toolchains/llvm/prebuilt" / host).resolve(strict=True)
    if not pre.is_relative_to(ndk):
        raise ValueError("NDK prebuilt is outside the installation")
    return pre


def header_paths(sysroot, abi):
    common = sysroot / "usr/include"
    return common / verify.ABIS[abi][2], common


def stub_dir(sysroot, abi):
    return sysroot / "usr/lib" / verify.ABIS[abi][2] / str(verify.API)


def object_kit(path, sysroot, abi):
    if not sysroot.is_absolute() or any(ch in str(sysroot) for ch in "\r\n"):
        raise ValueError("need an absolute, single-line Bionic sysroot path")
    specific, common = header_paths(sysroot, abi)
    member(sysroot, common / "stdint.h")
    member(sysroot, specific / "asm/unistd.h")
    # Zig's libc-file parser requires nonempty CRT/CC paths for Linux, even
    # for ET_REL. Name the real target location; no CRT or linker is used here.
    crt = stub_dir(sysroot, abi)
    path.write_text(f"include_dir={specific}\nsys_include_dir={common}\ncrt_dir={crt}\ncc_dir={crt}\n"
                    "msvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n")


def object_argv(abi, zig, work, prefix, sysroot, jobs):
    specific, common = header_paths(sysroot, abi)
    target = "x86-linux-android" if abi == "x86" else verify.ABIS[abi][2]
    return [zig, "build", "--system", work / "packages", "--cache-dir", work / "cache",
            "--prefix", prefix, f"-j{jobs}", f"-Dtarget={target}.{verify.API}", f"-Dcpu={CPUS[abi]}",
            f"-Dkit={prefix / 'libc.txt'}", f"-Dxz={work / 'include'}", f"-Dabi-inc={specific}", f"-Dsys-inc={common}"]


def link_argv(abi, pre, obj, exports, dso):
    driver = "armv7a-linux-androideabi" if abi == "armeabi-v7a" else verify.ABIS[abi][2]
    return [pre / "bin/clang", "--no-default-config", f"--target={driver}{verify.API}",
            f"--sysroot={pre / 'sysroot'}", "-fuse-ld=lld", f"--ld-path={pre / 'bin/ld.lld'}", "-shared", "-s",
            f"-Wl,-z,defs,-soname,{verify.FFI},-z,max-page-size=16384",
            "-Wl,-z,common-page-size=16384,-z,relro,-z,now,-z,noexecstack",
            "-Xlinker", "--version-script", "-Xlinker", exports,
            "-Wl,--no-undefined-version,--exclude-libs,ALL,--as-needed",
            obj, "-ldl", "-lm", "-o", dso]


def check_object(obj, abi):
    # Header/target sanity only. The NDK link and DSO verifier are separate.
    if not obj.is_file():
        raise ValueError(f"missing relocatable: {obj}")
    with obj.open("rb") as f:
        h = f.read(64)
    bits = 1 if verify.ABIS[abi][0] == "ELF32" else 2
    machine = {"armeabi-v7a": 40, "arm64-v8a": 183, "x86": 3, "x86_64": 62}[abi]
    if (len(h) < (52 if bits == 1 else 64) or h[:7] != b"\x7fELF" + bytes((bits, 1, 1))
            or h[16:20] != b"\x01\0" + machine.to_bytes(2, "little") or h[20:24] != b"\x01\0\0\0"):
        raise ValueError(f"{obj}: expected little-endian {abi} ET_REL")


def prepare_adapter(work, xz, project):
    if not all((project / name).is_file() for name in ("build.zig", "build.zig.zon")):
        raise ValueError(f"not a complete reader project: {project}")
    include = work / "include"
    (include / "lzma").mkdir(parents=True)
    shutil.copyfile(xz / "lzma.h", include / "lzma.h")
    for header in (xz / "lzma").glob("*.h"):
        shutil.copyfile(header, include / "lzma" / header.name)
    (work / "packages").mkdir()
    (work / "cache").mkdir()
    (work / "project").symlink_to(project, target_is_directory=True)
    (work / "build.zig").write_text(ADAPTER)
    (work / "build.zig.zon").write_text(MANIFEST)


def publish(stage, dest):
    # Atomic no-replace, including a concurrently created empty directory.
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "linux":
        fn = getattr(libc, "renameat2", None)
        args = (-100, os.fsencode(stage), -100, os.fsencode(dest), 1)
    elif sys.platform == "darwin":
        fn = getattr(libc, "renamex_np", None)
        args = (os.fsencode(stage), os.fsencode(dest), 4)
    else:
        fn = None
    if fn is None:
        raise ValueError("host lacks atomic no-replace rename")
    if fn(*args):
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), dest)


def produce(args):
    dest = args.out.parent.resolve(strict=True) / args.out.name
    if os.path.lexists(dest):
        raise FileExistsError(f"refusing to replace {dest}")
    if args.mode == "link" and dest.name != args.abi:
        raise ValueError(f"--out must name a new {args.abi} directory")
    ndk = args.ndk.resolve(strict=True) if args.ndk else None
    pre = prebuilt(ndk) if ndk else None
    sysroot = (pre / "sysroot" if pre else args.sysroot).resolve(strict=True)
    if pre and not sysroot.is_relative_to(pre):
        raise ValueError("NDK sysroot is outside the prebuilt")
    abis = tuple(verify.ABIS) if args.mode == "all" else (args.abi,)
    project = args.project.resolve(strict=True) if args.mode == "object" else verify.ROOT
    with tempfile.TemporaryDirectory(prefix=".dictffi-", dir=dest.parent) as tmp:
        work = Path(tmp)
        env = dict(PATH=os.defpath, HOME=tmp, TMPDIR=tmp, LC_ALL="C",
                   ZIG_GLOBAL_CACHE_DIR=str(project / ".zig-cache/android-dictffi/global"))
        stage = work / "stage"
        if args.mode != "link":
            exe = shutil.which(args.zig)
            if not exe or args.jobs < 1:
                raise ValueError("need Zig and positive --jobs")
            zig = Path(exe).resolve(strict=True)
            prepare_adapter(work, args.xz_include, project)
            for abi in abis:
                (work / abi).mkdir()
                object_kit(work / abi / "libc.txt", sysroot, abi)
        if args.mode != "object":
            for tool in ("clang", "ld.lld", "llvm-readelf"):
                member(pre, pre / "bin" / tool, executable=True)
            for abi in abis:
                for leaf in ("crtbegin_so.o", "crtend_so.o", "libc.so", "libdl.so", "libm.so"):
                    member(sysroot, stub_dir(sysroot, abi) / leaf)
            levels = verify.read_system_libs(member(ndk, ndk / "meta/system_libs.json"))
            public, _ = verify.contract()
            exports = work / "exports.map"
            exports.write_text("{ global:\n" + "".join(f"  {n};\n" for n in sorted(public)) + "local: *; };\n")
        for abi in abis:
            if args.mode == "link":
                obj = args.object.resolve(strict=True)
            else:
                prefix = work / abi
                subprocess.run(object_argv(abi, zig, work, prefix, sysroot, args.jobs), cwd=work, env=env, check=True)
                obj = prefix / "dictffi.o"
            check_object(obj, abi)
            if args.mode == "object":
                # Do not expose a writable hardlink into a compiler cache.
                if obj.is_symlink() or obj.stat().st_nlink != 1:
                    shutil.copyfile(obj, work / "handoff.o")
                    obj = work / "handoff.o"
                publish(obj, dest)
                return
            libs = stage / abi
            libs.mkdir(parents=True)
            subprocess.run(link_argv(abi, pre, obj, exports, libs / verify.FFI), cwd=work, env=env, check=True)
        if args.mode == "link":
            verify.verify_abi(pre / "bin/llvm-readelf", stub_dir(sysroot, args.abi), levels, stage, args.abi, public)
            publish(stage / args.abi, dest)
        else:
            verify.verify_stage(ndk, stage)
            publish(stage, dest)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="mode", required=True)
    for name, help_text in (("object", "emit one ABI's PIC relocatable; no NDK host tools"),
                            ("link", "link and statically verify one existing ABI object; no Zig"),
                            ("all", "build all four ABIs and run the full packaging gate")):
        p = sub.add_parser(name, help=help_text, allow_abbrev=False)
        p.add_argument("--out", type=Path, required=True, help="new path; parent must exist")
        if name == "object":
            p.add_argument("--project", type=Path, default=verify.ROOT, help="reader checkout (defaults to this checkout)")
            kits = p.add_mutually_exclusive_group(required=True)
            kits.add_argument("--ndk", type=Path, help="r29 NDK installation root (headers only are used)")
            kits.add_argument("--sysroot", type=Path, help="explicit r29 target header sysroot, provenance supplied by caller")
        else:
            p.add_argument("--ndk", required=True, type=Path)
        if name != "all":
            p.add_argument("--abi", required=True, choices=tuple(verify.ABIS))
        if name == "link":
            p.add_argument("--object", required=True, type=Path)
        else:
            p.add_argument("--xz-include", required=True, type=Path)
            p.add_argument("--zig", default="zig")
            p.add_argument("--jobs", type=int, default=1)
    return parser.parse_args(argv)


if __name__ == "__main__":
    try:
        produce(parse_args())
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Android dictffi: {exc}")
