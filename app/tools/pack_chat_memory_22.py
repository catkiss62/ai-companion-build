"""Pack an unmodified upstream checkout for the Android grader."""
from pathlib import Path
import hashlib, json, sys, zipfile

REVISION = "bf16944da69146644d87984f2772f1256a974354"
APP = Path(__file__).resolve().parents[1]
TARGET = APP/"android/app/src/main/assets/chat-memory-v22.zip"

def pack(repo):
    src = repo / "benchmark-2.2"
    files = {"LICENSE": repo/"LICENSE", "leaderboard.json": src/"results/sealed1/leaderboard-sealed1.json"}
    for p in (src/"dataset").rglob("*"):
        if p.is_file() and p.suffix in (".json", ".jsonl"):
            files[p.relative_to(src).as_posix()] = p
    suite = src/"harness/bench22"
    for name in ("scoring.py","runner.py","release.py","natural.py","systems.py",
                 "gateway.py","score_config.json","prices.json"):
        files["bench22/"+name] = suite/name
    for p in (suite/"prompts").glob("*.md"):
        files["bench22/prompts/"+p.name] = p
    TARGET.parent.mkdir(parents=True,exist_ok=True)
    with zipfile.ZipFile(TARGET,"w") as z:
        def put(name, data):
            z.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
        hashes = {}
        for name, path in sorted(files.items()):
            b = path.read_bytes()
            hashes[name] = hashlib.sha256(b).hexdigest()
            put(name,b)
        put("provenance.json", json.dumps(dict(repository="Ornn8/chat-memory-benchmark",
            revision=REVISION, sha256=hashes),sort_keys=True).encode())
    print(len(files), TARGET.stat().st_size, hashlib.sha256(TARGET.read_bytes()).hexdigest())

if __name__ == "__main__":
    pack(Path(sys.argv[1]))
