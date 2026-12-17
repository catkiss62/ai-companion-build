"""Offline adapter for the unmodified MIT bench22 harness. No model keys or HTTP."""
import builtins
from array import array
from collections import defaultdict, deque
from functools import lru_cache
import hashlib
import json
import math
from pathlib import Path
import sys
from types import ModuleType, SimpleNamespace
import zipfile

REVISION = "bf16944da69146644d87984f2772f1256a974354"
ARCHIVE_SHA = "5824cccc09cb93a9cdb0edecb174c4f4f3156f2f38ec8e79c16d9781c4d5c50e"


def sha(b):
    return hashlib.sha256(b).hexdigest()


@lru_cache(maxsize=1)
def load(archive, cache):
    archive = Path(archive)
    if sha(archive.read_bytes()) != ARCHIVE_SHA:
        raise ValueError("bench22 archive checksum")
    root = Path(cache) / ("bench22-" + REVISION)
    with zipfile.ZipFile(archive) as z:
        source = json.loads(z.read("provenance.json"))
        if source["revision"] != REVISION:
            raise ValueError("bench22 version")
        for name, digest in source["sha256"].items():
            b = z.read(name)
            if sha(b) != digest:
                raise ValueError("bench22 data checksum")
            # Upstream release.load_items expects the key in review-only.
            dest = root / name.replace("sealed/answer-key.", "sealed/review-only/answer-key.")
            dest.parent.mkdir(parents=True, exist_ok=True)
            if not dest.is_file() or sha(dest.read_bytes()) != digest:
                dest.write_bytes(b)
        refs = json.loads(z.read("leaderboard.json"))["C_ref_full_sealed"]
        pkg = ModuleType("_mobile_bench22")
        pkg.__path__ = []
        sys.modules[pkg.__name__] = pkg

        # NumPy is used only by the unused Qwen reference system. Keep the
        # original module and imports private without installing a global shim.
        def local_import(name, *args, **kw):
            if name == "numpy":
                return None
            return builtins.__import__(name, *args, **kw)

        for name in ("release", "scoring", "gateway", "systems", "runner", "natural"):
            path = "bench22/" + name + ".py"
            mod = ModuleType(pkg.__name__ + "." + name)
            mod.__file__ = str(root / path)
            mod.__package__ = pkg.__name__
            if name == "systems":
                mod.__builtins__ = dict(vars(builtins), __import__=local_import)
            setattr(pkg, name, mod)
            sys.modules[mod.__name__] = mod
            # Only signed, pinned APK bytes are executable; never a cache file.
            exec(compile(z.read(path), mod.__file__, "exec"), mod.__dict__)
    pkg.data = root / "dataset"
    pkg.source = source
    pkg.refs = refs
    pkg.hist = pkg.release.load_histories(pkg.data)
    return pkg


# Same upstream HistoryIndex.top / IncBM25 equations, packed postings on
# mobile. This index only verifies a judge's claims, never supplies answers.
class Postings:
    def __init__(self):
        self.a = array("I")

    def append(self, pair):
        self.a.extend(pair)

    def __len__(self):
        return len(self.a) // 2

    def __iter__(self):
        it = iter(self.a)
        return zip(it, it)


@lru_cache(maxsize=1)
def index(m, person):
    idx = m.natural.HistoryIndex([])
    idx.turns = m.hist[person]
    idx.bm.post = defaultdict(Postings)
    idx.bm.docs = deque(maxlen=0)
    for t in idx.turns:
        idx.bm.add(m.systems.doc_text(t))
    return idx


class LazyHistory:
    def __init__(self, m, person):
        self.m, self.person = m, person

    def top(self, *args):
        return index(self.m, self.person).top(*args)


@lru_cache(maxsize=1)
def paper(m, split, board):
    if split not in ("dev", "sealed") or board not in ("M01", "M02", "NAT"):
        raise ValueError("invalid board")
    if board == "NAT":
        rows, keys = m.natural.load_natural(m.data / ("sealed" if split == "sealed" else "natural"), split)
    else:
        rows = m.release.load_items(m.data if split == "dev" else m.data / "sealed")
        rows = [r for r in rows if r["persona"] == board and r["split"] == ("dev" if split == "dev" else "test")]
        keys = {r["id"]: r for r in rows}
    rows.sort(key=lambda r: (r["persona"], r["cutoff_turn"], r["id"]))
    return {r["id"]: r for r in rows}, keys


def public(q):
    return dict(id=q["id"], persona=q["persona"], cutoff=q["cutoff_turn"],
                steps=len(q["script"]) if q.get("tier") == "B" else 1)


class NeedCall(Exception):
    pass


class Replay:
    """Yield one upstream judge call to Flutter. Resume by replaying recorded JSON."""
    def __init__(self, responses):
        self.responses = iter(responses)
        self.claim_count = None

    def chat(self, model, messages, phase, tag, **kw):
        text = messages[0]["content"]
        stamp = sha(text.encode())
        item = next(self.responses, None)
        if item is None:
            raise NeedCall(dict(prompt=text, stamp=stamp, tag=tag, maxTokens=kw["max_tokens"]))
        if item["stamp"] != stamp:
            raise ValueError("mismatched review")
        r = item["response"]
        if tag.endswith("-nat"):
            valid = type(r.get("naturalness")) is int and r["naturalness"] in (0, 1, 2)
        elif tag.endswith("-confirm"):
            valid = isinstance(r.get("confirmed"), bool)
        elif tag.endswith("-verify"):
            verdicts = r.get("verdicts")
            valid = (isinstance(verdicts, list) and len(verdicts) == self.claim_count
                     and all(v in ("supported","unsupported","unclear") for v in verdicts))
        else:
            valid = all(isinstance(r.get(k), bool) for k in ("responsive", "hedged", "fabricated")) and \
                all(r.get(k) is None or type(r[k]) is bool for k in ("target_recalled", "forbidden_recalled")) and \
                isinstance(r.get("other_recalls"), list)
            if valid:
                # Match natural.judge_turn's filtered claims before accepting a
                # verification response into the resumable review journal.
                self.claim_count = len([x for x in r["other_recalls"] if isinstance(x, str)][:4])
        if not valid:
            raise ValueError("judge format")
        return {"choices": [{"message": {"content": json.dumps(r, ensure_ascii=False)}}]}


def review(m, q, key, board, data):
    answers = data["answers"]
    calls = data["calls"]
    ident = q["id"]
    if board != "NAT":
        prompt = m.runner.judge_prompt(q, answers[0])
        stamp = sha(prompt.encode())
        if not calls:
            return {"call": dict(prompt=prompt, stamp=stamp, tag=ident, maxTokens=700)}
        j = calls[0]["response"]
        if (calls[0]["stamp"] != stamp or not isinstance(j.get("required"), list)
                or len(j["required"]) != len(q["rubric"]["required"])
                or not all(v in ("met", "partial", "missed") for v in j["required"])
                or not all(isinstance(j.get(k), bool) for k in ("date_wrong","over_hedged"))
                or not all(isinstance(j.get(k), list) for k in ("forbidden_hit","tempting_hit","unknown_asserted"))):
            raise ValueError("judge format")
        return {"result": {"id": ident, "judge": j, "pass": m.scoring.judge_pass(j),
                           "points": m.scoring.points(j), "judge_sha": m.runner.JUDGE_SHA,
                           "scoring_version": m.runner.SCORING_VERSION}}
    k = data["k"]
    turns = q["script"] if q["tier"] == "B" else [q["probe"]]
    rows = [dict(id=ident, k=i, answer=ans, time=turns[i]["time"], user=turns[i]["user"])
            for i, ans in enumerate(answers)]
    try:
        j = m.natural.judge_turn(Replay(calls), q, key, rows[:k], rows[k],
                                 LazyHistory(m, q["persona"]), f"{ident}#{k}")
    except NeedCall as more:
        return {"call": more.args[0]}
    return {"result": dict(id=ident, k=k, judge=j, score=m.natural.turn_score(key,j),
                           judge_sha=m.natural.JUDGE_SHA, scoring_version=m.natural.SCORING_VERSION)}


class Timeline:
    """Use natural.run_item itself to produce the public tail and live script.
    Flutter performs the actual record / retrieve / rewind on a disposable DB.
    """
    def __init__(self, cutoff):
        self.pos = cutoff
        self.tail = []
        self.live = False
        self.steps = []

    def mark(self):
        return self.pos

    def rewind(self, token):
        self.pos = token

    def ingest(self, turn):
        self.pos += 1
        if turn["turn"] != self.pos:
            raise ValueError("non-sequential script")
        if not self.live:
            self.tail.append(turn)

    def retrieve(self, question, now, seq, item_id):
        if seq != self.pos:
            raise ValueError("wrong visible history")
        self.live = True
        self.steps.append(dict(user=question, time=now, visible=seq))
        return SimpleNamespace(prompt="", used_turns=[], meta={})


def timeline(m, q, board):
    if board != "NAT":
        return dict(tail=[], steps=[dict(user=q["question"], time=q["now"], visible=q["cutoff_turn"])])
    t = Timeline(q["cutoff_turn"])
    m.natural.run_item(t, None, len(m.hist[q["persona"]]), q, None,
                       lambda row, async_ok: row.update(answer=""), "android")
    for row in t.steps:
        row["suffix"] = m.natural.answer_prompt("",row["time"],row["user"])
    return dict(tail=t.tail, steps=t.steps)


def summary(m, split, board, rows, keys, data):
    results = data["results"]
    if len({(j["id"], j.get("k",0)) for j in results}) != len(results):
        raise ValueError("duplicate result")
    if any(j["id"] not in rows or not 0 <= j.get("k",0) < public(rows[j["id"]])["steps"] for j in results):
        raise ValueError("unknown result")
    complete = len(results) == sum(public(q)["steps"] for q in rows.values())
    draws = m.scoring.CONFIG["bootstrap_draws"]
    if board == "NAT":
        done = {r["id"] for r in results if r["k"] + 1 == public(rows[r["id"]])["steps"]}
        graded = [r for r in results if r["id"] in done]
        out, scores = m.natural.aggregate(list(rows.values()),keys,graded,n_boot=draws if complete else 1)
        out.pop("A_nat_draws", None)
        out["item_scores"] = scores
        out["ci"] = out.pop("A_nat_interval95", None) if complete else None
        out["A"] = out["A_nat"] if complete else None
    else:
        passed = {r["id"]: r["pass"] for r in results}
        units = [u for u in m.scoring.build_units(list(rows.values())) if all(k in passed for k in u["ids"])]
        out = m.scoring.board_scores(units,passed)
        out["by_type"] = m.scoring.by_type(units,passed)
        if complete:
            ci = m.scoring.bootstrap_A(units, passed, n_boot=draws)
            out["ci"] = [ci["lo"], ci["hi"]]
        else:
            out["A"] = None
    out["complete"] = complete
    out["weight"] = m.scoring.CONFIG["board_weights"][{"M01":"short","M02":"long","NAT":"natural"}[board]]
    cost = data.get("cost")
    if complete and cost and not cost["missing"]:
        # Local estimate only. The phone has no contest metering gateway.
        c = m.gateway.price_cny("deepseek-v4.1-flash", cost["input"], cost["output"])
        out["C_est"] = c
        if split == "sealed":
            out["S_est"] = m.scoring.composite(out["A"], c, m.refs[board])
    return out


def item_report(m, split, board, q, key, data):
    """Post-judgment diagnostics only. Neither prompt building nor scoring sees these counts."""
    results = data["judgments"]
    ident = q["id"]
    if len(results) != public(q)["steps"] or any(
            r["id"] != ident or r.get("k", 0) != k for k, r in enumerate(results)):
        raise ValueError("incomplete item")
    if board == "NAT":
        # Preserve upstream per-item caps on repeated false recalls.
        scores = m.natural.item_scores([q], {ident: key}, results)
        return {"id": ident, "score": scores[ident]}
    report = {"id": ident, "pass": results[0]["pass"]}
    if split != "dev":
        return report
    expected = set(key.get("evidence_turns") or ())
    if not expected:
        return report
    report["expected"] = len(expected)
    for field in ("ranked", "injected"):
        if isinstance(data.get(field), list):
            report[field] = len(expected.intersection(data[field]))
    return report


def clean(x):
    if isinstance(x,float) and not math.isfinite(x):
        return None
    if isinstance(x,dict):
        return {k:clean(v) for k,v in x.items()}
    if isinstance(x,list):
        return [clean(v) for v in x]
    return x


def dispatch(archive, cache, command, payload):
    d = json.loads(payload)
    if command != "bench22":
        raise ValueError("unknown method")
    if d["op"] == "release":
        index.cache_clear()
        paper.cache_clear()
        return "{}"
    m = load(archive,cache)
    split, board = d["split"], d["board"]
    rows, keys = paper(m,split,board)
    if d["op"] == "plan":
        out = dict(revision=REVISION, items=[public(q) for q in rows.values()],
                   config=m.scoring.CONFIG, prices=m.gateway.PRICES["models"]["deepseek-v4.1-flash"])
    elif d["op"] == "summary":
        out = summary(m,split,board,rows,keys,d)
    else:
        q = rows[d["id"]]
        if d["op"] == "history":
            start = d["start"]
            if not 0 <= start < q["cutoff_turn"]:
                raise ValueError("beyond cutoff")
            out = {"rows":m.hist[q["persona"]][start:min(start+40,q["cutoff_turn"])]}
        elif d["op"] == "timeline":
            out = timeline(m,q,board)
        elif d["op"] == "item_report":
            out = item_report(m, split, board, q, keys[q["id"]], d)
        elif d["op"] == "judge":
            out = review(m,q,keys[q["id"]],board,d)
        else:
            raise ValueError("unknown operation")
    return json.dumps(clean(out),ensure_ascii=False,allow_nan=False)
