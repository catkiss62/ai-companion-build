"""Offline corpus checks and Android call/replay tests. No model requests."""
import hashlib
import json
from pathlib import Path
import re
import sys
import tempfile
import zipfile

app = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(app/"android/app/src/main/python"))
import chat_exam_v22 as adapter

archive = app/"android/app/src/main/assets/chat-memory-v22.zip"
counts = {"dev": ((417,360),(392,348),(95,150)), "sealed": ((1107,975),(1077,954),(536,990))}
iso = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?\+08:00$")
with tempfile.TemporaryDirectory() as cache, zipfile.ZipFile(archive) as z:
    m = adapter.load(archive,cache)
    sha = lambda n: hashlib.sha256(z.read("dataset/"+n)).hexdigest()
    man = json.loads(z.read("dataset/manifest.json"))
    lock = json.loads(z.read("dataset/sealed-commitment.json"))
    for name, digest in man["files"].items():
        if name.endswith(".jsonl"):
            assert digest == sha(name)
        elif name.endswith(".json"):
            # Author recorded CRLF on Windows. Keep exact Git bytes in the archive.
            assert digest in (sha(name),hashlib.sha256(z.read("dataset/"+name).replace(b"\n",b"\r\n")).hexdigest())
    for name in ("exam-inputs","answer-key","natural-key","natural-probes"):
        assert lock["sealed_"+name.replace("-","_")+"_sha256"] == sha("sealed/"+name+".jsonl")
    for person, hist in m.hist.items():
        assert len(hist)==man["personas"][person]["turns"]
        assert all(t["turn"]==n and iso.fullmatch(t["time"]) for n,t in enumerate(hist,1))
    for split in counts:
        for board, (n, units) in zip(("M01","M02","NAT"),counts[split]):
            def call(op,**kw):
                return json.loads(adapter.dispatch(archive,cache,"bench22",json.dumps(
                    dict(split=split,board=board,op=op,**kw))))
            plan=call("plan")
            rows, keys=adapter.paper(m,split,board)
            assert len(plan["items"])==len(rows)==n
            last={}
            assert not call("summary",results=[])["complete"]
            for item in plan["items"]:
                assert set(item)=={"id","cutoff","persona","steps"}
                ident=item["id"]
                person=item["persona"]
                stop=item["cutoff"]
                assert last.get(person,0)<=stop<=len(m.hist[person])
                last[person]=stop
                t=call("timeline",id=ident)
                assert len(t["steps"])==item["steps"]
                for i,step in enumerate(t["steps"]):
                    assert step["visible"]==stop+len(t["tail"])+i
                    assert iso.fullmatch(step["time"])
                    assert not (set(step)&{"answer","key","rubric","evidence","reference_answer","class"})
                assert all(iso.fullmatch(turn["time"]) for turn in t["tail"])
            ident=plan["items"][0]["id"]
            if board != "NAT":
                tagged = 0
                for qid, key in keys.items():
                    evidence = key.get("evidence_turns") or []
                    detail = adapter.item_report(m,split,board,rows[qid],key,
                        dict(judgments=[{"id":qid,"pass":False}],
                             ranked=evidence*2, injected=evidence[:1]))
                    assert detail["pass"] is False
                    if split == "dev" and evidence:
                        tagged += 1
                        assert detail["ranked"] == detail["expected"] == len(set(evidence))
                        assert detail["injected"] == 1
                    else:
                        assert set(detail) == {"id","pass"}
                if split == "dev" and board == "M01":
                    assert tagged == 305
                    args = dict(id=ident, judgments=[{"id":ident,"pass":False}])
                    detail = call("item_report", ranked=[106,106,107], injected=[106], **args)
                    assert detail == dict(id=ident, expected=2, ranked=1, injected=1, **{"pass":False})
                    assert "injected" not in call("item_report", **args)
                    try:
                        call("item_report", id=ident, judgments=[])
                        raise AssertionError("unanswered item")
                    except ValueError:
                        pass
            else:
                for qid, q in rows.items():
                    if len(q.get("script") or []) < 2 or keys[qid]["class"] != "Y":
                        continue
                    turns = [dict(id=qid,k=i,score=1,judge={"forbidden_recalled": True})
                             for i in range(adapter.public(q)["steps"])]
                    detail = call("item_report", id=qid, judgments=turns)
                    assert detail == {"id":qid, "score":0.3}
                    break
            stop=plan["items"][0]["cutoff"]
            assert len(call("history",id=ident,start=stop-1)["rows"])==1
            try:
                call("history",id=ident,start=stop)
                raise AssertionError("future turn")
            except ValueError:
                pass
            answers=["我记得。"]
            first=call("judge",id=ident,k=0,answers=answers,calls=[])["call"]
            def submit(calls):
                return call("judge",id=ident,k=0,answers=answers,calls=calls)
            if board=="NAT":
                assert sum(x["steps"] for x in plan["items"])==units
                j=dict(responsive=True,hedged=False,fabricated=True,target_recalled=True,
                       target_content="correct",forbidden_recalled=False,other_recalls=[])
                replies=[]
                for response in (j,dict(naturalness=2),dict(confirmed=False)):
                    req=submit(replies)["call"]
                    replies.append(dict(stamp=req["stamp"],response=response))
                result=submit(replies)["result"]
                assert not result["judge"]["fabrication"] and result["judge"]["naturalness"]==2
                assert result["score"]==m.natural.turn_score(keys[ident],result["judge"])
                # Only the verify step must be repeated if a judge omits a verdict.
                claims=dict(j,fabricated=False,other_recalls=["喜欢咖啡","不吃鱼"])
                saved=[dict(stamp=first["stamp"],response=claims)]
                verify=submit(saved)["call"]
                assert verify["tag"].endswith("-verify")
                for verdicts in ([],["supported"],["supported"]*3):
                    try:
                        submit(saved+[dict(stamp=verify["stamp"],response=dict(verdicts=verdicts))])
                        raise AssertionError("mismatched verification count")
                    except ValueError as e:
                        assert str(e)=="judge format"
                assert submit(saved)["call"]==verify
                retry=saved+[dict(stamp=verify["stamp"],response=dict(verdicts=["supported","unclear"]))]
                nat=submit(retry)["call"]
                assert nat["tag"].endswith("-nat")
                replayed=submit(retry+[dict(stamp=nat["stamp"],response=dict(naturalness=1))])["result"]
                assert replayed["judge"]["claim_verdicts"]==["supported","unclear"]
                # Synthetic all-turn results for full aggregation, including Y pair caps.
                results=[]
                for q in plan["items"]:
                    for k in range(q["steps"]):
                        judged=dict(result["judge"])
                        results.append(dict(id=q["id"],k=k,judge=judged,score=m.natural.turn_score(keys[q["id"]],judged)))
            else:
                q=rows[ident]
                assert first["prompt"]==m.runner.judge_prompt(q,answers[0])
                j=dict(required=["met"]*len(q["rubric"]["required"]),forbidden_hit=[],tempting_hit=[],
                       unknown_asserted=[],date_wrong=False,over_hedged=False)
                response=[dict(stamp=first["stamp"],response=j)]
                assert submit(response)["result"]["pass"]
                j["date_wrong"]=True
                assert not submit(response)["result"]["pass"]
                results=[{"id":i,"pass":True} for i in rows]
                twin=next(u for u in m.scoring.build_units(list(rows.values())) if u["pair"])
                partial=call("summary",results=[{"id":twin["ids"][0],"pass":True}])
                assert partial["n_units"]==0 and partial["A"] is None
            out=call("summary",results=results,cost={"missing":False,"input":400,"output":400})
            assert out["complete"] and 0<=out["A"]<=100 and len(out["ci"])==2
            if board!="NAT":
                assert out["A"]==100 and out["n_units"]==units
            if split=="sealed":
                assert out["S_est"]==m.scoring.composite(out["A"],out["C_est"],m.refs[board])
            print(split,board,n,units,"OK")
    # Check actual BM25 retrieval against original on a bounded history.
    small=m.hist["M01"][:65]
    x=m.natural.HistoryIndex(small)
    mini=type("Mini",(),dict(hist={"M01":small},natural=m.natural,systems=m.systems))
    assert x.top("今天",42)==adapter.index(mini,"M01").top("今天",42)
    call("release")
print("2.2 archive, original scoring, natural replay and evidence boundaries verified")
