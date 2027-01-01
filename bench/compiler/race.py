"""Race the UVStack compiler, with machine code and without, against the one in JavaScript that it
replaced, under Bun and Node.

  python3 bench/compiler/race.py [RUNS]

The JavaScript one and the programs that they compile are from the last commit that has it. Run this at
the root of a clone of the repository that has its history, with the VM built (npm run build:native) and `bun` and `node` on
the path. Each run is a new process that reads a source, compiles it and writes the module. The modules
must be the same. It prints the median CPU and wall time of each, in milliseconds.
"""
import filecmp, os, re, resource, statistics, subprocess, sys, tempfile, time

RUNS = int(sys.argv[1]) if len(sys.argv) > 1 else 11
VM = os.environ.get("UVSTACK_VM_BIN", "native/zig-out/bin/uvstack-vm")
LAST = "1869634"
work = tempfile.TemporaryDirectory()
archive = subprocess.run(["git", "archive", LAST, "src", "bench/compiler", "compiler", "examples"], check=True, stdout=subprocess.PIPE).stdout
subprocess.run(["tar", "-x", "-C", work.name], check=True, input=archive)
JS, SELF, BROKER, TIMERS = (os.path.join(work.name, file) for file in ("bench/compiler/compile.js", "compiler/uvstack.uvs", "examples/broker.uvs", "examples/timers.uvs"))


def grow(file, copies):
    """The program with more copies of its routines, under other names. They share its types."""
    source = open(file).read()
    routines = set(re.findall(r"^(?:fn|task) (\w+)", source, re.M))
    kept, inside = [], False
    for line in source.split("\n"):
        if inside:
            inside = line != "}"
        elif re.match(r"(@wire )?(enum|record|object|newtype) ", line):
            inside = line.rstrip().endswith("{")
        else:
            kept.append(line)
    rename = lambda i: lambda m: f"{m[0]}_x{i}" if m[1] in routines else m[0]
    parts = [source] + [re.sub(r"(?<![.\w])([a-z_]\w*)(?=\()", rename(i), "\n".join(kept)) for i in range(2, copies + 1)]
    path = os.path.join(work.name, f"{copies}-{os.path.basename(file)}")
    open(path, "w").write("\n".join(parts))
    return path


def run(command):
    before, start = resource.getrusage(resource.RUSAGE_CHILDREN), time.perf_counter()
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
    wall, after = time.perf_counter() - start, resource.getrusage(resource.RUSAGE_CHILDREN)
    return (after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime) * 1000, wall * 1000


compiler = "compiler/uvstack.uvsb"
racers = {"uvstack": [VM, compiler, "emit"], "interpreted": ["env", "UVSTACK_JIT=0", VM, compiler, "emit"], "bun": ["bun", JS], "node": ["node", JS]}
programs = [TIMERS, BROKER, grow(BROKER, 4), grow(BROKER, 12), SELF, *(grow(SELF, n) for n in (2, 4, 8))]
for program in programs:
    size, times = sum(1 for _ in open(program)), {name: [] for name in racers}
    for _ in range(RUNS if size < 10000 else max(3, RUNS // 2)):
        for name, command in racers.items():
            out = os.path.join(work.name, name)
            times[name].append(run([*command, program, out]))
            assert filecmp.cmp(out, os.path.join(work.name, "uvstack"), shallow=False), f"{name} compiled {program} differently"
    print(f"{size:6} lines", *(f"| {n} cpu {statistics.median(t[0] for t in ts):.0f} wall {statistics.median(t[1] for t in ts):.0f}" for n, ts in times.items()), flush=True)
